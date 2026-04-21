#!/usr/bin/env bash
# Create a kind cluster and install OSS Argo CD into it.
#
# Idempotent — safe to re-run. Override CLUSTER_NAME or ARGOCD_VERSION via env.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_bin kubectl

step "Install Argo CD ${ARGOCD_VERSION} into '${ARGOCD_NS}'"
kubectl get ns "${ARGOCD_NS}" >/dev/null 2>&1 || kubectl create ns "${ARGOCD_NS}"

INSTALL_URL="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"
log "Applying ${INSTALL_URL}"
# Server-side apply: the v3.3.x install bundle includes CRDs whose embedded
# OpenAPI schemas exceed the 256 KB limit on the last-applied-configuration
# annotation that client-side apply writes. --server-side sidesteps that
# annotation entirely. --force-conflicts handles the re-run case where a
# prior client-side apply left conflicting field-management metadata.
kubectl -n "${ARGOCD_NS}" apply --server-side --force-conflicts -f "${INSTALL_URL}" >/dev/null

step "Wait for Argo CD components"
kubectl -n "${ARGOCD_NS}" rollout status deploy/argocd-server --timeout=180s
kubectl -n "${ARGOCD_NS}" rollout status deploy/argocd-repo-server --timeout=180s
kubectl -n "${ARGOCD_NS}" rollout status statefulset/argocd-application-controller --timeout=180s

step "Ensure the 'default' AppProject exists"
# v3.3.x install.yaml no longer ships the default AppProject; the scenarios
# assume it's present (only scenarios 01 and 05 reference a *missing*
# project, the others depend on 'default'). Apply idempotently.
kubectl apply -f "${MANIFESTS_DIR}/apps/default-project.yaml" >/dev/null

pass "Setup complete. Argo CD is running in namespace '${ARGOCD_NS}' on cluster '${CLUSTER_NAME}'."
echo
echo "Next steps:"
echo "  scripts/run-all.sh                       # every scenario"
echo "  scripts/scenario-01-missing-project.sh   # one scenario"
echo
echo "The scenarios will port-forward argocd-server and argocd-login"
echo "automatically (see README.md for details)."
