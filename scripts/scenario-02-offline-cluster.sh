#!/usr/bin/env bash
# Scenario 2 — Destination cluster is registered but unreachable.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

APP_NAME="repro-02-offline-cluster"
APP_MANIFEST="${MANIFESTS_DIR}/apps/02-offline-cluster.yaml"
CLUSTER_SECRET="${MANIFESTS_DIR}/clusters/offline-cluster-secret.yaml"

step "Scenario 2: offline destination cluster"

step "Register offline cluster secret"
kubectl apply -f "${CLUSTER_SECRET}"

step "Apply application"
kubectl apply -f "${APP_MANIFEST}"
wait_for_app_present "${APP_NAME}"

log "Waiting for controller to fail the connection to the offline cluster"
sleep 10
describe_app_state "${APP_NAME}"

run_delete_ladder "${APP_NAME}"
