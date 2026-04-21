#!/usr/bin/env bash
# Scenario 4 — Destination namespace is invalid/missing.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

APP_NAME="repro-04-invalid-namespace"
APP_MANIFEST="${MANIFESTS_DIR}/apps/04-invalid-namespace.yaml"

step "Scenario 4: invalid destination namespace"

step "Apply application"
kubectl apply -f "${APP_MANIFEST}"
wait_for_app_present "${APP_NAME}"

log "Allow controller to attempt (and fail) the first sync"
sleep 10
describe_app_state "${APP_NAME}"

run_delete_ladder "${APP_NAME}"
