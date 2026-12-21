#!/bin/bash
# idm-upgrade-audit — SELinux + IPA upgrade validation for bootc IdM hosts
#
# Subcommands:
#   snapshot              Capture pre-upgrade SELinux + IPA state
#   validate              Check post-upgrade state against snapshot
#   repair [--dry-run]    Apply three-layer SELinux fix on demand
#
# On non-bootc hosts, all subcommands exit 0 with an informational message.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Source shared library — try installed path first, fall back to repo
if [[ -f /usr/local/lib/idm-image-mode/selinux-audit.sh ]]; then
    source /usr/local/lib/idm-image-mode/selinux-audit.sh
elif [[ -f "${SCRIPT_DIR}/lib/selinux-audit.sh" ]]; then
    source "${SCRIPT_DIR}/lib/selinux-audit.sh"
else
    echo "ERROR: selinux-audit.sh not found" >&2
    exit 1
fi

# ── Usage ────────────────────────────────────────────────────────────

usage() {
    cat <<'USAGE'
Usage: idm-upgrade-audit <command> [options]

Commands:
  snapshot                Capture SELinux + IPA state before upgrade
  validate [--against=DIR]  Validate state after upgrade
  repair [--dry-run] [--from-hook]  Apply three-layer SELinux fix

Options:
  --dry-run       Show what repair would do without changing anything
  --from-hook     Suppress colored output (for systemd hook context)
  --against=DIR   Compare against specific snapshot directory

Exit codes:
  0  All checks pass (or not a bootc system)
  1  Issues found, auto-fixable by repair
  2  Issues found, needs manual investigation
USAGE
}

# ── Non-bootc guard ──────────────────────────────────────────────────

check_bootc() {
    if [[ ! -f "${SEAUDIT_ROOT:-}/run/ostree-booted" ]]; then
        echo "idm-upgrade-audit: not a bootc system — skipping"
        exit 0
    fi
}

# ── Report formatting ────────────────────────────────────────────────

# Known CI failure patterns for reference links
declare -A CI_REFS=(
    [dirsrv_context]="build #16766 — dirsrv Access Denied after bootc switch"
    [ahdapa_policy]="build #16848 — ahdapa 404, SELinux policy not loaded"
    [dontaudit]="kuipad socket 503 — invisible in permissive, caught with semodule -DB"
    [boolean_drift]="build #16766 — httpd_can_network_connect reset after image switch"
)

report_header() {
    local hostname_f image_ref snapshot_name
    hostname_f=$(hostname -f 2>/dev/null || echo "unknown")
    image_ref=$(bootc status --json 2>/dev/null | grep -o '"image":"[^"]*"' | head -1 || echo "unknown")
    snapshot_name="${1:-none}"

    cat <<HEADER

══════════════════════════════════════════════════════
 IdM Upgrade Audit — $2
 Host: $hostname_f
 Image: $image_ref
 Snapshot: $snapshot_name
══════════════════════════════════════════════════════

HEADER
}

# ── Subcommand: snapshot ─────────────────────────────────────────────

cmd_snapshot() {
    check_bootc

    local snap_dir="${SEAUDIT_DIR}/$(date +%Y-%m-%d-%H%M%S)"
    report_header "new" "snapshot"

    seaudit_snapshot_state "$snap_dir"

    echo "SNAPSHOT COMPLETE"
    echo "  Directory: $snap_dir"
    echo "  Symlink:   ${SEAUDIT_DIR}/latest"
    echo ""
    echo "Run 'idm-upgrade-audit validate' after upgrade to compare."
}

# ── Subcommand: validate ─────────────────────────────────────────────

cmd_validate() {
    local snapshot_dir="${SEAUDIT_DIR}/latest"
    local against=""

    for arg in "$@"; do
        case "$arg" in
            --against=*) against="${arg#--against=}" ;;
        esac
    done

    [[ -n "$against" ]] && snapshot_dir="$against"

    check_bootc

    local snap_name="none"
    [[ -d "$snapshot_dir" ]] && snap_name=$(basename "$(readlink -f "$snapshot_dir" 2>/dev/null || echo "$snapshot_dir")")
    report_header "$snap_name" "validate"

    SEAUDIT_RC=0
    seaudit_validate "$snapshot_dir"

    # Write JSON report
    local report_dir="${SEAUDIT_DIR}"
    mkdir -p "$report_dir" 2>/dev/null || true
    cat > "$report_dir/latest-report.json" <<JSONEOF
{
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "hostname": "$(hostname -f 2>/dev/null || echo unknown)",
  "snapshot": "$snap_name",
  "result_code": $SEAUDIT_RC,
  "result": "$(case $SEAUDIT_RC in 0) echo "clean";; 1) echo "auto-fixable";; *) echo "manual-investigation";; esac)"
}
JSONEOF

    echo ""
    case $SEAUDIT_RC in
        0) echo "RESULT: All checks pass" ;;
        1) echo "RESULT: Issues found (auto-fixable)"
           echo "  Run: idm-upgrade-audit repair"
           echo "  Or:  idm-upgrade-audit repair --dry-run" ;;
        2) echo "RESULT: Issues found (needs manual investigation)"
           echo "  Check AVC denials and service logs" ;;
    esac

    return $SEAUDIT_RC
}

# ── Subcommand: repair ───────────────────────────────────────────────

cmd_repair() {
    local dry_run=0

    for arg in "$@"; do
        case "$arg" in
            --dry-run) dry_run=1 ;;
            --from-hook) export SEAUDIT_FROM_HOOK=1 ;;
        esac
    done

    check_bootc

    if [[ "$dry_run" == "1" ]]; then
        report_header "n/a" "repair --dry-run"
    else
        report_header "n/a" "repair"
    fi

    SEAUDIT_CHANGES=0
    local repair_start_ts
    repair_start_ts=$(date "+%m/%d/%Y %H:%M:%S")

    echo "LAYER 1: Policy Modules"
    seaudit_load_policy_modules "$dry_run"

    echo ""
    echo "LAYER 2: File Context Relabeling"
    seaudit_relabel_contexts "$dry_run"

    echo ""
    echo "LAYER 3: Boolean Reconciliation"
    seaudit_reconcile_booleans "$dry_run"

    echo ""
    if [[ "$dry_run" == "1" ]]; then
        echo "DRY RUN COMPLETE — no changes made"
        echo "  Run without --dry-run to apply fixes"
    else
        echo "REPAIR COMPLETE — $SEAUDIT_CHANGES changes applied"
        echo ""
        echo "Running post-repair validation..."
        echo ""
        SEAUDIT_RC=0
        seaudit_validate "" "$repair_start_ts"
        case $SEAUDIT_RC in
            0) echo "POST-REPAIR: All checks pass" ;;
            *) echo "POST-REPAIR: Issues remain (rc=$SEAUDIT_RC)" ;;
        esac
        return $SEAUDIT_RC
    fi
}

# ── Main dispatch ────────────────────────────────────────────────────

if [[ $# -eq 0 ]]; then
    usage >&2
    exit 1
fi

SUBCOMMAND="$1"
shift

case "$SUBCOMMAND" in
    snapshot) cmd_snapshot "$@" ;;
    validate) cmd_validate "$@" ;;
    repair)   cmd_repair "$@" ;;
    -h|--help|help) usage; exit 0 ;;
    *)
        echo "ERROR: Unknown command: $SUBCOMMAND" >&2
        usage >&2
        exit 1
        ;;
esac
