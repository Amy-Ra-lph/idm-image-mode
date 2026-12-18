#!/bin/bash
# tests/test-hook-ordering.sh — Verify hook classification and wrapper behavior

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${SCRIPT_DIR}/../scripts/lib/common.sh"

PASS=0 FAIL=0 TOTAL=0

assert_eq() {
    TOTAL=$((TOTAL+1))
    if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: expected '$2', got '$1'"; fi
}
assert_contains() {
    TOTAL=$((TOTAL+1))
    if echo "$1" | grep -q "$2"; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: output does not contain '$2'"; fi
}

log_section "Hook Ordering Tests"

# Test 1: pre-upgrade hooks are 0x-* numbered
test_pre_hooks_found() {
    local hooks_dir="${REPO_DIR}/config/post-upgrade.d"
    local pre_hooks
    pre_hooks=$(find "$hooks_dir" -maxdepth 1 -name '0[0-9]-*.sh' 2>/dev/null | wc -l)
    # 05-selinux-relabel.sh should be classified as pre-upgrade
    assert_eq "$(( pre_hooks > 0 ? 1 : 0 ))" "1" "pre-hooks: at least one 0x-* hook exists"
}
test_pre_hooks_found

# Test 2: post-upgrade hooks are 1x+ numbered
test_post_hooks_found() {
    local hooks_dir="${REPO_DIR}/config/post-upgrade.d"
    local post_hooks
    post_hooks=$(find "$hooks_dir" -maxdepth 1 -name '[1-9][0-9]-*.sh' 2>/dev/null | wc -l)
    # 10-oauth2-schema.sh and 20-ahdapa.sh should be post-upgrade
    assert_eq "$(( post_hooks > 0 ? 1 : 0 ))" "1" "post-hooks: at least one 1x+ hook exists"
}
test_post_hooks_found

# Test 3: wrapper sources lib or calls main script
test_wrapper_sources_lib() {
    local wrapper="${REPO_DIR}/config/post-upgrade.d/05-selinux-relabel.sh"
    local content
    content=$(cat "$wrapper")
    # Should reference either the main script or the shared lib
    local has_ref=0
    echo "$content" | grep -q "idm-upgrade-audit" && has_ref=1
    echo "$content" | grep -q "selinux-audit.sh" && has_ref=1
    assert_eq "$has_ref" "1" "wrapper: references audit script or lib"
}
test_wrapper_sources_lib

# Test 4: wrapper has fallback if main script missing
test_wrapper_fallback() {
    local wrapper="${REPO_DIR}/config/post-upgrade.d/05-selinux-relabel.sh"
    local content
    content=$(cat "$wrapper")
    # Should have else/elif/fallback branch
    local has_fallback=0
    echo "$content" | grep -q "else\|elif\|fallback\|restorecon" && has_fallback=1
    assert_eq "$has_fallback" "1" "wrapper: has fallback for missing audit script"
}
test_wrapper_fallback

# Test 5: idm-post-upgrade.sh has pre-upgrade hook function
test_pre_upgrade_function() {
    local upgrade_script="${REPO_DIR}/config/idm-post-upgrade.sh"
    local content
    content=$(cat "$upgrade_script")
    assert_contains "$content" "run_pre_upgrade_hooks\|run_pre_hooks" "post-upgrade: has pre-upgrade hook function"
}
test_pre_upgrade_function

# Test 6: pre-upgrade hooks run BEFORE ipa-server-upgrade
test_pre_hooks_before_upgrade() {
    local upgrade_script="${REPO_DIR}/config/idm-post-upgrade.sh"
    local pre_line upgrade_line
    # Find the call sites inside the version-change block (not the function
    # definition, not comments). The call to run_pre_upgrade_hooks inside the
    # if-block must come before the if ipa-server-upgrade line.
    pre_line=$(grep -n "run_pre_upgrade_hooks$" "$upgrade_script" | tail -1 | cut -d: -f1)
    upgrade_line=$(grep -n "if ipa-server-upgrade" "$upgrade_script" | head -1 | cut -d: -f1)
    if [[ -n "$pre_line" && -n "$upgrade_line" ]]; then
        assert_eq "$(( pre_line < upgrade_line ? 1 : 0 ))" "1" "ordering: pre-hooks before ipa-server-upgrade"
    else
        TOTAL=$((TOTAL+1)); FAIL=$((FAIL+1))
        log_err "ordering: could not find pre_hooks or ipa-server-upgrade lines"
    fi
}
test_pre_hooks_before_upgrade

# Test 7: BIB systemd preset file exists
test_bib_preset_exists() {
    local preset="${REPO_DIR}/config/85-idm-image-mode.preset"
    TOTAL=$((TOTAL+1))
    if [[ -f "$preset" ]]; then
        PASS=$((PASS+1)); log_ok "preset: 85-idm-image-mode.preset exists"
    else
        FAIL=$((FAIL+1)); log_err "preset: 85-idm-image-mode.preset not found"
    fi
    # Verify it enables both services
    assert_contains "$(cat "$preset")" "enable idm-firstboot.service" "preset: enables idm-firstboot"
    assert_contains "$(cat "$preset")" "enable idm-post-upgrade.service" "preset: enables idm-post-upgrade"
}
test_bib_preset_exists

# Test 8: Containerfiles reference preset
test_containerfile_preset_copy() {
    local cf_f44="${REPO_DIR}/Containerfile.server"
    local cf_f45="${REPO_DIR}/Containerfile.server-f45"
    assert_contains "$(cat "$cf_f44")" "85-idm-image-mode.preset" "containerfile-f44: copies preset"
    assert_contains "$(cat "$cf_f45")" "85-idm-image-mode.preset" "containerfile-f45: copies preset"
}
test_containerfile_preset_copy

# ── Summary ──────────────────────────────────────────────────────────
log_section "Results: $PASS/$TOTAL passed, $FAIL failed"
[[ $FAIL -eq 0 ]] && exit 0 || exit 1
