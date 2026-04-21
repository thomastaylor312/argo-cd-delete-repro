#!/usr/bin/env bash
# Scenario 1 — Application references a non-existent AppProject.
#
# Expected (per issue): delete should succeed. If it doesn't, we have
# reproduced the reported bug.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

APP_NAME="repro-01-missing-project"
APP_MANIFEST="${MANIFESTS_DIR}/apps/01-missing-project.yaml"

step "Scenario 1: missing AppProject"

step "Apply application"
kubectl apply -f "${APP_MANIFEST}"
wait_for_app_present "${APP_NAME}"

log "Allow controller to observe the bad project reference"
sleep 5
describe_app_state "${APP_NAME}"

run_delete_ladder "${APP_NAME}"
