#!/usr/bin/env bash
# Scenario 7 — Isolate Bug C: cascade-delete on an already-deleting app fails
# with `metadata.finalizers: Forbidden: no new finalizers can be added if the
# object is being deleted`.
#
# Reproduces the sequence a user lands in after discovering their app is stuck
# from scenario 6 and trying a "more aggressive" cascade delete as a rescue:
#
#   1. Apply app with post-delete finalizers on an offline cluster
#   2. argocd app delete --cascade=false  → server strips resources-finalizer,
#      issues Delete; app is now in "being deleted" state with only the
#      post-delete finalizers remaining
#   3. argocd app delete --cascade=true   → server sees resources-finalizer is
#      missing and tries to Patch it back in. Kubernetes rejects the Patch
#      because the object already has deletionTimestamp, and the RPC returns
#      InvalidArgument. The error is propagated to the user with no useful
#      recovery path.
#
# Root cause in server/application/application.go (v3.0.6):
#   Delete() calls SetCascadedDeletion() without checking
#   a.DeletionTimestamp. It should skip the SetCascadedDeletion +
#   patchFinalizer block when the app is already being deleted.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

APP_NAME="repro-07-cascade-after-noncascade"
APP_MANIFEST="${MANIFESTS_DIR}/apps/07-cascade-after-noncascade.yaml"
CLUSTER_SECRET="${MANIFESTS_DIR}/clusters/offline-cluster-07-secret.yaml"

step "Scenario 7: cascade delete on already-deleting app (Bug C)"

step "Register offline cluster secret"
kubectl apply -f "${CLUSTER_SECRET}"

step "Apply application with post-delete finalizers"
kubectl apply -f "${APP_MANIFEST}"
wait_for_app_present "${APP_NAME}"

log "Allow controller to observe the app (longer than usual — scenario 7 is"
log "  flake-prone when cluster-cache state carries over from a prior run)"
sleep 15
describe_app_state "${APP_NAME}"

step "Step 1: non-cascade delete (should strip resources-finalizer and mark app for deletion)"
non_cascading_delete "${APP_NAME}"
# Give the server a moment to persist the finalizer patch + Delete call, but
# don't wait the full DELETE_WAIT_SECONDS — we *expect* the app to linger here
# because post-delete finalizers block it.
sleep 5
describe_app_state "${APP_NAME}"

if ! kubectl -n "${ARGOCD_NS}" get application "${APP_NAME}" >/dev/null 2>&1; then
    warn "${APP_NAME} already gone — Bug D fix may be in place; cannot reproduce Bug C"
    exit "${OUTCOME_CLEAN}"
fi

step "Step 2: cascade delete on the already-deleting app (should trip Bug C)"
log "Attempting cascading delete of ${APP_NAME}"
cascade_output=""
cascade_rc=0
cascade_output=$(argocd app delete "${APP_NAME}" --cascade=true --yes 2>&1) || cascade_rc=$?
printf "  argocd exit: %d\n" "${cascade_rc}"
printf "  argocd output: %s\n" "${cascade_output}"

if echo "${cascade_output}" | grep -q "no new finalizers can be added if the object is being deleted"; then
    warn "Bug C reproduced: server tried to re-add resources-finalizer on a deleting app"
else
    warn "Bug C not reproduced — cascade delete did not fail with the expected error"
fi

step "Manual workaround: force-remove finalizers"
force_remove_finalizers "${APP_NAME}"
if wait_for_app_absent "${APP_NAME}" 15; then
    warn "${APP_NAME} only deleted after manual finalizer removal"
    exit "${OUTCOME_STUCK}"
fi
fail "${APP_NAME} still present after force cleanup"
exit "${OUTCOME_BROKEN}"
