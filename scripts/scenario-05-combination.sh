#!/usr/bin/env bash
# Scenario 5 — Multiple misconfigurations at once: missing project +
# offline cluster + invalid namespace.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

APP_NAME="repro-05-combination"
APP_MANIFEST="${MANIFESTS_DIR}/apps/05-combination.yaml"
CLUSTER_SECRET="${MANIFESTS_DIR}/clusters/offline-cluster-secret.yaml"

step "Scenario 5: combined misconfigurations"

step "Register offline cluster secret (shared with scenario 2)"
kubectl apply -f "${CLUSTER_SECRET}"

step "Apply application"
kubectl apply -f "${APP_MANIFEST}"
wait_for_app_present "${APP_NAME}"

log "Allow controller to pile up error conditions"
sleep 10
describe_app_state "${APP_NAME}"

run_delete_ladder "${APP_NAME}"
