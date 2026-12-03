#!/usr/bin/env bash
#
# rollout-demo.sh - prove a zero-downtime rolling update and a rollback.
#
# While the Deployment is updated from FROM_TAG to TO_TAG (and then rolled
# back with `kubectl rollout undo`), a background probe sends a request
# through the Ingress every 100 ms and counts any non-200 response.
#
#   scripts/k8s/rollout-demo.sh            # 1.0.0 -> 1.1.0 -> undo
#
# Run scripts/k8s/kind-up.sh first.

set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLUSTER="${CLUSTER:-devops-task}"
NS=devops-task
DEPLOY=deployment/devops-task
FROM_TAG="${FROM_TAG:-1.0.0}"
TO_TAG="${TO_TAG:-1.1.0}"
URL="${URL:-http://127.0.0.1:8081/}"
HOST_HEADER="Host: devops-task.localtest.me"
WORK=$(mktemp -d)
PROBE_PID=""

cleanup() {
  [[ -n ${PROBE_PID} ]] && kill "${PROBE_PID}" 2>/dev/null || true
  rm -rf -- "${WORK:?}"
}
trap cleanup EXIT

step() { printf '\n$ %s\n' "$*"; "$@"; }

probe() { # write one line per request: "<status> <version>"
  while :; do
    body=$(curl -s -m 2 -H "${HOST_HEADER}" -w ' %{http_code}' "${URL}" || echo ' 000')
    code=${body##* }
    version=$(sed -n 's/.*"version":"\([^"]*\)".*/\1/p' <<<"${body}")
    printf '%s %s\n' "${code}" "${version:-none}" >>"${WORK}/probe.log"
    sleep 0.1
  done
}

summarise() { # $1 = phase name
  local total failed
  total=$(wc -l <"${WORK}/probe.log")
  failed=$(awk '$1 != 200' "${WORK}/probe.log" | wc -l)
  printf '\n[%s] requests: %d, failed (non-200): %d, versions served: %s\n' "$1" "${total}" "${failed}" \
    "$(awk '{print $2}' "${WORK}/probe.log" | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}')"
  : >"${WORK}/probe.log"
  return 0
}

kubectl config use-context "kind-${CLUSTER}" >/dev/null

echo "# Building ${TO_TAG} and loading it into kind"
docker build -q -t "devops-task:${TO_TAG}" --build-arg VERSION="${TO_TAG}" "${ROOT}" >/dev/null
kind load docker-image "devops-task:${TO_TAG}" --name "${CLUSTER}" >/dev/null

step kubectl -n "${NS}" get pods -l app.kubernetes.io/name=devops-task -o wide
probe &
PROBE_PID=$!
sleep 2

echo
echo "# Rolling update ${FROM_TAG} -> ${TO_TAG} (maxSurge=1, maxUnavailable=0)"
step kubectl -n "${NS}" set image "${DEPLOY}" "app=devops-task:${TO_TAG}"
step kubectl -n "${NS}" annotate "${DEPLOY}" kubernetes.io/change-cause="update to ${TO_TAG}" --overwrite
step kubectl -n "${NS}" rollout status "${DEPLOY}" --timeout=180s
sleep 3
summarise "rolling update"

step kubectl -n "${NS}" rollout history "${DEPLOY}"
step curl -s -H "${HOST_HEADER}" "${URL}"
echo

echo
echo "# Rollback with kubectl rollout undo"
step kubectl -n "${NS}" rollout undo "${DEPLOY}"
step kubectl -n "${NS}" rollout status "${DEPLOY}" --timeout=180s
sleep 3
summarise "rollback"

step kubectl -n "${NS}" rollout history "${DEPLOY}"
step curl -s -H "${HOST_HEADER}" "${URL}"
echo
step kubectl -n "${NS}" get pods -l app.kubernetes.io/name=devops-task -o wide
