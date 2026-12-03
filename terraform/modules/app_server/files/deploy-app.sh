#!/usr/bin/env bash
#
# deploy-app.sh - install/replace the application container on this host.
# Installed by cloud-init (Terraform user data) at /usr/local/bin and invoked
# by the CD pipeline through AWS SSM Run Command.
#
#   deploy-app.sh deploy <image-ref>   pull, replace, health-check; on failure
#                                      automatically restore the previous image
#   deploy-app.sh rollback             switch back to the previously deployed image
#   deploy-app.sh status               print current/previous image and health
#
# Exit codes: 0 success, 1 deploy failed (previous image restored),
#             2 usage/config error, 3 rollback failed (host needs attention).
#
# Settings come from /etc/devops-task/deploy.env (written by Terraform):
#   AWS_REGION, LOG_GROUP, HOST_PORT, LOG_DRIVER, CONTAINER_NAME, MEMORY_LIMIT, CPU_LIMIT
# and the app's runtime environment from /etc/devops-task/app.env.

set -Eeuo pipefail

CONFIG_FILE="${DEPLOY_CONFIG:-/etc/devops-task/deploy.env}"
if [[ -r ${CONFIG_FILE} ]]; then
  # shellcheck source=/dev/null
  source "${CONFIG_FILE}"
fi

AWS_REGION="${AWS_REGION:-us-east-1}"
LOG_GROUP="${LOG_GROUP:-}"
HOST_PORT="${HOST_PORT:-80}"
LOG_DRIVER="${LOG_DRIVER:-awslogs}"
CONTAINER_NAME="${CONTAINER_NAME:-devops-task}"
MEMORY_LIMIT="${MEMORY_LIMIT:-256m}"
CPU_LIMIT="${CPU_LIMIT:-0.5}"
APP_ENV_FILE="${APP_ENV_FILE:-/etc/devops-task/app.env}"
STATE_DIR="${STATE_DIR:-/var/lib/devops-task}"
HEALTH_RETRIES="${HEALTH_RETRIES:-30}" # x 2s = 60s for the new container to become healthy
STOP_TIMEOUT="${STOP_TIMEOUT:-20}"     # > app SHUTDOWN_TIMEOUT (15s) so requests drain

CURRENT_FILE="${STATE_DIR}/current_image"
PREVIOUS_FILE="${STATE_DIR}/previous_image"

log() { printf '%s deploy-app: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() {
  log "ERROR: $*" >&2
  exit 2
}

# Single-flight: never let two deploys (e.g. a retried SSM command) interleave.
acquire_lock() {
  mkdir -p "${STATE_DIR}"
  exec 9>"${STATE_DIR}/deploy.lock"
  flock -w 120 9 || die "another deployment is still running"
}

ecr_login() { # $1 = image reference
  local registry=${1%%/*}
  if [[ ${registry} == *.dkr.ecr.*.amazonaws.com ]]; then
    # Uses the instance profile credentials; the token is valid for 12h.
    aws ecr get-login-password --region "${AWS_REGION}" |
      docker login --username AWS --password-stdin "${registry}" >/dev/null
  fi
}

instance_id() {
  local token
  token=$(curl -fsS -m 2 -X PUT http://169.254.169.254/latest/api/token \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null) || {
    hostname
    return 0
  }
  curl -fsS -m 2 -H "X-aws-ec2-metadata-token: ${token}" \
    http://169.254.169.254/latest/meta-data/instance-id 2>/dev/null || hostname
}

start_container() { # $1 = image reference
  local image=$1
  local -a log_opts=(--log-driver "${LOG_DRIVER}")
  if [[ ${LOG_DRIVER} == awslogs ]]; then
    [[ -n ${LOG_GROUP} ]] || die "LOG_GROUP must be set when LOG_DRIVER=awslogs"
    log_opts+=(
      --log-opt "awslogs-region=${AWS_REGION}"
      --log-opt "awslogs-group=${LOG_GROUP}"
      --log-opt "awslogs-stream=$(instance_id)/$(date -u +%Y%m%dT%H%M%SZ)"
      # Never block the app on CloudWatch latency; buffer in memory instead.
      --log-opt mode=non-blocking
      --log-opt max-buffer-size=4m
    )
  fi
  local -a env_opts=()
  [[ -r ${APP_ENV_FILE} ]] && env_opts=(--env-file "${APP_ENV_FILE}")

  docker run -d \
    --name "${CONTAINER_NAME}" \
    --restart unless-stopped \
    --publish "${HOST_PORT}:8080" \
    "${env_opts[@]}" \
    --read-only \
    --cap-drop ALL \
    --security-opt no-new-privileges:true \
    --memory "${MEMORY_LIMIT}" \
    --cpus "${CPU_LIMIT}" \
    --pids-limit 100 \
    --stop-timeout "${STOP_TIMEOUT}" \
    "${log_opts[@]}" \
    "${image}" >/dev/null
}

remove_container() {
  if docker container inspect "${CONTAINER_NAME}" >/dev/null 2>&1; then
    docker stop --time "${STOP_TIMEOUT}" "${CONTAINER_NAME}" >/dev/null || true
    docker rm "${CONTAINER_NAME}" >/dev/null
  fi
}

wait_healthy() {
  local i
  for ((i = 1; i <= HEALTH_RETRIES; i++)); do
    if curl -fsS -m 2 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null 2>&1; then
      log "healthy after ${i} check(s)"
      return 0
    fi
    # Stop early if the container already died (crash loop / bad image).
    if [[ $(docker inspect -f '{{.State.Running}}' "${CONTAINER_NAME}" 2>/dev/null) != true && ${i} -gt 3 ]]; then
      break
    fi
    sleep 2
  done
  log "container did not become healthy; last log lines:"
  docker logs --tail 20 "${CONTAINER_NAME}" 2>&1 | sed 's/^/    /' || true
  return 1
}

run_image() { # $1 = image; replace the running container and health-check it
  remove_container
  start_container "$1" && wait_healthy
}

# Keep only the images needed for the current and previous release.
prune_images() {
  local current=$1 previous=$2 repo=${1%:*} ref
  while read -r ref; do
    [[ ${ref} == "${current}" || ${ref} == "${previous}" ]] && continue
    docker rmi "${ref}" >/dev/null 2>&1 || true
  done < <(docker images --format '{{.Repository}}:{{.Tag}}' "${repo}")
}

cmd_deploy() {
  local image=${1:-}
  [[ -n ${image} ]] || die "usage: deploy-app.sh deploy <image-ref>"
  acquire_lock
  local previous=""
  [[ -s ${CURRENT_FILE} ]] && previous=$(<"${CURRENT_FILE}")

  log "deploying ${image} (currently running: ${previous:-none})"
  ecr_login "${image}"
  # Pull before touching the running container: a bad tag or registry
  # outage must not cause downtime.
  docker pull --quiet "${image}" >/dev/null

  if run_image "${image}"; then
    if [[ ${image} != "${previous}" ]]; then
      printf '%s\n' "${previous}" >"${PREVIOUS_FILE}"
      printf '%s\n' "${image}" >"${CURRENT_FILE}"
    fi
    prune_images "${image}" "${previous}"
    log "SUCCESS: ${image} is live"
    return 0
  fi

  log "FAILED: ${image} is unhealthy"
  if [[ -z ${previous} ]]; then
    log "no previous image to roll back to"
    return 1
  fi
  log "rolling back to ${previous}"
  if run_image "${previous}"; then
    log "ROLLED BACK: ${previous} is live again"
    return 1
  fi
  log "CRITICAL: rollback to ${previous} also failed"
  return 3
}

cmd_rollback() {
  acquire_lock
  [[ -s ${PREVIOUS_FILE} ]] || die "no previous image recorded; nothing to roll back to"
  local previous current
  previous=$(<"${PREVIOUS_FILE}")
  current=$(<"${CURRENT_FILE}")
  log "rolling back from ${current} to ${previous}"
  ecr_login "${previous}"
  docker image inspect "${previous}" >/dev/null 2>&1 || docker pull --quiet "${previous}" >/dev/null
  if run_image "${previous}"; then
    printf '%s\n' "${current}" >"${PREVIOUS_FILE}"
    printf '%s\n' "${previous}" >"${CURRENT_FILE}"
    log "ROLLED BACK: ${previous} is live"
    return 0
  fi
  log "CRITICAL: rollback failed"
  return 3
}

cmd_status() {
  printf 'current:  %s\n' "$(cat "${CURRENT_FILE}" 2>/dev/null || echo none)"
  printf 'previous: %s\n' "$(cat "${PREVIOUS_FILE}" 2>/dev/null || echo none)"
  printf 'health:   %s\n' "$(curl -fsS -m 2 "http://127.0.0.1:${HOST_PORT}/health" 2>/dev/null || echo unreachable)"
}

main() {
  case ${1:-} in
    deploy) cmd_deploy "${2:-}" ;;
    rollback) cmd_rollback ;;
    status) cmd_status ;;
    *) die "usage: deploy-app.sh {deploy <image-ref>|rollback|status}" ;;
  esac
}

main "$@"
