#!/bin/bash
# scripts/lib/selinux-audit.sh — Shared SELinux audit functions for bootc IdM
#
# Source this file from idm-upgrade-audit.sh or post-upgrade hooks.
# All public functions are prefixed seaudit_.
#
# Env vars for test/hook control:
#   SEAUDIT_ROOT       — filesystem root prefix (for testing with fake paths)
#   SEAUDIT_FROM_HOOK  — set to 1 to suppress colored stdout (journald only)
#   SEAUDIT_TEST_CALL_LOG — file to log mock calls to (testing only)

# ── Constants ────────────────────────────────────────────────────────

SEAUDIT_DIR="${SEAUDIT_DIR:-/var/lib/idm-image-mode/upgrade-audit}"
SEAUDIT_ROOT="${SEAUDIT_ROOT:-}"

SEAUDIT_IPA_DIRS=(
    /var/lib/dirsrv /var/lib/ipa /var/lib/certmonger /var/lib/pki
    /var/lib/softhsm /var/lib/sss /var/kerberos
    /run/ahdapa /etc/ahdapa /var/lib/ahdapa
    /var/lib/httpd /run/httpd
)

declare -A SEAUDIT_REQUIRED_BOOLEANS=(
    [httpd_can_network_connect]=on
    [httpd_can_connect_ldap]=on
    [httpd_manage_ipa]=on
)

SEAUDIT_CHANGES=0
SEAUDIT_RC=0

# ── Internal helpers ─────────────────────────────────────────────────

_seaudit_log() {
    if [[ "${SEAUDIT_FROM_HOOK:-0}" == "1" ]]; then
        logger -t idm-upgrade-audit "$*"
    else
        echo "seaudit: $*"
        logger -t idm-upgrade-audit "$*" 2>/dev/null || true
    fi
}

_seaudit_ostree_check() {
    if [[ ! -f "${SEAUDIT_ROOT}/run/ostree-booted" ]]; then
        _seaudit_log "Not a bootc system — skipping"
        return 1
    fi
    return 0
}

_seaudit_policy_dir() {
    echo "${SEAUDIT_ROOT}/usr/share/selinux/packages"
}

_seaudit_file_contexts_path() {
    echo "${SEAUDIT_ROOT}/etc/selinux/targeted/contexts/files/file_contexts"
}

_seaudit_file_contexts_pre_path() {
    echo "${SEAUDIT_ROOT}/var/lib/idm-image-mode/.file_contexts.pre"
}

# ── Layer 1: Policy Modules ─────────────────────────────────────────

seaudit_load_policy_modules() {
    local dry_run="${1:-0}"

    _seaudit_ostree_check || return 0

    if ! command -v semodule &>/dev/null; then
        _seaudit_log "WARNING: semodule not found — skipping policy check"
        return 0
    fi

    local policy_dir
    policy_dir=$(_seaudit_policy_dir)
    [[ -d "$policy_dir" ]] || return 0

    local loaded
    loaded=$(semodule -l 2>/dev/null | awk '{print $1}')

    local checksum_dir="${SEAUDIT_DIR}/.module-checksums"
    mkdir -p "$checksum_dir" 2>/dev/null || true

    local pp mod_name current_hash stored_hash new_hash
    for pp in "$policy_dir"/*.pp; do
        [[ -f "$pp" ]] || continue
        mod_name=$(basename "$pp" .pp)
        new_hash=$(sha256sum "$pp" 2>/dev/null | awk '{print $1}')

        if ! echo "$loaded" | grep -qx "$mod_name"; then
            if [[ "$dry_run" == "1" ]]; then
                _seaudit_log "WOULD load new module: $mod_name"
            else
                _seaudit_log "Loading new policy module: $mod_name"
                if semodule -i "$pp" 2>&1; then
                    SEAUDIT_CHANGES=$((SEAUDIT_CHANGES + 1))
                    echo "$new_hash" > "$checksum_dir/${mod_name}.pp.sha256"
                else
                    _seaudit_log "WARNING: semodule -i $pp failed"
                fi
            fi
        else
            stored_hash=""
            [[ -f "$checksum_dir/${mod_name}.pp.sha256" ]] && \
                stored_hash=$(cat "$checksum_dir/${mod_name}.pp.sha256" 2>/dev/null)

            if [[ -n "$stored_hash" && -n "$new_hash" && "$stored_hash" != "$new_hash" ]]; then
                if [[ "$dry_run" == "1" ]]; then
                    _seaudit_log "WOULD update module: $mod_name (checksum changed)"
                else
                    _seaudit_log "Updating policy module: $mod_name"
                    if semodule -i "$pp" 2>&1; then
                        SEAUDIT_CHANGES=$((SEAUDIT_CHANGES + 1))
                        echo "$new_hash" > "$checksum_dir/${mod_name}.pp.sha256"
                    else
                        _seaudit_log "WARNING: semodule -i $pp update failed"
                    fi
                fi
            else
                # Store checksum if not yet tracked
                [[ -z "$stored_hash" ]] && echo "$new_hash" > "$checksum_dir/${mod_name}.pp.sha256"
            fi
        fi
    done
}

# ── Layer 2: File Context Relabeling ─────────────────────────────────

seaudit_relabel_contexts() {
    local dry_run="${1:-0}"

    _seaudit_ostree_check || return 0

    if ! command -v restorecon &>/dev/null; then
        _seaudit_log "WARNING: restorecon not found — skipping relabel"
        return 0
    fi

    local fc_file fc_pre
    fc_file=$(_seaudit_file_contexts_path)
    fc_pre=$(_seaudit_file_contexts_pre_path)

    if [[ ! -f "$fc_file" ]]; then
        _seaudit_log "No file_contexts found — skipping relabel"
        return 0
    fi

    if [[ -f "$fc_pre" ]]; then
        if ! diff -q "$fc_pre" "$fc_file" &>/dev/null; then
            if [[ "$dry_run" == "1" ]]; then
                _seaudit_log "WOULD run diff-based relabel (file_contexts changed)"
                diff "$fc_pre" "$fc_file" 2>/dev/null | head -20 || true
            else
                _seaudit_log "file_contexts changed — running diff-based relabel"
                fixfiles -C "$fc_pre" restore 2>&1 | while IFS= read -r line; do
                    [[ -n "$line" ]] && _seaudit_log "  $line"
                done
                SEAUDIT_CHANGES=$((SEAUDIT_CHANGES + 1))
            fi
        else
            _seaudit_log "file_contexts unchanged — no relabel needed"
        fi
    else
        _seaudit_log "No file_contexts baseline — running targeted relabel"
        local dir
        for dir in "${SEAUDIT_IPA_DIRS[@]}"; do
            local full_dir="${SEAUDIT_ROOT}${dir}"
            if [[ -e "$full_dir" ]]; then
                if [[ "$dry_run" == "1" ]]; then
                    _seaudit_log "WOULD relabel: $dir"
                    restorecon -nv "$full_dir" 2>&1 || true
                else
                    local output
                    output=$(restorecon -Rv "$full_dir" 2>&1) || true
                    if [[ -n "$output" ]]; then
                        _seaudit_log "Relabeled: $dir"
                        SEAUDIT_CHANGES=$((SEAUDIT_CHANGES + 1))
                    fi
                fi
            fi
        done
    fi

    # Save baseline for next run (not in dry-run)
    if [[ "$dry_run" != "1" ]]; then
        local pre_dir
        pre_dir=$(dirname "$fc_pre")
        mkdir -p "$pre_dir" 2>/dev/null || true
        cp -f "$fc_file" "$fc_pre" 2>/dev/null || true
    fi
}

# ── Layer 3: Boolean Reconciliation ──────────────────────────────────

seaudit_reconcile_booleans() {
    local dry_run="${1:-0}"

    _seaudit_ostree_check || return 0

    if ! command -v getsebool &>/dev/null; then
        _seaudit_log "WARNING: getsebool not found — skipping boolean check"
        return 0
    fi

    local bool required current
    for bool in "${!SEAUDIT_REQUIRED_BOOLEANS[@]}"; do
        required="${SEAUDIT_REQUIRED_BOOLEANS[$bool]}"
        current=$(getsebool "$bool" 2>/dev/null | awk -F'> *' '{print $2}' || echo "")

        if [[ -n "$current" && "$current" != "$required" ]]; then
            if [[ "$dry_run" == "1" ]]; then
                _seaudit_log "WOULD set boolean $bool=$required (currently $current)"
            else
                _seaudit_log "Setting boolean $bool=$required (was $current)"
                setsebool -P "$bool" "$required" 2>/dev/null || \
                    _seaudit_log "WARNING: setsebool -P $bool $required failed"
                SEAUDIT_CHANGES=$((SEAUDIT_CHANGES + 1))
            fi
        fi
    done
}

# ── Snapshot ─────────────────────────────────────────────────────────

seaudit_snapshot_state() {
    local output_dir="$1"

    _seaudit_ostree_check || return 0

    mkdir -p "$output_dir"

    # modules.list
    semodule -l 2>/dev/null | awk '{print $1}' > "$output_dir/modules.list"

    # module checksums
    local policy_dir checksum_dir pp mod_name
    policy_dir=$(_seaudit_policy_dir)
    checksum_dir="$output_dir/module-checksums"
    mkdir -p "$checksum_dir"
    if [[ -d "$policy_dir" ]]; then
        for pp in "$policy_dir"/*.pp; do
            [[ -f "$pp" ]] || continue
            mod_name=$(basename "$pp")
            sha256sum "$pp" 2>/dev/null | awk '{print $1}' > "$checksum_dir/${mod_name}.sha256"
        done
    fi

    # booleans.state
    getsebool -a 2>/dev/null > "$output_dir/booleans.state"

    # file-contexts.snapshot
    local fc_file
    fc_file=$(_seaudit_file_contexts_path)
    if [[ -f "$fc_file" ]]; then
        cp "$fc_file" "$output_dir/file-contexts.snapshot"
    else
        touch "$output_dir/file-contexts.snapshot"
    fi

    # ipa-paths.contexts
    local dir
    : > "$output_dir/ipa-paths.contexts"
    for dir in "${SEAUDIT_IPA_DIRS[@]}"; do
        local full_dir="${SEAUDIT_ROOT}${dir}"
        if [[ -d "$full_dir" ]]; then
            ls -laZ "$full_dir" 2>/dev/null >> "$output_dir/ipa-paths.contexts"
        fi
    done

    # services.state
    {
        ipactl status 2>/dev/null || echo "ipactl: not available"
        echo "---"
        for svc in dirsrv httpd certmonger ahdapa gssproxy; do
            local state
            state=$(systemctl is-active "$svc" 2>/dev/null || echo "unknown")
            echo "$svc: $state"
        done
    } > "$output_dir/services.state"

    # avc-denials.log — ausearch returns 1 when no denials found
    ausearch -m avc -ts boot 2>/dev/null > "$output_dir/avc-denials.log" || \
        : > "$output_dir/avc-denials.log"

    # rpm-versions.txt
    {
        rpm -q freeipa-server 2>/dev/null || echo "freeipa-server: not installed"
        rpm -q selinux-policy 2>/dev/null || echo "selinux-policy: not installed"
        rpm -q ahdapa 2>/dev/null || echo "ahdapa: not installed"
    } > "$output_dir/rpm-versions.txt"

    # metadata.json
    local ts hostname_f image_ref
    ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    hostname_f=$(hostname -f 2>/dev/null || echo "unknown")
    image_ref=$(bootc status --json 2>/dev/null | grep -o '"image":"[^"]*"' || echo '"image":"unknown"')

    cat > "$output_dir/metadata.json" <<JSONEOF
{
  "timestamp": "$ts",
  "hostname": "$hostname_f",
  $image_ref,
  "freeipa_version": "$(rpm -q freeipa-server 2>/dev/null || echo unknown)",
  "selinux_policy_version": "$(rpm -q selinux-policy 2>/dev/null || echo unknown)"
}
JSONEOF

    # Update latest symlink
    local parent_dir
    parent_dir=$(dirname "$output_dir")
    ln -sfn "$output_dir" "$parent_dir/latest" 2>/dev/null || true

    _seaudit_log "Snapshot saved: $output_dir"
}

# ── Validate ─────────────────────────────────────────────────────────

seaudit_validate() {
    local snapshot_dir="${1:-}"
    local since_ts="${2:-boot}"
    SEAUDIT_RC=0

    _seaudit_ostree_check || return 0

    local no_baseline=0
    if [[ -z "$snapshot_dir" || ! -d "$snapshot_dir" ]]; then
        _seaudit_log "No snapshot baseline — running current-state checks only"
        no_baseline=1
    fi

    # Check 1: Policy modules
    local loaded
    loaded=$(semodule -l 2>/dev/null | awk '{print $1}')

    if [[ "$no_baseline" == "0" && -f "$snapshot_dir/modules.list" ]]; then
        local mod
        while IFS= read -r mod; do
            [[ -z "$mod" ]] && continue
            if ! echo "$loaded" | grep -qx "$mod"; then
                _seaudit_log "MISSING module: $mod (was in snapshot)"
                SEAUDIT_RC=1
            fi
        done < "$snapshot_dir/modules.list"
    fi

    # Also check that all .pp files in policy dir are loaded
    local policy_dir
    policy_dir=$(_seaudit_policy_dir)
    if [[ -d "$policy_dir" ]]; then
        local pp mod_name
        for pp in "$policy_dir"/*.pp; do
            [[ -f "$pp" ]] || continue
            mod_name=$(basename "$pp" .pp)
            if ! echo "$loaded" | grep -qx "$mod_name"; then
                _seaudit_log "UNLOADED module: $mod_name (.pp exists but not in policy store)"
                [[ "$SEAUDIT_RC" -lt 1 ]] && SEAUDIT_RC=1
            fi
        done
    fi

    # Check 2: Booleans
    local bool required current
    for bool in "${!SEAUDIT_REQUIRED_BOOLEANS[@]}"; do
        required="${SEAUDIT_REQUIRED_BOOLEANS[$bool]}"
        current=$(getsebool "$bool" 2>/dev/null | awk -F'> *' '{print $2}' || echo "")
        if [[ -n "$current" && "$current" != "$required" ]]; then
            _seaudit_log "BOOLEAN DRIFT: $bool=$current (expected $required)"
            [[ "$SEAUDIT_RC" -lt 1 ]] && SEAUDIT_RC=1
        fi
    done

    # Check 3: Services
    seaudit_check_services

    # Check 4: AVC denials (since $since_ts)
    local avc_count=0
    avc_count=$(ausearch -m avc -ts "$since_ts" 2>/dev/null | grep -c "^type=AVC") || avc_count=0

    # Fallback: ausearch can return <no matches> even when AVCs exist in audit.log
    if [[ "$avc_count" -eq 0 ]]; then
        local audit_log="${SEAUDIT_ROOT}/var/log/audit/audit.log"
        if [[ -r "$audit_log" ]]; then
            if [[ "$since_ts" == "boot" ]]; then
                avc_count=$(grep -c "^type=AVC" "$audit_log") || avc_count=0
            else
                # Epoch-filter: parse msg=audit(EPOCH.xxx:yyy) and compare
                local since_epoch
                since_epoch=$(date -d "$since_ts" +%s 2>/dev/null) || since_epoch=0
                if [[ "$since_epoch" -gt 0 ]]; then
                    avc_count=$(awk -v cutoff="$since_epoch" '
                        /^type=AVC/ {
                            match($0, /msg=audit\(([0-9]+)\./, m)
                            if (m[1]+0 >= cutoff) count++
                        }
                        END { print count+0 }
                    ' "$audit_log") || avc_count=0
                else
                    avc_count=$(grep -c "^type=AVC" "$audit_log") || avc_count=0
                fi
            fi
        fi
    fi

    if [[ "$avc_count" -gt 0 ]]; then
        _seaudit_log "AVC DENIALS: $avc_count detected"
        [[ "$SEAUDIT_RC" -lt 2 ]] && SEAUDIT_RC=2
    fi

    return 0
}

# ── Service Health Check ─────────────────────────────────────────────

seaudit_check_services() {
    local svc state

    # dirsrv runs as an instance unit (dirsrv@REALM.service), not plain "dirsrv"
    local dirsrv_active=0
    if systemctl list-units 'dirsrv@*' --no-legend 2>/dev/null | grep -q 'active'; then
        dirsrv_active=1
    elif systemctl is-active dirsrv &>/dev/null; then
        dirsrv_active=1
    fi
    if [[ "$dirsrv_active" -eq 0 ]]; then
        _seaudit_log "SERVICE DOWN: dirsrv (no active dirsrv@* instance found)"
        [[ "$SEAUDIT_RC" -lt 2 ]] && SEAUDIT_RC=2
    fi

    for svc in httpd certmonger; do
        state=$(systemctl is-active "$svc" 2>/dev/null || echo "unknown")
        if [[ "$state" != "active" ]]; then
            _seaudit_log "SERVICE DOWN: $svc ($state)"
            [[ "$SEAUDIT_RC" -lt 2 ]] && SEAUDIT_RC=2
        fi
    done

    # ahdapa is optional
    if command -v ahdapactl &>/dev/null; then
        state=$(systemctl is-active ahdapa 2>/dev/null || echo "unknown")
        if [[ "$state" != "active" ]]; then
            _seaudit_log "SERVICE DOWN: ahdapa ($state) — may be caused by missing SELinux policy"
            [[ "$SEAUDIT_RC" -lt 1 ]] && SEAUDIT_RC=1
        fi
    fi
}
