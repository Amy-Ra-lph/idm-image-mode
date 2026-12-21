#!/bin/bash
# tests/test-upgrade-audit-cli.sh — CLI interface tests for idm-upgrade-audit.sh
# Tests subcommand parsing, flags, and exit codes on a non-bootc host.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${SCRIPT_DIR}/../scripts/lib/common.sh"

AUDIT_SCRIPT="${REPO_DIR}/scripts/idm-upgrade-audit.sh"
PASS=0 FAIL=0 TOTAL=0

assert_eq() {
    TOTAL=$((TOTAL+1))
    if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: expected '$2', got '$1'"; fi
}
assert_rc() {
    TOTAL=$((TOTAL+1))
    if [[ "$1" -eq "$2" ]]; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: expected rc=$2, got rc=$1"; fi
}
assert_contains() {
    TOTAL=$((TOTAL+1))
    if echo "$1" | grep -qi "$2"; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: output does not contain '$2'"; fi
}

log_section "idm-upgrade-audit CLI Tests"

# Test 1: no args shows usage
test_usage_shown_no_args() {
    local output rc=0
    output=$(bash "$AUDIT_SCRIPT" 2>&1) || rc=$?
    assert_rc "$rc" 1 "no-args: exits with rc=1"
    assert_contains "$output" "usage" "no-args: shows usage text"
}
test_usage_shown_no_args

# Test 2: unknown subcommand
test_unknown_subcommand() {
    local output rc=0
    output=$(bash "$AUDIT_SCRIPT" badcmd 2>&1) || rc=$?
    assert_rc "$rc" 1 "unknown-cmd: exits with rc=1"
    assert_contains "$output" "unknown" "unknown-cmd: reports unknown command"
}
test_unknown_subcommand

# Test 3: snapshot subcommand accepted (exits 0 on non-bootc)
test_snapshot_subcommand_accepted() {
    local rc=0
    bash "$AUDIT_SCRIPT" snapshot >/dev/null 2>&1 || rc=$?
    assert_rc "$rc" 0 "snapshot: exits 0 on non-bootc host"
}
test_snapshot_subcommand_accepted

# Test 4: validate subcommand accepted
test_validate_subcommand_accepted() {
    local rc=0
    bash "$AUDIT_SCRIPT" validate >/dev/null 2>&1 || rc=$?
    assert_rc "$rc" 0 "validate: exits 0 on non-bootc host"
}
test_validate_subcommand_accepted

# Test 5: repair --dry-run flag parses
test_repair_dry_run_flag() {
    local output rc=0
    output=$(bash "$AUDIT_SCRIPT" repair --dry-run 2>&1) || rc=$?
    assert_rc "$rc" 0 "repair-dry-run: exits 0 on non-bootc host"
}
test_repair_dry_run_flag

# Test 6: repair --from-hook flag
test_repair_from_hook_flag() {
    local output rc=0
    output=$(bash "$AUDIT_SCRIPT" repair --from-hook 2>&1) || rc=$?
    assert_rc "$rc" 0 "repair-from-hook: exits 0 on non-bootc host"
}
test_repair_from_hook_flag

# Test 7: validate --against flag
test_validate_against_flag() {
    local output rc=0
    output=$(bash "$AUDIT_SCRIPT" validate --against=/tmp/nonexistent-snap 2>&1) || rc=$?
    assert_rc "$rc" 0 "validate-against: exits 0 on non-bootc host"
}
test_validate_against_flag

# Test 8: non-bootc reports "not a bootc system" for all subcommands
test_non_bootc_clean_exit() {
    local output
    output=$(bash "$AUDIT_SCRIPT" snapshot 2>&1)
    assert_contains "$output" "not a bootc system" "non-bootc-snapshot: reports not bootc"
    output=$(bash "$AUDIT_SCRIPT" validate 2>&1)
    assert_contains "$output" "not a bootc system" "non-bootc-validate: reports not bootc"
    output=$(bash "$AUDIT_SCRIPT" repair 2>&1)
    assert_contains "$output" "not a bootc system" "non-bootc-repair: reports not bootc"
}
test_non_bootc_clean_exit

# ── Summary ──────────────────────────────────────────────────────────
log_section "Results: $PASS/$TOTAL passed, $FAIL failed"
[[ $FAIL -eq 0 ]] && exit 0 || exit 1
