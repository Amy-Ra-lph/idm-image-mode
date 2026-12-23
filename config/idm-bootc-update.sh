#!/bin/bash
# idm-bootc-update — automatic bootc image update for IdM Image Mode
#
# Checks for a newer bootc image, gates on replication health and
# maintenance window, then stages the update and reboots. On next boot
# idm-post-upgrade.service handles ipa-server-upgrade + SELinux repair.
#
# Designed to run from idm-bootc-update.timer (weekly by default).
# Can also be invoked manually: idm-bootc-update [--check|--force]

set -euo pipefail

CONF="/etc/idm-image-mode/update-policy.conf"
STAMP_DIR="/var/lib/idm-image-mode"
LOCK_FILE="/run/idm-bootc-update.lock"
BREAKER_FILE="$STAMP_DIR/.upgrade-failures"
MAX_CONSECUTIVE_FAILURES=2

log() { logger -t idm-bootc-update "$*"; echo "idm-bootc-update: $*"; }

# ── Load policy ────────────────────────────────────────────────────
UPDATE_ENABLED=true
UPDATE_DAYS=""
UPDATE_WINDOW=""
REPLICATION_GATE=true
MIN_HEALTHY_REPLICAS=1
AUTO_REBOOT=true
REBOOT_DELAY=60
PRE_UPDATE_HOOK=""
VERIFY_SIGNATURES=true

if [[ -f "$CONF" ]]; then
    # shellcheck disable=SC1090
    source "$CONF"
fi

if [[ "$UPDATE_ENABLED" != "true" ]]; then
    log "Updates disabled in $CONF"
    exit 0
fi

# ── Parse arguments ────────────────────────────────────────────────
MODE="auto"
for arg in "$@"; do
    case "$arg" in
        --check) MODE="check" ;;
        --force) MODE="force" ;;
        --reset-breaker)
            rm -f "$BREAKER_FILE"
            log "Circuit breaker reset"
            exit 0
            ;;
    esac
done

# ── Circuit breaker ───────────────────────────────────────────────
if [[ "$MODE" != "force" && -f "$BREAKER_FILE" ]]; then
    FAIL_COUNT=$(cat "$BREAKER_FILE" 2>/dev/null || echo "0")
    if [[ "$FAIL_COUNT" -ge "$MAX_CONSECUTIVE_FAILURES" ]]; then
        log "CRITICAL: circuit breaker tripped ($FAIL_COUNT consecutive upgrade failures). Run: idm-bootc-update --reset-breaker"
        exit 1
    fi
fi

# ── Day-of-week check ──────────────────────────────────────────────
if [[ "$MODE" == "auto" && -n "$UPDATE_DAYS" ]]; then
    TODAY=$(date +%A)
    if ! echo "$UPDATE_DAYS" | grep -qi "$TODAY"; then
        log "Not an update day ($TODAY not in $UPDATE_DAYS), skipping"
        exit 0
    fi
fi

# ── Maintenance window check ───────────────────────────────────────
in_maintenance_window() {
    [[ -z "$UPDATE_WINDOW" ]] && return 0

    local start end now
    start="${UPDATE_WINDOW%%-*}"
    end="${UPDATE_WINDOW##*-}"
    now=$(date +%H:%M)

    if [[ "$start" < "$end" ]]; then
        [[ "$now" > "$start" && "$now" < "$end" ]]
    else
        [[ "$now" > "$start" || "$now" < "$end" ]]
    fi
}

if [[ "$MODE" == "auto" ]] && ! in_maintenance_window; then
    log "Outside maintenance window ($UPDATE_WINDOW), skipping"
    exit 0
fi

# ── Lock ───────────────────────────────────────────────────────────
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log "Another update is already running"
    exit 0
fi

# ── Signature verification policy ─────────────────────────────────
POLICY_FILE="/etc/containers/policy.json"
POLICY_PERMISSIVE='{"default":[{"type":"insecureAcceptAnything"}]}'

if [[ "$VERIFY_SIGNATURES" != "true" ]]; then
    log "WARNING: image signature verification disabled (VERIFY_SIGNATURES=false)"
    echo "$POLICY_PERMISSIVE" > "$POLICY_FILE.tmp"
    RESTORE_POLICY="$POLICY_FILE"
    cp "$POLICY_FILE" "$POLICY_FILE.bak" 2>/dev/null || true
    mv "$POLICY_FILE.tmp" "$POLICY_FILE"
    trap 'mv "$POLICY_FILE.bak" "$POLICY_FILE" 2>/dev/null || true' EXIT
elif [[ ! -f "$POLICY_FILE" ]]; then
    log "WARNING: $POLICY_FILE not found — signature verification not enforced"
elif [[ ! -f /etc/pki/cosign/cosign.pub ]]; then
    log "WARNING: /etc/pki/cosign/cosign.pub not found — signature verification may fail"
fi

# ── Check for updates ─────────────────────────────────────────────
log "Checking for bootc updates..."

UPDATE_OUTPUT=$(bootc upgrade --check 2>&1) || true

if echo "$UPDATE_OUTPUT" | grep -qE "No update available|already present"; then
    log "No update available"
    exit 0
fi

if ! echo "$UPDATE_OUTPUT" | grep -qE "Update available|Staging|queued"; then
    log "Unexpected bootc output: $UPDATE_OUTPUT"
    exit 0
fi

log "Update available"

if [[ "$MODE" == "check" ]]; then
    log "Check-only mode, not applying"
    echo "$UPDATE_OUTPUT"
    exit 0
fi

# ── Replication health gate ────────────────────────────────────────
if [[ "$REPLICATION_GATE" == "true" && "$MODE" != "force" ]]; then
    log "Checking replication health..."

    if ! command -v ipa-replica-manage &>/dev/null; then
        log "ipa-replica-manage not found, skipping replication gate"
    else
        KINIT_OK=false
        if klist -s 2>/dev/null; then
            KINIT_OK=true
        elif [[ -f /etc/krb5.keytab ]]; then
            kinit -k 2>/dev/null && KINIT_OK=true
        fi

        if [[ "$KINIT_OK" == "true" ]]; then
            # Status lines only print when a SPECIFIC peer is queried:
            #   `ipa-replica-manage list`            → "peer.fqdn: master" lines only
            #   `ipa-replica-manage list -v <peer>`  → per-agreement status
            # (FreeIPA install/tools/ipa-replica-manage.in: `if not replica:
            # print hosts; return`). GSSAPI bind when no DM password.
            # 389-ds healthy value is "Error (0) replica-replication:
            # no updates to send" — the "(0)" means success, so match
            # the error code, not a bare "0" suffix.
            MY_FQDN=$(hostname -f)
            HEALTHY=0
            TOTAL_PEERS=0

            while IFS= read -r peer_line; do
                PEER=$(echo "$peer_line" | awk -F': ' '{print $1}')
                [[ -z "$PEER" || "$PEER" == "$MY_FQDN" || "$PEER" == "cn" ]] && continue
                TOTAL_PEERS=$((TOTAL_PEERS + 1))

                STATUS=$(ipa-replica-manage list -v "$PEER" 2>/dev/null || echo "")
                STAT_LINES=$(echo "$STATUS" | grep -ci "last update status" || true)
                HEALTHY_LINES=$(echo "$STATUS" | grep -Eci 'last update status:[[:space:]]*(Error[[:space:]]+\(0\)|0([^0-9]|$))' || true)
                # Strict: peer is healthy only if every agreement reports 0
                if [[ "$STAT_LINES" -gt 0 && "$STAT_LINES" -eq "$HEALTHY_LINES" ]]; then
                    HEALTHY=$((HEALTHY + 1))
                fi
            done < <(ipa-replica-manage list 2>/dev/null | grep -E ': (master|replica)$' || echo "")

            if [[ $TOTAL_PEERS -eq 0 ]]; then
                log "Standalone server (no replicas configured) — replication gate passed"
            elif [[ $HEALTHY -lt $MIN_HEALTHY_REPLICAS ]]; then
                log "Only $HEALTHY of $TOTAL_PEERS healthy replicas (need $MIN_HEALTHY_REPLICAS), deferring update"
                exit 0
            else
                log "Replication gate passed ($HEALTHY of $TOTAL_PEERS healthy replicas)"
            fi
        else
            log "WARNING: cannot obtain Kerberos ticket, skipping replication gate"
        fi
    fi
fi

# ── Pre-update hook ───────────────────────────────────────────────
if [[ -n "$PRE_UPDATE_HOOK" ]]; then
    case "$PRE_UPDATE_HOOK" in
        /usr/*|/etc/idm-image-mode/*)
            if [[ -x "$PRE_UPDATE_HOOK" ]]; then
                log "Running pre-update hook: $PRE_UPDATE_HOOK"
                if ! "$PRE_UPDATE_HOOK"; then
                    log "Pre-update hook failed, deferring update"
                    exit 1
                fi
            else
                log "WARNING: PRE_UPDATE_HOOK not executable: $PRE_UPDATE_HOOK"
            fi
            ;;
        *)
            log "SECURITY: PRE_UPDATE_HOOK rejected — must be under /usr/ or /etc/idm-image-mode/ (got: $PRE_UPDATE_HOOK)"
            exit 1
            ;;
    esac
fi

# ── Stage and reboot ──────────────────────────────────────────────
log "Staging bootc upgrade..."
if ! bootc upgrade 2>&1 | while IFS= read -r line; do log "  $line"; done; then
    log "ERROR: bootc upgrade failed"
    exit 1
fi

# Reset circuit breaker on successful stage
rm -f "$BREAKER_FILE"
date -Iseconds > "$STAMP_DIR/.last-auto-update"

if [[ "$AUTO_REBOOT" != "true" ]]; then
    log "Update staged. AUTO_REBOOT=false — reboot manually when ready."
    log "On next boot, idm-post-upgrade.service will handle ipa-server-upgrade."
    exit 0
fi

log "Update staged. Rebooting in ${REBOOT_DELAY}s..."
sleep "$REBOOT_DELAY"
log "Rebooting now"
systemctl reboot
