#!/usr/bin/env bash
#
# kind-up.sh - create a local kind cluster and deploy the app with Kustomize.
#
#   scripts/k8s/kind-up.sh            # cluster + ingress + metrics-server + app 1.0.0
#   IMAGE_TAG=1.1.0 scripts/k8s/kind-up.sh
#
# Idempotent: re-running reuses the cluster and re-applies the manifests.
# Requires: docker, kind, kubectl.

set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLUSTER="${CLUSTER:-devops-task}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"
IMAGE="devops-task:${IMAGE_TAG}"
METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-v0.9.1}"
SECRETS_FILE="${ROOT}/k8s/overlays/local/secrets.env"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

for cmd in docker kind kubectl; do
  command -v "${cmd}" >/dev/null || {
    echo "missing required command: ${cmd}" >&2
    exit 1
  }
done

if grep -qx "${CLUSTER}" < <(kind get clusters 2>/dev/null); then
  log "Reusing kind cluster '${CLUSTER}'"
else
  log "Creating kind cluster '${CLUSTER}'"
  kind create cluster --config "${ROOT}/k8s/kind/kind-config.yaml" --name "${CLUSTER}" --wait 120s
fi
kubectl config use-context "kind-${CLUSTER}" >/dev/null

log "Installing Traefik ingress controller"
kubectl apply -f "${ROOT}/k8s/kind/traefik.yaml"

log "Installing metrics-server ${METRICS_SERVER_VERSION} (needed by the HPA)"
kubectl apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
# kind's kubelets use self-signed serving certs.
metrics_args=$(kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' 2>/dev/null || true)
if ! grep -q kubelet-insecure-tls <<<"${metrics_args}"; then
  kubectl -n kube-system patch deployment metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
fi

log "Building ${IMAGE} and loading it into the cluster"
docker build -q -t "${IMAGE}" --build-arg VERSION="${IMAGE_TAG}" \
  --build-arg COMMIT="$(git -C "${ROOT}" rev-parse --short HEAD 2>/dev/null || echo local)" "${ROOT}" >/dev/null
kind load docker-image "${IMAGE}" --name "${CLUSTER}"

if [[ ! -f ${SECRETS_FILE} ]]; then
  log "Generating ${SECRETS_FILE#"${ROOT}"/} (git-ignored)"
  umask 077
  printf 'METRICS_TOKEN=%s\n' "$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')" >"${SECRETS_FILE}"
fi

log "Waiting for the ingress controller"
kubectl -n traefik rollout status deployment/traefik --timeout=180s

log "Deploying the app (kustomize overlay: local)"
kubectl apply -k "${ROOT}/k8s/overlays/local"
kubectl -n devops-task set image deployment/devops-task "app=${IMAGE}" >/dev/null
kubectl -n devops-task rollout status deployment/devops-task --timeout=180s

log "Ready"
kubectl -n devops-task get deploy,pods,svc,ingress,hpa -o wide
cat <<EOF

App via Ingress:      curl http://devops-task.localtest.me:8081/
                      (or: curl -H 'Host: devops-task.localtest.me' http://127.0.0.1:8081/)
Port-forward option:  kubectl -n devops-task port-forward svc/devops-task 8082:80
                      curl http://127.0.0.1:8082/health
Delete the cluster:   kind delete cluster --name ${CLUSTER}
EOF
