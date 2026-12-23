#!/bin/bash
# idm-post-upgrade — detect image version change, run ipa-server-upgrade
#
# Runs on every boot via idm-post-upgrade.service. Compares the current
# freeipa-server RPM version against a stamp file. On version change:
# backs up sysupgrade state and schema, then runs ipa-server-upgrade.

set -euo pipefail

STAMP_FILE="/var/lib/idm-image-mode/.image-version"
BACKUP_BASE="/var/lib/idm-image-mode/backups"
BREAKER_FILE="/var/lib/idm-image-mode/.upgrade-failures"
CONF="/etc/idm-image-mode/update-policy.conf"
CURRENT_VERSION=$(rpm -q freeipa-server 2>/dev/null || echo "unknown")
MAX_BACKUPS=3
POST_ROLLBACK_HOOK=""

if [[ -f "$CONF" ]]; then
    # shellcheck disable=SC1090
    source "$CONF"
fi

HOOKS_DIR="/usr/local/lib/idm-image-mode/post-upgrade.d"

log() { logger -t idm-post-upgrade "$*"; echo "idm-post-upgrade: $*"; }

derive_suffix_dn() {
    local domain
    domain=$(hostname -d 2>/dev/null || echo "")
    if [[ -z "$domain" ]] && [[ -f /etc/ipa/default.conf ]]; then
        domain=$(grep -oP '(?<=domain = ).*' /etc/ipa/default.conf)
    fi
    echo "$domain" | sed 's/\./,dc=/g; s/^/dc=/'
}

_export_hook_vars() {
    export IDM_SUFFIX_DN
    IDM_SUFFIX_DN=$(derive_suffix_dn)
    export IDM_REALM
    IDM_REALM=$(hostname -d 2>/dev/null | tr '[:lower:]' '[:upper:]')
    export IDM_IMAGE_VERSION="$CURRENT_VERSION"
}

_run_hooks_matching() {
    local pattern="$1"
    local label="$2"

    if [[ ! -d "$HOOKS_DIR" ]]; then
        log "No hooks directory ($HOOKS_DIR), skipping $label"
        return 0
    fi

    local hooks
    hooks=$(find "$HOOKS_DIR" -maxdepth 1 -name "$pattern" -executable | sort)
    if [[ -z "$hooks" ]]; then
        log "No $label hooks in $HOOKS_DIR"
        return 0
    fi

    _export_hook_vars

    local hook rc
    for hook in $hooks; do
        log "Running $label hook: $(basename "$hook")"
        rc=0
        "$hook" 2>&1 | while IFS= read -r line; do log "  $line"; done || rc=$?
        if [[ $rc -ne 0 ]]; then
            log "WARNING: hook $(basename "$hook") exited $rc (continuing)"
        fi
    done
    log "All $label hooks complete"
}

run_pre_upgrade_hooks() {
    _run_hooks_matching '0[0-9]-*.sh' "pre-upgrade"
}

run_post_upgrade_hooks() {
    _run_hooks_matching '[1-9][0-9]-*.sh' "post-upgrade"
}

run_hooks() {
    run_pre_upgrade_hooks
    run_post_upgrade_hooks
}

detect_ldapi_uri() {
    local sock
    sock=$(find /run -maxdepth 1 -name 'slapd-*.socket' -print -quit 2>/dev/null)
    if [[ -S "${sock:-}" ]]; then
        echo "ldapi://$(echo "$sock" | sed 's|/|%2F|g')"
    else
        echo "ldapi:///"
    fi
}

LDAPI_URI=$(detect_ldapi_uri)

wait_for_ds() {
    local retries=12
    local delay=5
    local i
    for i in $(seq 1 "$retries"); do
        if ldapwhoami -Y EXTERNAL -H "$LDAPI_URI" 2>/dev/null; then
            return 0
        fi
        log "Waiting for 389-DS... ($i/$retries)"
        sleep "$delay"
    done
    log "ERROR: 389-DS not responding after $((retries * delay))s"
    return 1
}

if [[ -f "$STAMP_FILE" ]]; then
    PREV_VERSION=$(cat "$STAMP_FILE")
    if [[ "$CURRENT_VERSION" != "$PREV_VERSION" ]]; then
        log "Image version changed: $PREV_VERSION -> $CURRENT_VERSION"

        BACKUP_DIR="$BACKUP_BASE/$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$BACKUP_DIR"
        cp /var/lib/ipa/sysupgrade/sysupgrade.state "$BACKUP_DIR/" 2>/dev/null || true
        ldapsearch -Y EXTERNAL -H "$LDAPI_URI" \
            -b "cn=schema" -s base objectClasses attributeTypes \
            > "$BACKUP_DIR/schema-before.ldif" 2>/dev/null || true

        # SELinux reconciliation BEFORE upgrade — dirsrv won't start
        # with wrong labels, which would cause ipa-server-upgrade to fail.
        # See build #16766 for the original failure.
        run_pre_upgrade_hooks

        wait_for_ds || exit 1

        log "Running ipa-server-upgrade"
        if ipa-server-upgrade; then
            echo "$CURRENT_VERSION" > "$STAMP_FILE"
            rm -f "$BREAKER_FILE"
            log "Upgrade successful"

            # Rotate backups — keep last MAX_BACKUPS
            BACKUP_COUNT=$(find "$BACKUP_BASE" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
            if [[ "$BACKUP_COUNT" -gt "$MAX_BACKUPS" ]]; then
                find "$BACKUP_BASE" -mindepth 1 -maxdepth 1 -type d | sort | head -n "$((BACKUP_COUNT - MAX_BACKUPS))" \
                    | while IFS= read -r old; do
                        log "Rotating old backup: $(basename "$old")"
                        rm -rf "$old"
                    done
            fi

            run_post_upgrade_hooks
        else
            UPGRADE_RC=$?
            log "Upgrade FAILED (rc=$UPGRADE_RC)"

            # Increment circuit breaker
            FAIL_COUNT=0
            [[ -f "$BREAKER_FILE" ]] && FAIL_COUNT=$(cat "$BREAKER_FILE" 2>/dev/null || echo "0")
            FAIL_COUNT=$((FAIL_COUNT + 1))
            echo "$FAIL_COUNT" > "$BREAKER_FILE"
            log "Consecutive upgrade failures: $FAIL_COUNT"

            if command -v bootc &>/dev/null; then
                log "Auto-rollback: reverting to previous image"
                if bootc rollback 2>&1 | while IFS= read -r line; do log "  $line"; done; then
                    log "Rollback staged. Rebooting in 30s..."

                    # Notify admin of rollback
                    if [[ -n "$POST_ROLLBACK_HOOK" && -x "$POST_ROLLBACK_HOOK" ]]; then
                        log "Running post-rollback hook: $POST_ROLLBACK_HOOK"
                        "$POST_ROLLBACK_HOOK" "$PREV_VERSION" "$CURRENT_VERSION" "$UPGRADE_RC" 2>&1 \
                            | while IFS= read -r line; do log "  $line"; done || true
                    fi

                    sleep 30
                    systemctl reboot
                else
                    log "CRITICAL: bootc rollback also failed — manual intervention required"
                fi
            fi
            exit 1
        fi
    else
        log "Version unchanged ($CURRENT_VERSION), nothing to do"
    fi
else
    log "First boot stamp: $CURRENT_VERSION"
    echo "$CURRENT_VERSION" > "$STAMP_FILE"
    run_hooks
fi
