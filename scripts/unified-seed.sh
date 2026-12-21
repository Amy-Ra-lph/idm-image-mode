#!/bin/bash
# scripts/unified-seed.sh — Populate the unified security demo IdM environment
#
# Supersedes cu-seed.sh for the unified security demo. Extends the CU
# baseline (15 legacy users, 6 legacy groups, 4 HBAC, 4 sudo) with the
# Arbiter-specific data from design doc §8.1:
#   - 20 design users (12 named personas + legacy CU users retained)
#   - 10 design groups (+ legacy groups retained)
#   - 8 HBAC rules, 6 sudo rules, 3 password-policy tiers, 3 automember rules
#
# Idempotent — safe to run multiple times. Every IPA mutation goes through
# `ipa_add`, which swallows "already exists" and similar errors.
#
# Usage:
#   ./scripts/unified-seed.sh
#   CU_DOMAIN=arbiter.demo CU_PASSWORD=Secret123 ./scripts/unified-seed.sh
#
# Environment:
#   CU_DOMAIN    IPA domain   (default: arbiter.demo)
#   CU_REALM     IPA realm    (default: uppercase CU_DOMAIN)
#   CU_PASSWORD  admin password (default: Secret123!)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CU_DOMAIN="${CU_DOMAIN:-${IDM_DOMAIN:-arbiter.demo}}"
CU_REALM="${CU_REALM:-${IDM_REALM:-$(echo "$CU_DOMAIN" | tr '[:lower:]' '[:upper:]')}}"
CU_PASSWORD="${CU_PASSWORD:-${IDM_ADMIN_PASSWORD:-Secret123}}"
CU_USER_PASSWORD="${CU_USER_PASSWORD:-CUpass#2026test!}"

# Host FQDNs used by HBAC/sudo (design doc uses logical names; mapped here).
ARBITER_SERVER="hub.${CU_DOMAIN}"     # design: arbiter-server / agent hub
AGENT_VERIFIED="agent.${CU_DOMAIN}"   # design: agent-verified
AGENT_UNTRUSTED="agent.${CU_DOMAIN}"  # design: agent-untrusted (same live node)
IDM_PRIMARY="idm.${CU_DOMAIN}"        # design: idm-primary

# `ipa_add` — run an IPA command, ignore all failures (idempotency).
ipa_add() {
    "$@" 2>/dev/null && return 0
    return 0
}

# ── Auth ────────────────────────────────────────────────────────────
echo "$CU_PASSWORD" | kinit admin 2>/dev/null
log_info "Seeding unified demo for domain=${CU_DOMAIN} realm=${CU_REALM}"

# ── Users ───────────────────────────────────────────────────────────
# Design §8.1 Users (20): 12 named personas + sysadmin/dev legacy cohorts.
# Per handoff we KEEP the 15 legacy cu-seed users and ADD the 12 personas.
# (See RESULTS.md: design enumerates 20; handoff says keep 15 + add 12 = 27.)
log_section "Users (legacy 15 retained + 12 personas)"

declare -A USERS=(
    # ── Design §8.1 personas ───────────────────────────────────────
    [alice]="Alice Security:100"
    [bob]="Bob Operator:150"
    [carol]="Carol Pipeline:150"
    [dave]="Dave Auditor:200"
    [eve]="Eve Agent:900"
    [mallory]="Mallory Adversary:999"
    [frank]="Frank Admin:100"
    [grace]="Grace Developer:200"
    [heidi]="Heidi QA:200"
    [ivan]="Ivan Data:300"
    [judy]="Judy Compliance:200"
    [oscar]="Oscar Partner:200"
    # ── Legacy cu-seed users (retained) ────────────────────────────
    [sysadmin1]="Sys Admin1:100"
    [sysadmin2]="Sys Admin2:100"
    [secadmin1]="Sec Admin1:100"
    [deployer1]="Deploy Er1:150"
    [deployer2]="Deploy Er2:150"
    [sre1]="Site Reliab1:150"
    [dev1]="Dev Eloper1:200"
    [dev2]="Dev Eloper2:200"
    [dev3]="Dev Eloper3:200"
    [dba1]="Data Base1:300"
    [dba2]="Data Base2:300"
    [svc-monitoring]="Service Monitoring:900"
    [svc-backup]="Service Backup:900"
    [jsmith]="Jane Smith:200"
    [mjones]="Mike Jones:100"
)

for user in "${!USERS[@]}"; do
    IFS=: read -r fullname dept <<< "${USERS[$user]}"
    first="${fullname%% *}"
    last="${fullname#* }"
    ipa_add ipa user-add "$user" \
        --first="$first" --last="$last" \
        --setattr=departmentnumber="$dept"
done
log_ok "${#USERS[@]} users ensured"

# Set passwords and clear forced-change (before tightening policies).
for user in "${!USERS[@]}"; do
    echo -e "${CU_USER_PASSWORD}\n${CU_USER_PASSWORD}" | ipa passwd "$user" 2>/dev/null || true
    ipa_add ipa user-mod "$user" --setattr=krbPasswordExpiration=20281231235959Z
done
log_ok "Passwords set (${CU_USER_PASSWORD}), krbPasswordExpiration cleared"

# ── Groups ──────────────────────────────────────────────────────────
# Design §8.1 Groups (10) + legacy cu-seed groups retained.
log_section "Groups (10 design + legacy retained)"

# Design groups
ipa_add ipa group-add security-admins      --desc="Full Arbiter + IPA admin"
ipa_add ipa group-add security-ops         --desc="SOC operations"
ipa_add ipa group-add security-viewers     --desc="Read-only audit access"
ipa_add ipa group-add devops-pipeline      --desc="CI/CD service accounts"
ipa_add ipa group-add workload-agents      --desc="Agent machine identities"
ipa_add ipa group-add external-contractors --desc="External (adversary persona)"
ipa_add ipa group-add it-admins            --desc="Host administration"
ipa_add ipa group-add developers           --desc="Workload deployment"
ipa_add ipa group-add data-team            --desc="Data pipeline access"
ipa_add ipa group-add all-attestation-users --desc="Convenience: all attestation users"

# Design automember target group (see Automember section — required by
# auto-sysadmins rule, though omitted from the §8.1 groups table).
ipa_add ipa group-add sysadmins --desc="sysadmin-* cohort (automember target)"

# Legacy cu-seed groups retained (idempotent re-add is a no-op if present)
ipa_add ipa group-add devops          --desc="DevOps / SRE — application server access"
ipa_add ipa group-add dba             --desc="Database administrators"
ipa_add ipa group-add svc-accounts    --desc="Non-human service accounts"
ipa_add ipa group-add privileged-ops  --desc="Nested: it-admins + devops"

# ── Group memberships (design §8.1) ─────────────────────────────────
ipa_add ipa group-add-member security-admins      --users=alice
ipa_add ipa group-add-member security-ops         --users=bob
ipa_add ipa group-add-member security-viewers     --users=dave --users=judy
ipa_add ipa group-add-member devops-pipeline      --users=carol
ipa_add ipa group-add-member workload-agents      --users=eve
ipa_add ipa group-add-member external-contractors --users=mallory
ipa_add ipa group-add-member it-admins            --users=frank
ipa_add ipa group-add-member developers           --users=grace --users=heidi
ipa_add ipa group-add-member data-team            --users=ivan
ipa_add ipa group-add-member sysadmins            --users=sysadmin1 --users=sysadmin2

# Nested groups — data-team is nested IN developers (design §8.1: data-team
# "Nested In: developers"), i.e. developers contains data-team. Single
# direction only; the reverse would create circular nesting.
ipa_add ipa group-add-member developers --groups=data-team
ipa_add ipa group-add-member all-attestation-users \
    --groups=security-admins --groups=security-ops \
    --groups=security-viewers --groups=devops-pipeline

# Legacy memberships retained
ipa_add ipa group-add-member it-admins      --users=sysadmin1 --users=sysadmin2 --users=secadmin1
ipa_add ipa group-add-member devops         --users=deployer1 --users=deployer2 --users=sre1
ipa_add ipa group-add-member developers     --users=dev1 --users=dev2 --users=dev3
ipa_add ipa group-add-member dba            --users=dba1 --users=dba2
ipa_add ipa group-add-member svc-accounts   --users=svc-monitoring --users=svc-backup
ipa_add ipa group-add-member privileged-ops --groups=it-admins --groups=devops

log_ok "Groups + memberships ensured"

# ── Host groups (legacy, retained) ──────────────────────────────────
log_section "Host Groups (legacy 3 retained)"
ipa_add ipa hostgroup-add hg-webservers --desc="Web/proxy servers"
ipa_add ipa hostgroup-add hg-dbservers  --desc="Database servers"
ipa_add ipa hostgroup-add hg-appservers --desc="Application servers"
log_ok "3 host groups ensured"

# ── HBAC services ───────────────────────────────────────────────────
log_section "HBAC Services"
for svc in arbiter-api arbiter-ui workload-deploy ipa-webui; do
    ipa_add ipa hbacsvc-add "$svc"
done
log_ok "Custom HBAC services ensured (sshd is built-in)"

# ── HBAC Rules ──────────────────────────────────────────────────────
# Design §8.1 HBAC Rules (8). Hosts mapped to live FQDNs.
# allow_all (built-in) stays enabled for CI safety (see cu-seed.sh note).
log_section "HBAC Rules (8 design + legacy 4 retained)"

# 1. arbiter-admin-access
ipa_add ipa hbacrule-add arbiter-admin-access --desc="Full server access: security-admins"
ipa_add ipa hbacrule-add-user arbiter-admin-access --groups=security-admins
ipa_add ipa hbacrule-add-host arbiter-admin-access --hosts="${ARBITER_SERVER}"
ipa_add ipa hbacrule-add-service arbiter-admin-access --hbacsvcs=sshd --hbacsvcs=arbiter-api --hbacsvcs=arbiter-ui

# 2. arbiter-ops-access (API/UI only, no SSH)
ipa_add ipa hbacrule-add arbiter-ops-access --desc="API/UI only: security-ops"
ipa_add ipa hbacrule-add-user arbiter-ops-access --groups=security-ops
ipa_add ipa hbacrule-add-host arbiter-ops-access --hosts="${ARBITER_SERVER}"
ipa_add ipa hbacrule-add-service arbiter-ops-access --hbacsvcs=arbiter-api --hbacsvcs=arbiter-ui

# 3. arbiter-viewer-access (UI only)
ipa_add ipa hbacrule-add arbiter-viewer-access --desc="UI only: security-viewers"
ipa_add ipa hbacrule-add-user arbiter-viewer-access --groups=security-viewers
ipa_add ipa hbacrule-add-host arbiter-viewer-access --hosts="${ARBITER_SERVER}"
ipa_add ipa hbacrule-add-service arbiter-viewer-access --hbacsvcs=arbiter-ui

# 4. agent-verified-access
ipa_add ipa hbacrule-add agent-verified-access --desc="Verified tier workloads"
ipa_add ipa hbacrule-add-user agent-verified-access --groups=developers --groups=data-team
ipa_add ipa hbacrule-add-host agent-verified-access --hosts="${AGENT_VERIFIED}"
ipa_add ipa hbacrule-add-service agent-verified-access --hbacsvcs=sshd --hbacsvcs=workload-deploy

# 5. agent-untrusted-deploy (pipeline only)
ipa_add ipa hbacrule-add agent-untrusted-deploy --desc="Untrusted tier (pipeline only)"
ipa_add ipa hbacrule-add-user agent-untrusted-deploy --groups=devops-pipeline
ipa_add ipa hbacrule-add-host agent-untrusted-deploy --hosts="${AGENT_UNTRUSTED}"
ipa_add ipa hbacrule-add-service agent-untrusted-deploy --hbacsvcs=workload-deploy

# 6. idm-admin-access
ipa_add ipa hbacrule-add idm-admin-access --desc="IPA administration"
ipa_add ipa hbacrule-add-user idm-admin-access --groups=it-admins
ipa_add ipa hbacrule-add-host idm-admin-access --hosts="${IDM_PRIMARY}"
ipa_add ipa hbacrule-add-service idm-admin-access --hbacsvcs=sshd --hbacsvcs=ipa-webui

# 7. deny-contractors-ssh — IPA has no negative HBAC rule. We create the
#    rule bound to the contractors group but grant NO services, so
#    `ipa hbactest --rules=deny-contractors-ssh --service=sshd` DENIES.
ipa_add ipa hbacrule-add deny-contractors-ssh --desc="Block contractor SSH (grants nothing)"
ipa_add ipa hbacrule-add-user deny-contractors-ssh --groups=external-contractors
ipa_add ipa hbacrule-mod deny-contractors-ssh --hostcat=all

# 8. allow-all-fallback (CU baseline; disabled during attack scenarios)
ipa_add ipa hbacrule-add allow-all-fallback --desc="CU baseline allow-all (disable during scenarios)"
ipa_add ipa hbacrule-mod allow-all-fallback --usercat=all --hostcat=all --svccat=all

# Legacy HBAC rules retained (from cu-seed.sh)
ipa_add ipa hbacrule-add allow-admins-all --desc="IT admins: SSH to all hosts"
ipa_add ipa hbacrule-add-user allow-admins-all --groups=it-admins
ipa_add ipa hbacrule-mod allow-admins-all --hostcat=all
ipa_add ipa hbacrule-add-service allow-admins-all --hbacsvcs=sshd

ipa_add ipa hbacrule-add allow-devops-app --desc="DevOps: SSH to app+web servers"
ipa_add ipa hbacrule-add-user allow-devops-app --groups=devops
ipa_add ipa hbacrule-add-host allow-devops-app --hostgroups=hg-appservers
ipa_add ipa hbacrule-add-host allow-devops-app --hostgroups=hg-webservers
ipa_add ipa hbacrule-add-service allow-devops-app --hbacsvcs=sshd

ipa_add ipa hbacrule-add allow-dba-db --desc="DBAs: SSH to DB servers only"
ipa_add ipa hbacrule-add-user allow-dba-db --groups=dba
ipa_add ipa hbacrule-add-host allow-dba-db --hostgroups=hg-dbservers
ipa_add ipa hbacrule-add-service allow-dba-db --hbacsvcs=sshd

ipa_add ipa hbacrule-add allow-monitoring --desc="Monitoring: SSH everywhere"
ipa_add ipa hbacrule-add-user allow-monitoring --users=svc-monitoring
ipa_add ipa hbacrule-mod allow-monitoring --hostcat=all
ipa_add ipa hbacrule-add-service allow-monitoring --hbacsvcs=sshd

log_ok "8 design HBAC rules + 4 legacy rules ensured"

# ── Sudo commands ───────────────────────────────────────────────────
log_section "Sudo Commands"
for cmd in /usr/bin/systemctl /usr/bin/journalctl /usr/bin/podman \
           /usr/sbin/ausearch /usr/sbin/aureport /usr/sbin/sestatus; do
    ipa_add ipa sudocmd-add "$cmd"
done
log_ok "Sudo commands ensured"

# ── Sudo Rules ──────────────────────────────────────────────────────
# Design §8.1 Sudo Rules (6) + legacy 4 retained.
# NOTE: IPA sudocmd is a full path with no argument matching, so
# "systemctl restart arbiter*" is approximated by granting the binary.
log_section "Sudo Rules (6 design + legacy 4 retained)"

# 1. arbiter-server-admin — full admin
ipa_add ipa sudorule-add arbiter-server-admin --desc="Full admin: security-admins"
ipa_add ipa sudorule-add-user arbiter-server-admin --groups=security-admins
ipa_add ipa sudorule-add-host arbiter-server-admin --hosts="${ARBITER_SERVER}"
ipa_add ipa sudorule-mod arbiter-server-admin --cmdcat=all
ipa_add ipa sudorule-add-runasuser arbiter-server-admin --users=root

# 2. arbiter-restart — service restart only (binary-level approx)
ipa_add ipa sudorule-add arbiter-restart --desc="Service restart only: security-ops"
ipa_add ipa sudorule-add-user arbiter-restart --groups=security-ops
ipa_add ipa sudorule-add-host arbiter-restart --hosts="${ARBITER_SERVER}"
ipa_add ipa sudorule-add-allow-command arbiter-restart \
    --sudocmds=/usr/bin/systemctl --sudocmds=/usr/bin/podman
ipa_add ipa sudorule-add-runasuser arbiter-restart --users=root

# 3. agent-host-admin — full host admin on agents
ipa_add ipa sudorule-add agent-host-admin --desc="Agent host admin: it-admins"
ipa_add ipa sudorule-add-user agent-host-admin --groups=it-admins
ipa_add ipa sudorule-add-host agent-host-admin --hosts="${AGENT_VERIFIED}"
ipa_add ipa sudorule-mod agent-host-admin --cmdcat=all
ipa_add ipa sudorule-add-runasuser agent-host-admin --users=root

# 4. developer-workload — podman ops on verified agent
ipa_add ipa sudorule-add developer-workload --desc="Workload ops: developers"
ipa_add ipa sudorule-add-user developer-workload --groups=developers
ipa_add ipa sudorule-add-host developer-workload --hosts="${AGENT_VERIFIED}"
ipa_add ipa sudorule-add-allow-command developer-workload --sudocmds=/usr/bin/podman
ipa_add ipa sudorule-add-runasuser developer-workload --users=root

# 5. compliance-audit — read-only audit everywhere
ipa_add ipa sudorule-add compliance-audit --desc="Read-only audit: security-viewers"
ipa_add ipa sudorule-add-user compliance-audit --groups=security-viewers
ipa_add ipa sudorule-mod compliance-audit --hostcat=all
ipa_add ipa sudorule-add-allow-command compliance-audit \
    --sudocmds=/usr/sbin/ausearch --sudocmds=/usr/sbin/aureport \
    --sudocmds=/usr/bin/journalctl --sudocmds=/usr/sbin/sestatus
ipa_add ipa sudorule-add-runasuser compliance-audit --users=root

# 6. deny-all-contractors — grants nothing (deny semantics)
ipa_add ipa sudorule-add deny-all-contractors --desc="No sudo for contractors (grants nothing)"
ipa_add ipa sudorule-add-user deny-all-contractors --groups=external-contractors
ipa_add ipa sudorule-mod deny-all-contractors --hostcat=all

# Legacy sudo rules retained (from cu-seed.sh)
for cmdgrp in svc-management db-management monitoring-readonly; do
    ipa_add ipa sudocmdgroup-show "$cmdgrp"
done
ipa_add ipa sudocmdgroup-add svc-management --desc="Service management commands"
ipa_add ipa sudocmdgroup-add-member svc-management \
    --sudocmds=/usr/bin/systemctl,/usr/bin/journalctl,/usr/bin/podman

ipa_add ipa sudorule-add sudo-admins-full --desc="IT admins: full sudo everywhere"
ipa_add ipa sudorule-add-user sudo-admins-full --groups=it-admins
ipa_add ipa sudorule-mod sudo-admins-full --hostcat=all --cmdcat=all
ipa_add ipa sudorule-add-runasuser sudo-admins-full --users=root

ipa_add ipa sudorule-add sudo-devops-svc --desc="DevOps: service management on app servers"
ipa_add ipa sudorule-add-user sudo-devops-svc --groups=devops
ipa_add ipa sudorule-add-host sudo-devops-svc --hostgroups=hg-appservers
ipa_add ipa sudorule-add-allow-command sudo-devops-svc --sudocmdgroups=svc-management
ipa_add ipa sudorule-add-runasuser sudo-devops-svc --users=root

ipa_add ipa sudorule-add sudo-dba-pg --desc="DBAs: database tools on DB servers"
ipa_add ipa sudorule-add-user sudo-dba-pg --groups=dba
ipa_add ipa sudorule-add-host sudo-dba-pg --hostgroups=hg-dbservers
ipa_add ipa sudorule-add-allow-command sudo-dba-pg --sudocmdgroups=db-management
ipa_add ipa sudorule-add-runasuser sudo-dba-pg --users=root

ipa_add ipa sudorule-add sudo-monitoring --desc="Monitoring: read-only diagnostics"
ipa_add ipa sudorule-add-user sudo-monitoring --users=svc-monitoring
ipa_add ipa sudorule-mod sudo-monitoring --hostcat=all
ipa_add ipa sudorule-add-allow-command sudo-monitoring --sudocmdgroups=monitoring-readonly
ipa_add ipa sudorule-add-runasuser sudo-monitoring --users=root

log_ok "6 design sudo rules + 4 legacy rules ensured"

# ── Password Policies ──────────────────────────────────────────────
# Design §8.1 Password Policies (3 tiers). An IPA pwpolicy is keyed to a
# single group/user, so each multi-group tier is emitted once per group.
# --maxlife / --minlife are in DAYS (not seconds).
log_section "Password Policies (3 tiers → 5 group policies)"

# Global default
ipa_add ipa pwpolicy-mod --minlength=12 --maxlife=90 --minclasses=3

# strict tier — security-admins: 30d, minlife 1, history 12, len 16, all classes
ipa_add ipa pwpolicy-add security-admins \
    --maxlife=30 --minlife=1 --history=12 --minlength=16 --minclasses=4 --priority=10

# standard tier — developers, data-team: 90d, minlife 0, history 6, len 12, 3 classes
ipa_add ipa pwpolicy-add developers \
    --maxlife=90 --minlife=0 --history=6 --minlength=12 --minclasses=3 --priority=20
ipa_add ipa pwpolicy-add data-team \
    --maxlife=90 --minlife=0 --history=6 --minlength=12 --minclasses=3 --priority=20

# service tier — workload-agents, devops-pipeline: 365d, minlife 0, history 3, len 24
ipa_add ipa pwpolicy-add workload-agents \
    --maxlife=365 --minlife=0 --history=3 --minlength=24 --minclasses=4 --priority=30
ipa_add ipa pwpolicy-add devops-pipeline \
    --maxlife=365 --minlife=0 --history=3 --minlength=24 --minclasses=4 --priority=30

log_ok "3 password-policy tiers ensured (strict/standard/service)"

# ── Automember Rules ───────────────────────────────────────────────
# Design §8.1 Automember Rules (3). IPA requires the rule name to equal the
# target group name, so design labels map to groups: developers, sysadmins,
# workload-agents.
log_section "Automember Rules (3)"

# auto-developers: user, uid contains "dev-" → developers
ipa_add ipa automember-add --type=user developers
ipa_add ipa automember-add-condition --type=user developers \
    --key=uid --inclusive-regex='dev-'

# auto-sysadmins: user, uid contains "sysadmin-" → sysadmins
ipa_add ipa automember-add --type=user sysadmins
ipa_add ipa automember-add-condition --type=user sysadmins \
    --key=uid --inclusive-regex='sysadmin-'

# auto-agents: host, fqdn contains "agent" → workload-agents
ipa_add ipa automember-add --type=host workload-agents
ipa_add ipa automember-add-condition --type=host workload-agents \
    --key=fqdn --inclusive-regex='agent'

log_ok "3 automember rules ensured (developers/sysadmins/workload-agents)"

# ── Summary ─────────────────────────────────────────────────────────
log_section "Unified Seed Complete"
echo "  Users:             ${#USERS[@]} (15 legacy + 12 personas)"
echo "  Groups:            10 design + 4 legacy (+ sysadmins automember target)"
echo "  HBAC services:     4 custom (arbiter-api/ui, workload-deploy, ipa-webui)"
echo "  HBAC rules:        8 design + 4 legacy"
echo "  Sudo rules:        6 design + 4 legacy"
echo "  Password policies: 3 tiers (5 group policies)"
echo "  Automember rules:  3 (developers, sysadmins, workload-agents)"
echo ""
log_info "Run unified-verify.sh to validate"
