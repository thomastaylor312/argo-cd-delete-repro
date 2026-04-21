#!/usr/bin/env bash
# Shared helpers sourced by every scenario script.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFESTS_DIR="${REPO_ROOT}/manifests"
CLUSTER_NAME="${CLUSTER_NAME:-argo-repro}"
ARGOCD_NS="${ARGOCD_NS:-argocd}"
ARGOCD_VERSION="${ARGOCD_VERSION:-v3.3.8}"
DELETE_WAIT_SECONDS="${DELETE_WAIT_SECONDS:-45}"

# Colors for readability.
if [[ -t 1 ]]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'
    C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_DIM=""; C_RST=""
fi

log()  { printf "%s[%s]%s %s\n" "${C_BLU}" "$(date +%H:%M:%S)" "${C_RST}" "$*"; }
pass() { printf "%s[PASS]%s %s\n" "${C_GRN}" "${C_RST}" "$*"; }
fail() { printf "%s[FAIL]%s %s\n" "${C_RED}" "${C_RST}" "$*"; }
warn() { printf "%s[WARN]%s %s\n" "${C_YLW}" "${C_RST}" "$*"; }
step() { printf "\n%s== %s ==%s\n" "${C_BLU}" "$*" "${C_RST}"; }

require_bin() {
    local bin="$1"
    if ! command -v "${bin}" >/dev/null 2>&1; then
        fail "Required binary not found on PATH: ${bin}"
        exit 1
    fi
}

ARGOCD_LOCAL_PORT="${ARGOCD_LOCAL_PORT:-8080}"

# Port-forward PID for this process ONLY. Intentionally not exported: each
# process (run-all.sh, individual scenarios) tracks whether *it* started the
# port-forward, and only that process cleans it up on exit. Child scenarios
# started by run-all.sh inherit an empty value, so their EXIT trap is a no-op
# and they never kill the parent's port-forward.
ARGOCD_PF_STARTED_BY_US=""

_is_argocd_port_open() {
    (echo > "/dev/tcp/localhost/${ARGOCD_LOCAL_PORT}") >/dev/null 2>&1
}

# Start a port-forward to argocd-server if one isn't already listening on
# ARGOCD_LOCAL_PORT, and make sure the argocd CLI is logged in. Stores the
# port-forward PID in ARGOCD_PF_STARTED_BY_US when we started it so the EXIT
# trap can clean up *only our own* forward.
_ensure_argocd_session() {
    if ! _is_argocd_port_open; then
        kubectl -n "${ARGOCD_NS}" port-forward "svc/argocd-server" \
            "${ARGOCD_LOCAL_PORT}:443" >/tmp/argocd-pf.log 2>&1 &
        ARGOCD_PF_STARTED_BY_US="$!"
        local waited=0
        until _is_argocd_port_open; do
            sleep 0.5
            waited=$((waited + 1))
            if (( waited >= 30 )); then
                fail "argocd-server port-forward didn't come up in 15s"
                cat /tmp/argocd-pf.log
                exit 1
            fi
        done
    fi

    # `argocd account whoami` only checks whether the local config has a
    # token — it returns exit 0 even when the token is invalid (e.g. after
    # argocd-server was restarted and re-generated its JWT signing key). Use
    # a real RPC to confirm the session actually works.
    if argocd cluster list >/dev/null 2>&1; then
        return 0
    fi

    local pw
    pw=$(kubectl -n "${ARGOCD_NS}" get secret argocd-initial-admin-secret \
            -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)
    if [[ -z "${pw}" ]]; then
        fail "Could not fetch argocd admin password from argocd-initial-admin-secret."
        exit 1
    fi
    if ! argocd login "localhost:${ARGOCD_LOCAL_PORT}" \
            --username admin --password "${pw}" --insecure >/dev/null 2>&1; then
        fail "argocd login failed"
        exit 1
    fi
    log "Logged into argocd CLI"
}

_cleanup_argocd_pf() {
    if [[ -n "${ARGOCD_PF_STARTED_BY_US:-}" ]]; then
        kill "${ARGOCD_PF_STARTED_BY_US}" >/dev/null 2>&1 || true
    fi
}
trap _cleanup_argocd_pf EXIT

require_argocd() {
    if ! kubectl get ns "${ARGOCD_NS}" >/dev/null 2>&1; then
        fail "Namespace '${ARGOCD_NS}' missing. Run scripts/setup.sh first."
        exit 1
    fi
    if ! command -v argocd >/dev/null 2>&1; then
        fail "argocd CLI not found on PATH."
        echo "  Install it: https://argo-cd.readthedocs.io/en/stable/cli_installation/"
        exit 1
    fi
    _ensure_argocd_session
}

# Wait for an Argo CD Application to appear in the store (kubectl-visible).
wait_for_app_present() {
    local name="$1" timeout="${2:-60}"
    local elapsed=0
    until kubectl -n "${ARGOCD_NS}" get application "${name}" >/dev/null 2>&1; do
        sleep 1
        elapsed=$((elapsed + 1))
        if (( elapsed >= timeout )); then
            fail "Application ${name} never appeared in ${ARGOCD_NS} within ${timeout}s"
            return 1
        fi
    done
}

# Wait for an Argo CD Application to disappear. Returns 0 on disappearance, 1 on timeout.
wait_for_app_absent() {
    local name="$1" timeout="${2:-${DELETE_WAIT_SECONDS}}"
    local elapsed=0
    while kubectl -n "${ARGOCD_NS}" get application "${name}" >/dev/null 2>&1; do
        sleep 1
        elapsed=$((elapsed + 1))
        if (( elapsed >= timeout )); then
            return 1
        fi
    done
    return 0
}

describe_app_state() {
    local name="$1"
    if ! kubectl -n "${ARGOCD_NS}" get application "${name}" >/dev/null 2>&1; then
        echo "  (application ${name} does not exist)"
        return
    fi
    kubectl -n "${ARGOCD_NS}" get application "${name}" \
        -o jsonpath='  deletionTimestamp: {.metadata.deletionTimestamp}
  finalizers:      {.metadata.finalizers}
  project:         {.spec.project}
  destination:     {.spec.destination}
  syncStatus:      {.status.sync.status}
  healthStatus:    {.status.health.status}
  conditions:      {range .status.conditions[*]}{.type}={.message} | {end}
' 2>/dev/null
    echo
}

# Outcome exit codes used by scenario scripts. run-all.sh decodes these.
OUTCOME_CLEAN=0     # Non-cascading delete worked
OUTCOME_CASCADE=10  # Non-cascade stuck, cascade worked
OUTCOME_STUCK=20    # Both delete paths stuck; needed manual finalizer removal
OUTCOME_BROKEN=30   # Still present even after manual finalizer removal

# Drive a non-cascading delete through the Argo CD API server. This is the
# code path the UI uses and the only one that exercises the server's
# finalizer-stripping / project-validation logic. require_argocd guarantees
# the CLI is present and logged in before we get here.
non_cascading_delete() {
    local name="$1"
    log "Attempting non-cascading delete of ${name}"
    argocd app delete "${name}" --cascade=false --yes >/dev/null 2>&1 || true
}

cascading_delete() {
    local name="$1"
    log "Attempting cascading delete of ${name}"
    argocd app delete "${name}" --cascade=true --yes >/dev/null 2>&1 || true
}

# Force-remove finalizers so the app can be deleted — used after a scenario
# demonstrates that the app is stuck. This is the same manual workaround a
# support engineer would use.
force_remove_finalizers() {
    local name="$1"
    if ! kubectl -n "${ARGOCD_NS}" get application "${name}" >/dev/null 2>&1; then
        return 0
    fi
    warn "Force-removing finalizers on ${name}"
    kubectl -n "${ARGOCD_NS}" patch application "${name}" \
        --type=merge -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
    kubectl -n "${ARGOCD_NS}" delete application "${name}" --wait=false >/dev/null 2>&1 || true
}

# Report the outcome of a delete attempt.
# $1 = app name, $2 = "expected to delete" or "expected to stick"
report_delete_outcome() {
    local name="$1" expected="$2"
    if kubectl -n "${ARGOCD_NS}" get application "${name}" >/dev/null 2>&1; then
        if [[ "${expected}" == "stick" ]]; then
            warn "${name} is still present (reproduces the reported bug)"
        else
            fail "${name} is still present after delete — UNEXPECTED"
        fi
        describe_app_state "${name}"
        return 1
    else
        if [[ "${expected}" == "stick" ]]; then
            pass "${name} deleted cleanly — bug NOT reproduced in this scenario"
        else
            pass "${name} deleted cleanly"
        fi
        return 0
    fi
}

# Non-cascade delete only, skipping the cascade fallback. Intended for
# scenarios (like post-delete finalizers on an unreachable cluster) where the
# cascade retry hits a *different* server-side bug and muddies the signal.
# Exits with OUTCOME_CLEAN on success or OUTCOME_STUCK / OUTCOME_BROKEN.
run_noncascade_only() {
    local name="$1"

    step "Attempt non-cascading delete"
    non_cascading_delete "${name}"
    if wait_for_app_absent "${name}"; then
        pass "${name} deleted cleanly (non-cascading delete)"
        exit "${OUTCOME_CLEAN}"
    fi
    warn "Non-cascading delete did not remove ${name} in ${DELETE_WAIT_SECONDS}s"
    describe_app_state "${name}"

    step "Manual workaround: force-remove finalizers"
    force_remove_finalizers "${name}"
    if wait_for_app_absent "${name}" 15; then
        warn "${name} only deleted after manual finalizer removal (bug reproduced)"
        exit "${OUTCOME_STUCK}"
    fi
    fail "${name} still present after force cleanup"
    exit "${OUTCOME_BROKEN}"
}

# Drive the standard delete ladder for a scenario and exit with the right
# outcome code: non-cascade → cascade → manual finalizer removal.
run_delete_ladder() {
    local name="$1"

    step "Attempt non-cascading delete"
    non_cascading_delete "${name}"
    if wait_for_app_absent "${name}"; then
        pass "${name} deleted cleanly (non-cascading delete)"
        exit "${OUTCOME_CLEAN}"
    fi
    warn "Non-cascading delete did not remove ${name} in ${DELETE_WAIT_SECONDS}s"
    describe_app_state "${name}"

    step "Fallback: cascading delete"
    cascading_delete "${name}"
    if wait_for_app_absent "${name}"; then
        warn "${name} only deleted after falling back to cascading delete"
        exit "${OUTCOME_CASCADE}"
    fi
    warn "Cascading delete also stuck — applying manual finalizer removal workaround"
    describe_app_state "${name}"

    step "Manual workaround: force-remove finalizers"
    force_remove_finalizers "${name}"
    if wait_for_app_absent "${name}" 15; then
        warn "${name} only deleted after manual finalizer removal (bug reproduced)"
        exit "${OUTCOME_STUCK}"
    fi
    fail "${name} still present after force cleanup"
    exit "${OUTCOME_BROKEN}"
}
