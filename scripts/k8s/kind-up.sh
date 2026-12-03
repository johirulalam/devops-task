#!/usr/bin/env bash
#
# kind-up.sh - create a local kind cluster and deploy the app with Kustomize
# (default) or the Helm chart.
#
#   scripts/k8s/kind-up.sh                     # cluster + ingress + metrics-server + app 1.0.0
#   IMAGE_TAG=1.1.0 scripts/k8s/kind-up.sh
#   DEPLOY_WITH=helm scripts/k8s/kind-up.sh    # same app, from charts/devops-task
#
# Idempotent: re-running reuses the cluster and re-applies the manifests.
# Switching DEPLOY_WITH removes the other method's objects first.
# Requires: docker, kind, kubectl. Helm is used if installed, otherwise the
# pinned alpine/helm image is run in Docker.

set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLUSTER="${CLUSTER:-devops-task}"
IMAGE_TAG="${IMAGE_TAG:-1.0.0}"
IMAGE="devops-task:${IMAGE_TAG}"
METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-v0.9.1}"
SECRETS_FILE="${ROOT}/k8s/overlays/local/secrets.env"
DEPLOY_WITH="${DEPLOY_WITH:-kustomize}"
NS=devops-task

# shellcheck source=scripts/k8s/lib.sh
source "${ROOT}/scripts/k8s/lib.sh"

case "${DEPLOY_WITH}" in
  kustomize | helm) ;;
  *)
    echo "DEPLOY_WITH must be kustomize or helm, got: ${DEPLOY_WITH}" >&2
    exit 1
    ;;
esac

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

if [[ ${DEPLOY_WITH} == helm ]]; then
  log "Deploying the app (Helm chart: charts/devops-task)"
  # Namespace (with Pod Security "restricted") and Traefik's read access to it.
  kubectl apply -f "${ROOT}/k8s/overlays/local/namespace.yaml"
  kubectl -n "${NS}" apply -f "${ROOT}/k8s/overlays/local/traefik-rbac.yaml"
  # Objects left by a Kustomize deploy would block Helm from owning the names.
  kubectl -n "${NS}" delete deploy,svc,ingress,hpa,pdb,networkpolicy,serviceaccount,configmap,secret \
    -l 'app.kubernetes.io/part-of=devops-task,app.kubernetes.io/managed-by!=Helm' --ignore-not-found
  # --rollback-on-failure: if the new pods never become ready, Helm puts the
  # previous revision back by itself.
  helm upgrade --install devops-task charts/devops-task -n "${NS}" \
    --set image.repository=devops-task --set image.tag="${IMAGE_TAG}" \
    --set-string metricsToken.value="$(sed -n 's/^METRICS_TOKEN=//p' "${SECRETS_FILE}")" \
    --rollback-on-failure --timeout 3m
else
  helm_release=$(kubectl -n "${NS}" get secret -l owner=helm,name=devops-task -o name 2>/dev/null || true)
  if [[ -n ${helm_release} ]]; then
    log "Removing the Helm release first"
    helm uninstall devops-task -n "${NS}" --wait
  fi
  log "Deploying the app (kustomize overlay: local)"
  kubectl apply -k "${ROOT}/k8s/overlays/local"
  kubectl -n "${NS}" set image deployment/devops-task "app=${IMAGE}" >/dev/null
fi
kubectl -n "${NS}" rollout status deployment/devops-task --timeout=180s

log "Ready"
kubectl -n "${NS}" get deploy,pods,svc,ingress,hpa -o wide
cat <<EOF

App via Ingress:      curl http://devops-task.localtest.me:8081/
                      (or: curl -H 'Host: devops-task.localtest.me' http://127.0.0.1:8081/)
Port-forward option:  kubectl -n devops-task port-forward svc/devops-task 8082:80
                      curl http://127.0.0.1:8082/health
Delete the cluster:   kind delete cluster --name ${CLUSTER}
EOF
