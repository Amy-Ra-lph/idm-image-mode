#!/bin/bash
# 05-selinux-relabel.sh — Pre-upgrade SELinux reconciliation (wrapper)
#
# Calls idm-upgrade-audit repair in hook mode. Falls back to sourcing
# the shared library directly, or inline relabel if neither is installed.

set -euo pipefail

AUDIT_SCRIPT="/usr/local/lib/idm-image-mode/idm-upgrade-audit"
AUDIT_LIB="/usr/local/lib/idm-image-mode/selinux-audit.sh"

if [[ -x "$AUDIT_SCRIPT" ]]; then
    exec "$AUDIT_SCRIPT" repair --from-hook
elif [[ -f "$AUDIT_LIB" ]]; then
    export SEAUDIT_FROM_HOOK=1
    source "$AUDIT_LIB"
    seaudit_load_policy_modules 0
    seaudit_relabel_contexts 0
    seaudit_reconcile_booleans 0
else
    # Inline fallback — minimal fix for images without the audit tool
    echo "selinux-relabel: audit tool not found, running inline relabel"
    for dir in /var/lib/dirsrv /var/lib/ipa /var/lib/certmonger /var/lib/pki; do
        [[ -d "$dir" ]] && restorecon -Rv "$dir" 2>/dev/null || true
    done
fi
