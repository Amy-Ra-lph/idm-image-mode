#!/bin/bash
# tests/test-selinux-audit.sh — Unit tests for selinux-audit.sh
# Runs outside bootc — mocks SELinux commands to test logic paths.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${SCRIPT_DIR}/../scripts/lib/common.sh"

PASS=0 FAIL=0 TOTAL=0
MOCK_DIR=""
TEST_TMPDIR=""

assert_eq() {
    TOTAL=$((TOTAL+1))
    if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: expected '$2', got '$1'"; fi
}
assert_file_exists() {
    TOTAL=$((TOTAL+1))
    if [[ -f "$1" ]]; then PASS=$((PASS+1)); log_ok "$2"
    else FAIL=$((FAIL+1)); log_err "$2: file not found: $1"; fi
}
assert_file_not_exists() {
    TOTAL=$((TOTAL+1))
    if [[ ! -f "$1" ]]; then PASS=$((PASS+1)); log_ok "$2"
    else FAIL=$((FAIL+1)); log_err "$2: file should not exist: $1"; fi
}
assert_rc() {
    TOTAL=$((TOTAL+1))
    if [[ "$1" -eq "$2" ]]; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: expected rc=$2, got rc=$1"; fi
}
assert_contains() {
    TOTAL=$((TOTAL+1))
    if echo "$1" | grep -q "$2"; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: output does not contain '$2'"; fi
}
assert_file_contains() {
    TOTAL=$((TOTAL+1))
    if [[ -f "$1" ]] && grep -q "$2" "$1"; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: file '$1' does not contain '$2'"; fi
}

# ── Mock Setup ──────────────────────────────────────────────────────
setup_mocks() {
    MOCK_DIR=$(mktemp -d)
    TEST_TMPDIR=$(mktemp -d)

    # Mock semodule — returns a list of loaded modules
    cat > "$MOCK_DIR/semodule" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-l" ]]; then
    echo "base"
    echo "httpd"
    echo "ahdapa"
    exit 0
elif [[ "${1:-}" == "-i" ]]; then
    echo "semodule: loading $2" >> "${SEAUDIT_TEST_CALL_LOG:-/dev/null}"
    exit 0
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/semodule"

    # Mock getsebool
    cat > "$MOCK_DIR/getsebool" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-a" ]]; then
    echo "httpd_can_network_connect --> on"
    echo "httpd_can_connect_ldap --> on"
    echo "httpd_manage_ipa --> on"
    exit 0
fi
# Single boolean query
case "$1" in
    httpd_can_network_connect) echo "httpd_can_network_connect --> on" ;;
    httpd_can_connect_ldap)    echo "httpd_can_connect_ldap --> on" ;;
    httpd_manage_ipa)          echo "httpd_manage_ipa --> on" ;;
    *) echo "$1 --> off" ;;
esac
exit 0
MOCK
    chmod +x "$MOCK_DIR/getsebool"

    # Mock setsebool
    cat > "$MOCK_DIR/setsebool" <<'MOCK'
#!/bin/bash
echo "setsebool: $*" >> "${SEAUDIT_TEST_CALL_LOG:-/dev/null}"
exit 0
MOCK
    chmod +x "$MOCK_DIR/setsebool"

    # Mock ausearch — no denials by default (rc=1)
    cat > "$MOCK_DIR/ausearch" <<'MOCK'
#!/bin/bash
exit 1
MOCK
    chmod +x "$MOCK_DIR/ausearch"

    # Mock restorecon
    cat > "$MOCK_DIR/restorecon" <<'MOCK'
#!/bin/bash
echo "restorecon: $*" >> "${SEAUDIT_TEST_CALL_LOG:-/dev/null}"
exit 0
MOCK
    chmod +x "$MOCK_DIR/restorecon"

    # Mock fixfiles
    cat > "$MOCK_DIR/fixfiles" <<'MOCK'
#!/bin/bash
echo "fixfiles: $*" >> "${SEAUDIT_TEST_CALL_LOG:-/dev/null}"
exit 0
MOCK
    chmod +x "$MOCK_DIR/fixfiles"

    # Mock rpm
    cat > "$MOCK_DIR/rpm" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-q" ]]; then
    case "${2:-}" in
        freeipa-server) echo "freeipa-server-4.12.0-1.fc44.x86_64" ;;
        selinux-policy) echo "selinux-policy-41.5-1.fc44.noarch" ;;
        ahdapa)         echo "ahdapa-0.3.0-1.fc44.x86_64" ;;
        *) echo "package $2 is not installed"; exit 1 ;;
    esac
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/rpm"

    # Mock ipactl
    cat > "$MOCK_DIR/ipactl" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "status" ]]; then
    echo "Directory Service: RUNNING"
    echo "krb5kdc Service: RUNNING"
    echo "kadmin Service: RUNNING"
    echo "httpd Service: RUNNING"
    echo "ipa-custodia Service: RUNNING"
    echo "pki-tomcatd Service: RUNNING"
    echo "ipa-otpd Service: RUNNING"
    echo "ipa-dnskeysyncd Service: RUNNING"
    echo "ipa: INFO: The ipactl command was successful"
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/ipactl"

    # Mock systemctl
    cat > "$MOCK_DIR/systemctl" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "is-active" ]]; then
    echo "active"
    exit 0
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/systemctl"

    # Mock logger (no-op)
    cat > "$MOCK_DIR/logger" <<'MOCK'
#!/bin/bash
exit 0
MOCK
    chmod +x "$MOCK_DIR/logger"

    # Mock hostname
    cat > "$MOCK_DIR/hostname" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-f" ]]; then echo "idm1.example.com"
elif [[ "${1:-}" == "-d" ]]; then echo "example.com"
else echo "idm1"
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/hostname"

    # Mock bootc
    cat > "$MOCK_DIR/bootc" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "status" ]]; then
    echo '{"image":"quay.io/fedora/fedora-bootc:44"}'
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/bootc"

    # Mock ldapwhoami
    cat > "$MOCK_DIR/ldapwhoami" <<'MOCK'
#!/bin/bash
echo "dn: gidNumber=0+uidNumber=0,cn=peercred,cn=external,cn=auth"
exit 0
MOCK
    chmod +x "$MOCK_DIR/ldapwhoami"

    # Create fake ostree-booted marker
    mkdir -p "$TEST_TMPDIR/run"
    touch "$TEST_TMPDIR/run/ostree-booted"

    # Create fake policy dir with a .pp file
    mkdir -p "$TEST_TMPDIR/usr/share/selinux/packages"
    echo "fake-policy-data" > "$TEST_TMPDIR/usr/share/selinux/packages/ahdapa.pp"
    echo "fake-httpd-policy" > "$TEST_TMPDIR/usr/share/selinux/packages/httpd.pp"

    # Create fake file_contexts
    mkdir -p "$TEST_TMPDIR/etc/selinux/targeted/contexts/files"
    echo '/var/lib/dirsrv(/.*)? system_u:object_r:dirsrv_var_lib_t:s0' > "$TEST_TMPDIR/etc/selinux/targeted/contexts/files/file_contexts"

    # Create fake IPA dirs
    mkdir -p "$TEST_TMPDIR/var/lib/dirsrv"
    mkdir -p "$TEST_TMPDIR/var/lib/ipa"
    mkdir -p "$TEST_TMPDIR/var/lib/idm-image-mode"

    # Prepend mocks to PATH
    export PATH="$MOCK_DIR:$PATH"
    export SEAUDIT_TEST_CALL_LOG="$TEST_TMPDIR/call.log"
    touch "$SEAUDIT_TEST_CALL_LOG"

    # Override paths used by selinux-audit.sh
    export SEAUDIT_ROOT="$TEST_TMPDIR"
    export SEAUDIT_DIR="$TEST_TMPDIR/var/lib/idm-image-mode/upgrade-audit"
}

teardown_mocks() {
    [[ -n "${MOCK_DIR:-}" ]] && rm -rf "$MOCK_DIR"
    [[ -n "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}
trap teardown_mocks EXIT

# ── Source the library under test ────────────────────────────────────
setup_mocks
source "${REPO_DIR}/scripts/lib/selinux-audit.sh"

# ── Tests ────────────────────────────────────────────────────────────

log_section "SELinux Audit Library Tests"

# Test 1: snapshot creates all expected files
test_snapshot_creates_all_files() {
    local snap_dir="$TEST_TMPDIR/snap-test-1"
    seaudit_snapshot_state "$snap_dir"

    assert_file_exists "$snap_dir/modules.list" "snapshot: modules.list created"
    assert_file_exists "$snap_dir/booleans.state" "snapshot: booleans.state created"
    assert_file_exists "$snap_dir/file-contexts.snapshot" "snapshot: file-contexts.snapshot created"
    assert_file_exists "$snap_dir/ipa-paths.contexts" "snapshot: ipa-paths.contexts created"
    assert_file_exists "$snap_dir/services.state" "snapshot: services.state created"
    assert_file_exists "$snap_dir/avc-denials.log" "snapshot: avc-denials.log created"
    assert_file_exists "$snap_dir/rpm-versions.txt" "snapshot: rpm-versions.txt created"
    assert_file_exists "$snap_dir/metadata.json" "snapshot: metadata.json created"
}
test_snapshot_creates_all_files

# Test 2: snapshot handles no AVC denials (ausearch rc=1)
test_snapshot_handles_no_denials() {
    local snap_dir="$TEST_TMPDIR/snap-test-2"
    seaudit_snapshot_state "$snap_dir"

    # avc-denials.log should exist but be empty (ausearch returns rc=1 = no denials)
    assert_file_exists "$snap_dir/avc-denials.log" "no-denials: avc-denials.log exists"
    local size
    size=$(wc -c < "$snap_dir/avc-denials.log")
    assert_eq "$size" "0" "no-denials: avc-denials.log is empty"
}
test_snapshot_handles_no_denials

# Test 3: checksum store created for .pp files
test_checksum_store_created() {
    local snap_dir="$TEST_TMPDIR/snap-test-3"
    seaudit_snapshot_state "$snap_dir"

    assert_file_exists "$snap_dir/module-checksums/ahdapa.pp.sha256" "checksums: ahdapa.pp.sha256 created"
    assert_file_exists "$snap_dir/module-checksums/httpd.pp.sha256" "checksums: httpd.pp.sha256 created"
}
test_checksum_store_created

# Test 4: validate in no-baseline mode (no snapshot dir)
test_validate_no_baseline_mode() {
    SEAUDIT_RC=99
    seaudit_validate "/nonexistent/path" 2>/dev/null || true
    # Should run checks and set RC — not crash
    assert_rc "$SEAUDIT_RC" 0 "no-baseline: returns rc=0 when current state OK"
}
test_validate_no_baseline_mode

# Test 5: validate detects missing module
test_validate_detects_missing_module() {
    local snap_dir="$TEST_TMPDIR/snap-test-5"
    mkdir -p "$snap_dir"
    # Snapshot claims 'custom_policy' was loaded
    printf '%s\n' "base" "httpd" "ahdapa" "custom_policy" > "$snap_dir/modules.list"

    SEAUDIT_RC=99
    seaudit_validate "$snap_dir" 2>/dev/null || true
    assert_rc "$SEAUDIT_RC" 1 "missing-module: returns rc=1 (auto-fixable)"
}
test_validate_detects_missing_module

# Test 6: validate detects boolean drift
test_validate_detects_boolean_drift() {
    # Override getsebool mock to return wrong value
    cat > "$MOCK_DIR/getsebool" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-a" ]]; then
    echo "httpd_can_network_connect --> off"
    echo "httpd_can_connect_ldap --> on"
    echo "httpd_manage_ipa --> on"
    exit 0
fi
case "$1" in
    httpd_can_network_connect) echo "httpd_can_network_connect --> off" ;;
    httpd_can_connect_ldap)    echo "httpd_can_connect_ldap --> on" ;;
    httpd_manage_ipa)          echo "httpd_manage_ipa --> on" ;;
esac
exit 0
MOCK

    SEAUDIT_RC=99
    seaudit_validate "" 2>/dev/null || true
    assert_rc "$SEAUDIT_RC" 1 "boolean-drift: returns rc=1 (auto-fixable)"

    # Restore original mock
    cat > "$MOCK_DIR/getsebool" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-a" ]]; then
    echo "httpd_can_network_connect --> on"
    echo "httpd_can_connect_ldap --> on"
    echo "httpd_manage_ipa --> on"
    exit 0
fi
case "$1" in
    httpd_can_network_connect) echo "httpd_can_network_connect --> on" ;;
    httpd_can_connect_ldap)    echo "httpd_can_connect_ldap --> on" ;;
    httpd_manage_ipa)          echo "httpd_manage_ipa --> on" ;;
esac
exit 0
MOCK
}
test_validate_detects_boolean_drift

# Test 7: dry-run makes no mutations
test_dry_run_no_side_effects() {
    # Clear call log
    > "$SEAUDIT_TEST_CALL_LOG"

    seaudit_load_policy_modules 1 2>/dev/null || true
    seaudit_relabel_contexts 1 2>/dev/null || true
    seaudit_reconcile_booleans 1 2>/dev/null || true

    # Call log should NOT contain mutating calls (semodule -i, setsebool -P,
    # restorecon -Rv, fixfiles). restorecon -nv (check mode) is OK in dry-run.
    local mutations=0
    mutations=$(grep -cE "^(semodule:|setsebool:|fixfiles:)" "$SEAUDIT_TEST_CALL_LOG" 2>/dev/null) || mutations=0
    local restorecon_mutate=0
    if grep -q "^restorecon:" "$SEAUDIT_TEST_CALL_LOG" 2>/dev/null; then
        restorecon_mutate=$(grep "^restorecon:" "$SEAUDIT_TEST_CALL_LOG" | grep -v "\-nv" | wc -l) || restorecon_mutate=0
    fi
    mutations=$((mutations + restorecon_mutate))
    assert_eq "$mutations" "0" "dry-run: no mutation calls recorded"
}
test_dry_run_no_side_effects

# Test 8: non-ostree exits clean
test_non_ostree_exits_clean() {
    # Remove the fake ostree-booted marker
    rm -f "$TEST_TMPDIR/run/ostree-booted"

    local output
    output=$(seaudit_load_policy_modules 0 2>&1)
    assert_contains "$output" "Not a bootc system" "non-ostree: reports not bootc"

    # Restore marker for any subsequent tests
    touch "$TEST_TMPDIR/run/ostree-booted"
}
test_non_ostree_exits_clean

# Test 9: grep -c on ausearch with no AVC lines does not produce stderr noise
test_validate_avc_no_stderr_noise() {
    # Mock ausearch to return non-AVC output (rc=0 but no AVC lines)
    cat > "$MOCK_DIR/ausearch" <<'MOCK'
#!/bin/bash
echo "type=SYSCALL msg=audit(123): arch=x86_64"
exit 0
MOCK
    chmod +x "$MOCK_DIR/ausearch"

    SEAUDIT_RC=0
    local stderr_output
    stderr_output=$(seaudit_validate "" 2>&1 >/dev/null) || true
    # Should NOT contain bash arithmetic errors from "0\n0"
    local has_arithmetic_err=0
    if echo "$stderr_output" | grep -q "syntax error in expression" 2>/dev/null; then
        has_arithmetic_err=1
    fi
    assert_eq "$has_arithmetic_err" "0" "avc-grep: no arithmetic error from grep -c"

    # Restore original ausearch mock (no denials)
    cat > "$MOCK_DIR/ausearch" <<'MOCK'
#!/bin/bash
exit 1
MOCK
    chmod +x "$MOCK_DIR/ausearch"
}
test_validate_avc_no_stderr_noise

# Test 10: missing semodule gracefully skips policy loading
test_missing_semodule_skips() {
    # Create a restricted PATH without semodule
    local restricted_dir
    restricted_dir=$(mktemp -d)
    # Copy all mocks except semodule
    for f in "$MOCK_DIR"/*; do
        local name
        name=$(basename "$f")
        [[ "$name" == "semodule" ]] && continue
        cp "$f" "$restricted_dir/$name"
    done

    local output
    output=$(PATH="$restricted_dir" seaudit_load_policy_modules 0 2>&1) || true
    assert_contains "$output" "semodule not found" "missing-semodule: warns about missing tool"

    rm -rf "$restricted_dir"
}
test_missing_semodule_skips

# Test 11: missing restorecon gracefully skips relabeling
test_missing_restorecon_skips() {
    local restricted_dir
    restricted_dir=$(mktemp -d)
    for f in "$MOCK_DIR"/*; do
        local name
        name=$(basename "$f")
        [[ "$name" == "restorecon" || "$name" == "fixfiles" ]] && continue
        cp "$f" "$restricted_dir/$name"
    done

    local output
    output=$(PATH="$restricted_dir" seaudit_relabel_contexts 0 2>&1) || true
    assert_contains "$output" "restorecon not found" "missing-restorecon: warns about missing tool"

    rm -rf "$restricted_dir"
}
test_missing_restorecon_skips

# Test 12: missing getsebool gracefully skips boolean reconciliation
test_missing_getsebool_skips() {
    local restricted_dir
    restricted_dir=$(mktemp -d)
    for f in "$MOCK_DIR"/*; do
        local name
        name=$(basename "$f")
        [[ "$name" == "getsebool" ]] && continue
        cp "$f" "$restricted_dir/$name"
    done

    local output
    output=$(PATH="$restricted_dir" seaudit_reconcile_booleans 0 2>&1) || true
    assert_contains "$output" "getsebool not found" "missing-getsebool: warns about missing tool"

    rm -rf "$restricted_dir"
}
test_missing_getsebool_skips

# Test 13: dirsrv instance unit detection (F1 — dirsrv@REALM.service)
test_dirsrv_instance_unit() {
    # Mock systemctl to return "inactive" for plain "dirsrv" but "active" for
    # instance units like "dirsrv@*"
    cat > "$MOCK_DIR/systemctl" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "is-active" ]]; then
    case "${2:-}" in
        dirsrv) echo "inactive"; exit 3 ;;
        dirsrv@*) echo "active"; exit 0 ;;
        *) echo "active"; exit 0 ;;
    esac
fi
if [[ "${1:-}" == "list-units" ]]; then
    echo "dirsrv@EXAMPLE-COM.service loaded active running"
    exit 0
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/systemctl"

    SEAUDIT_RC=0
    seaudit_check_services 2>/dev/null || true
    # Should NOT report dirsrv as down when instance unit is active
    assert_rc "$SEAUDIT_RC" 0 "dirsrv-instance: instance unit detected as active"

    # Restore default mock
    cat > "$MOCK_DIR/systemctl" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "is-active" ]]; then
    echo "active"
    exit 0
fi
exit 0
MOCK
    chmod +x "$MOCK_DIR/systemctl"
}
test_dirsrv_instance_unit

# Test 14: ausearch fallback to audit.log grep (F3)
test_ausearch_fallback_audit_log() {
    # Mock ausearch to return no matches (like the EnMaaS finding)
    cat > "$MOCK_DIR/ausearch" <<'MOCK'
#!/bin/bash
echo "<no matches>"
exit 1
MOCK
    chmod +x "$MOCK_DIR/ausearch"

    # Create a fake audit.log with real AVC entries
    mkdir -p "$TEST_TMPDIR/var/log/audit"
    cat > "$TEST_TMPDIR/var/log/audit/audit.log" <<'AUDITLOG'
type=AVC msg=audit(1734500000.123:456): avc:  denied  { read } for pid=1234 comm="httpd" name="private" scontext=system_u:system_r:httpd_t:s0 tcontext=system_u:object_r:dirsrv_var_lib_t:s0 tclass=dir permissive=0
type=SYSCALL msg=audit(1734500000.123:456): arch=x86_64 success=no
AUDITLOG

    SEAUDIT_RC=0
    seaudit_validate "" 2>/dev/null || true
    # Should detect AVC from audit.log fallback and set rc=2
    assert_rc "$SEAUDIT_RC" 2 "ausearch-fallback: detects AVCs from audit.log when ausearch fails"

    # Clean up
    rm -rf "$TEST_TMPDIR/var/log/audit"
    cat > "$MOCK_DIR/ausearch" <<'MOCK'
#!/bin/bash
exit 1
MOCK
    chmod +x "$MOCK_DIR/ausearch"
}
test_ausearch_fallback_audit_log

# Test 15: audit.log fallback respects since_ts epoch filter (F3 window regression)
test_ausearch_fallback_time_window() {
    cat > "$MOCK_DIR/ausearch" <<'MOCK'
#!/bin/bash
echo "<no matches>"
exit 1
MOCK
    chmod +x "$MOCK_DIR/ausearch"

    # Create audit.log with OLD AVC (epoch 1734500000 = Dec 2024) and
    # NEW AVC (epoch 1797800000 = ~Dec 2026)
    mkdir -p "$TEST_TMPDIR/var/log/audit"
    cat > "$TEST_TMPDIR/var/log/audit/audit.log" <<'AUDITLOG'
type=AVC msg=audit(1734500000.123:456): avc:  denied  { read } for pid=1234 comm="httpd" scontext=system_u:system_r:httpd_t:s0 tcontext=system_u:object_r:dirsrv_var_lib_t:s0 tclass=dir permissive=0
type=AVC msg=audit(1797800000.789:457): avc:  denied  { write } for pid=5678 comm="certmonger" scontext=system_u:system_r:certmonger_t:s0 tcontext=system_u:object_r:var_t:s0 tclass=file permissive=0
AUDITLOG

    # Validate with since_ts AFTER the old AVC but BEFORE the new one
    # Epoch 1797700000 is between the two AVCs
    # Convert to ausearch-compatible format: MM/DD/YYYY HH:MM:SS
    local filter_ts
    filter_ts=$(date -d @1797700000 "+%m/%d/%Y %H:%M:%S" 2>/dev/null || echo "12/18/2026 00:00:00")

    SEAUDIT_RC=0
    seaudit_validate "" "$filter_ts" 2>/dev/null || true
    # Should find only 1 AVC (the new one), not 2
    # rc=2 is correct (AVC found), but the count in log should be 1 not 2
    assert_rc "$SEAUDIT_RC" 2 "ausearch-window: detects new AVC after timestamp"

    # Now validate with since_ts AFTER both AVCs — should find 0
    local future_ts
    future_ts=$(date -d @1797900000 "+%m/%d/%Y %H:%M:%S" 2>/dev/null || echo "12/20/2026 00:00:00")

    SEAUDIT_RC=0
    seaudit_validate "" "$future_ts" 2>/dev/null || true
    assert_rc "$SEAUDIT_RC" 0 "ausearch-window: no AVCs after future timestamp"

    # Clean up
    rm -rf "$TEST_TMPDIR/var/log/audit"
    cat > "$MOCK_DIR/ausearch" <<'MOCK'
#!/bin/bash
exit 1
MOCK
    chmod +x "$MOCK_DIR/ausearch"
}
test_ausearch_fallback_time_window

# ── Summary ──────────────────────────────────────────────────────────
log_section "Results: $PASS/$TOTAL passed, $FAIL failed"
[[ $FAIL -eq 0 ]] && exit 0 || exit 1
