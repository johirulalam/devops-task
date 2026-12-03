#!/usr/bin/env bash
#
# helm-demo.sh - upgrade, failed upgrade with automatic rollback, and manual
# rollback of the Helm release, with live traffic through the Ingress.
#
#   DEPLOY_WITH=helm scripts/k8s/kind-up.sh   # first
#   scripts/k8s/helm-demo.sh
#
# A background probe sends a request every 100 ms and counts non-200s.

set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLUSTER="${CLUSTER:-devops-task}"
NS=devops-task
RELEASE=devops-task
TO_TAG="${TO_TAG:-1.1.0}"
URL="${URL:-http://127.0.0.1:8081/}"
HOST_HEADER="Host: devops-task.localtest.me"
SECRETS_FILE="${ROOT}/k8s/overlays/local/secrets.env"
WORK=$(mktemp -d)
PROBE_PID=""

# shellcheck source=scripts/k8s/lib.sh
source "${ROOT}/scripts/k8s/lib.sh"

cleanup() {
  [[ -n ${PROBE_PID} ]] && kill "${PROBE_PID}" 2>/dev/null || true
  rm -rf -- "${WORK:?}"
}
trap cleanup EXIT

probe() { # one line per request: "<status> <version>"
  while :; do
    body=$(curl -s -m 2 -H "${HOST_HEADER}" -w ' %{http_code}' "${URL}" || echo ' 000')
    code=${body##* }
    version=$(sed -n 's/.*"version":"\([^"]*\)".*/\1/p' <<<"${body}")
    printf '%s %s\n' "${code}" "${version:-none}" >>"${WORK}/probe.log"
    sleep 0.1
  done
}

summarise() { # $1 = step name
  local total failed
  total=$(wc -l <"${WORK}/probe.log")
  failed=$(awk '$1 != 200' "${WORK}/probe.log" | wc -l)
  printf '\n[%s] requests: %d, failed (non-200): %d, versions served: %s\n' "$1" "${total}" "${failed}" \
    "$(awk '{print $2}' "${WORK}/probe.log" | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}')"
  : >"${WORK}/probe.log"
}

upgrade() { # extra helm args...
  local token
  token=$(sed -n 's/^METRICS_TOKEN=//p' "${SECRETS_FILE}")
  printf '\n$ helm upgrade %s charts/devops-task %s --rollback-on-failure\n' "${RELEASE}" "$*"
  helm upgrade "${RELEASE}" charts/devops-task -n "${NS}" --reuse-values \
    --set-string metricsToken.value="${token}" "$@" --rollback-on-failure
}

kubectl config use-context "kind-${CLUSTER}" >/dev/null

echo "# Building ${TO_TAG} and loading it into kind"
docker build -q -t "devops-task:${TO_TAG}" --build-arg VERSION="${TO_TAG}" "${ROOT}" >/dev/null
kind load docker-image "devops-task:${TO_TAG}" --name "${CLUSTER}" >/dev/null

helm history "${RELEASE}" -n "${NS}"
probe &
PROBE_PID=$!
sleep 2

echo
echo "# 1. Upgrade to ${TO_TAG}"
upgrade --set image.tag="${TO_TAG}" --timeout 3m
sleep 3
summarise "upgrade to ${TO_TAG}"

echo
echo "# 2. Upgrade to an image that does not exist: pods never become ready,"
echo "#    maxUnavailable=0 keeps the old ones serving, Helm rolls back on timeout"
upgrade --set image.tag=does-not-exist --timeout 60s || echo "(helm upgrade failed and rolled back, as expected)"
kubectl -n "${NS}" rollout status deployment/devops-task --timeout=120s
sleep 3
summarise "failed upgrade + automatic rollback"

echo
echo "# 3. Manual rollback to revision 1"
printf '\n$ helm rollback %s 1\n' "${RELEASE}"
helm rollback "${RELEASE}" 1 -n "${NS}" --wait --timeout 3m
kubectl -n "${NS}" rollout status deployment/devops-task --timeout=120s
sleep 3
summarise "helm rollback to revision 1"

kill "${PROBE_PID}" 2>/dev/null || true
PROBE_PID=""
echo
helm history "${RELEASE}" -n "${NS}"
