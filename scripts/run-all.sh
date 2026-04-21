#!/usr/bin/env bash
# Run every scenario in order and print a summary table.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_argocd

SCENARIOS=(
    "scenario-01-missing-project.sh"
    "scenario-02-offline-cluster.sh"
    "scenario-03-missing-cluster.sh"
    "scenario-04-invalid-namespace.sh"
    "scenario-05-combination.sh"
    "scenario-06-stuck-finalizers.sh"
    "scenario-07-cascade-after-noncascade.sh"
)

RESULTS=()
CLEAN_N=0
CASCADE_N=0
STUCK_N=0
BROKEN_N=0
OTHER_N=0

for i in "${!SCENARIOS[@]}"; do
    s="${SCENARIOS[$i]}"
    # Let the controller's cluster-cache state settle between scenarios —
    # without this, scenario 7 can flake (the controller clears post-delete
    # finalizers faster than the cascade retry can run) because the cache
    # carries over stale state from the prior scenario's offline-cluster
    # reconcile loop.
    if (( i > 0 )); then
        sleep 10
    fi
    step "Running ${s}"
    set +e
    bash "${REPO_ROOT}/scripts/${s}"
    rc=$?
    set -e
    case ${rc} in
        "${OUTCOME_CLEAN}")
            RESULTS+=("${C_GRN}CLEAN    ${C_RST} ${s} — non-cascading delete worked")
            CLEAN_N=$((CLEAN_N + 1))
            ;;
        "${OUTCOME_CASCADE}")
            RESULTS+=("${C_YLW}CASCADE  ${C_RST} ${s} — non-cascade stuck, cascade succeeded")
            CASCADE_N=$((CASCADE_N + 1))
            ;;
        "${OUTCOME_STUCK}")
            RESULTS+=("${C_RED}STUCK    ${C_RST} ${s} — required manual finalizer removal (bug reproduced)")
            STUCK_N=$((STUCK_N + 1))
            ;;
        "${OUTCOME_BROKEN}")
            RESULTS+=("${C_RED}BROKEN   ${C_RST} ${s} — still present even after finalizer removal")
            BROKEN_N=$((BROKEN_N + 1))
            ;;
        *)
            RESULTS+=("${C_RED}ERROR(${rc})${C_RST} ${s} — unexpected exit code")
            OTHER_N=$((OTHER_N + 1))
            ;;
    esac
done

step "Summary"
for line in "${RESULTS[@]}"; do
    printf "  %s\n" "${line}"
done

printf "\n  clean=%d  cascade-only=%d  stuck=%d  broken=%d  other=%d\n" \
    "${CLEAN_N}" "${CASCADE_N}" "${STUCK_N}" "${BROKEN_N}" "${OTHER_N}"
printf "\n  Legend: CLEAN = non-cascade delete worked, no workaround needed.\n"
printf "          CASCADE = non-cascade stuck, cascade delete succeeded.\n"
printf "          STUCK = both delete paths stuck; manual finalizer patch was needed (bug).\n"
printf "          BROKEN = still present even after finalizer patch.\n"

# Exit non-zero if any scenario required a workaround or failed.
if (( STUCK_N + BROKEN_N + OTHER_N > 0 )); then
    exit 1
fi
exit 0
