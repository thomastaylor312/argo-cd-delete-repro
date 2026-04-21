#!/usr/bin/env bash
# Scenario 3 — Destination cluster was never registered (or has been removed
# from Argo CD entirely). The app references a cluster name Argo CD cannot
# resolve.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

APP_NAME="repro-03-missing-cluster"
APP_MANIFEST="${MANIFESTS_DIR}/apps/03-missing-cluster.yaml"

step "Scenario 3: destination cluster missing from Argo CD"

# Belt-and-braces: if a prior run left the secret behind under this name,
# remove it so this scenario truly has "no cluster."
kubectl -n "${ARGOCD_NS}" delete secret never-registered-cluster \
    --ignore-not-found >/dev/null 2>&1 || true

step "Apply application"
kubectl apply -f "${APP_MANIFEST}"
wait_for_app_present "${APP_NAME}"

log "Allow controller to observe the missing cluster"
sleep 5
describe_app_state "${APP_NAME}"

run_delete_ladder "${APP_NAME}"
