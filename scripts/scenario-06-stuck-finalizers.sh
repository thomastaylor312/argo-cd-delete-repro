#!/usr/bin/env bash
# Scenario 6 — Stuck post-delete finalizers when the destination cluster is
# unreachable. Isolated to Bug D: post-delete finalizers cannot be cleared
# because the PostDelete hooks never run.
#
# A non-cascade delete strips resources-finalizer.argocd.argoproj.io via the
# server, sets the app's deletionTimestamp, and leaves the post-delete
# finalizers behind for the controller to clear after running PostDelete
# hooks. With the cluster offline, the controller cannot reach the API server
# to run those hooks, so the finalizers (and the app) stay forever.
#
# We skip the cascade-delete fallback here deliberately: on an already-deleting
# app the cascade retry trips a separate server-side bug (server tries to
# re-add resources-finalizer to an object that's being deleted, which
# Kubernetes rejects). That's covered independently in scenario 7.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

APP_NAME="repro-06-stuck-finalizers"
APP_MANIFEST="${MANIFESTS_DIR}/apps/06-stuck-finalizers.yaml"
CLUSTER_SECRET="${MANIFESTS_DIR}/clusters/offline-cluster-secret.yaml"

step "Scenario 6: post-delete finalizers cannot clear on offline cluster"

step "Register offline cluster secret"
kubectl apply -f "${CLUSTER_SECRET}"

step "Apply application with post-delete finalizers"
kubectl apply -f "${APP_MANIFEST}"
wait_for_app_present "${APP_NAME}"

log "Allow controller to observe the app"
sleep 5
describe_app_state "${APP_NAME}"

run_noncascade_only "${APP_NAME}"
