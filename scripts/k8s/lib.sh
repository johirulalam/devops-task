#!/usr/bin/env bash
# Shared helpers for the scripts in scripts/k8s. Source it; expects ROOT and
# CLUSTER to be set by the caller.

HELM_IMAGE="${HELM_IMAGE:-alpine/helm:4.3.2@sha256:a3b9d617c0c30a6c488cebb429c4ba83995a26dc2184599af5fd408a361b2e67}"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# Local helm if there is one, else the pinned image with this cluster's
# kubeconfig. Chart paths are relative to the repo root either way.
helm() {
  if type -P helm >/dev/null; then # PATH only: `command -v` would find this function
    (cd "${ROOT}" && command helm "$@")
    return
  fi
  local kubeconfig rc=0
  kubeconfig=$(mktemp)
  kind get kubeconfig --name "${CLUSTER}" >"${kubeconfig}"
  docker run --rm --network host -v "${kubeconfig}:/root/.kube/config:ro" \
    -v "${ROOT}:/w:ro" -w /w "${HELM_IMAGE}" "$@" || rc=$?
  rm -f -- "${kubeconfig}"
  return "${rc}"
}
