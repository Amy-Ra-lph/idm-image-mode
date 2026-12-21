#!/bin/bash
# scripts/unified-verify.sh — Verify the unified security demo IdM data
#
# Companion to unified-seed.sh. Runs a verification sweep against the seed
# data from design doc §8.1. Designed to run at every lifecycle stage.
#
# Usage:
#   ./scripts/unified-verify.sh
#   ./scripts/unified-verify.sh --stage=post-upgrade
#   CU_DOMAIN=arbiter.demo ./scripts/unified-verify.sh --stage=post-rollback
#
# Environment:
#   CU_DOMAIN    IPA domain (default: arbiter.demo)
#   CU_REALM     IPA realm  (default: uppercase CU_DOMAIN)
#   CU_PASSWORD  admin password (default: Secret123)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CU_DOMAIN="${CU_DOMAIN:-${IDM_DOMAIN:-arbiter.demo}}"
CU_REALM="${CU_REALM:-${IDM_REALM:-$(echo "$CU_DOMAIN" | tr '[:lower:]' '[:upper:]')}}"
CU_PASSWORD="${CU_PASSWORD:-${IDM_ADMIN_PASSWORD:-Secret123}}"
STAGE="baseline"
HUB_FQDN="hub.${CU_DOMAIN}"

for arg in "$@"; do
    case "$arg" in
        --stage=*) STAGE="${arg#*=}" ;;
        --hub=*)   HUB_FQDN="${arg#*=}" ;;
    esac
done

PASS=0
FAIL=0
TOTAL=0

assert() {
    local desc=$1
    shift
    TOTAL=$((TOTAL + 1))
    if "$@" >/dev/null 2>&1; then
        log_ok "[PASS] $desc"
        PASS=$((PASS + 1))
    else
        echo -e "${_RED}[FAIL]${_NC} $desc" >&2
        FAIL=$((FAIL + 1))
    fi
}

# assert_output <desc> <expected-substring> <cmd...>
assert_output() {
    local desc=$1 expected=$2
    shift 2
    TOTAL=$((TOTAL + 1))
    local output
    if output=$("$@" 2>/dev/null) && echo "$output" | grep -q "$expected"; then
        log_ok "[PASS] $desc"
        PASS=$((PASS + 1))
    else
        echo -e "${_RED}[FAIL]${_NC} $desc (expected: $expected)" >&2
        FAIL=$((FAIL + 1))
    fi
}

# assert_ge <desc> <minimum> <cmd-that-prints-a-number...>
assert_ge() {
    local desc=$1 min=$2
    shift 2
    TOTAL=$((TOTAL + 1))
    local n
    n=$("$@" 2>/dev/null | tr -dc '0-9')
    n=${n:-0}
    if [[ "$n" -ge "$min" ]]; then
        log_ok "[PASS] $desc (got ${n} >= ${min})"
        PASS=$((PASS + 1))
    else
        echo -e "${_RED}[FAIL]${_NC} $desc (got ${n}, need >= ${min})" >&2
        FAIL=$((FAIL + 1))
    fi
}

count_users()    { ipa user-find --sizelimit=0 2>/dev/null | grep -c 'User login:'; }
count_groups()   { ipa group-find --sizelimit=0 2>/dev/null | grep -c 'Group name:'; }
count_hbac()     { ipa hbacrule-find --sizelimit=0 2>/dev/null | grep -c 'Rule name:'; }
count_sudo()     { ipa sudorule-find --sizelimit=0 2>/dev/null | grep -c 'Rule name:'; }

echo "$CU_PASSWORD" | kinit admin 2>/dev/null

log_section "Unified Verify — stage: ${STAGE} (domain=${CU_DOMAIN} realm=${CU_REALM})"

# ── Object counts ───────────────────────────────────────────────────
log_section "Object Counts"
assert_ge "users >= 20"    20 count_users
assert_ge "groups >= 10"   10 count_groups
assert_ge "HBAC rules >= 8" 8 count_hbac
assert_ge "sudo rules >= 6" 6 count_sudo

# ── Named users (§8.1) ──────────────────────────────────────────────
log_section "Named Users"
for user in alice bob carol dave eve mallory frank grace heidi ivan judy oscar; do
    assert "user $user exists" ipa user-show "$user"
done

# ── Groups + membership ─────────────────────────────────────────────
log_section "Groups + Membership"
assert "group security-admins exists" ipa group-show security-admins
assert "group external-contractors exists" ipa group-show external-contractors
assert "group workload-agents exists" ipa group-show workload-agents
assert "group all-attestation-users exists" ipa group-show all-attestation-users

assert_output "alice in security-admins" "alice" \
    ipa group-show security-admins --all
assert_output "mallory in external-contractors" "mallory" \
    ipa group-show external-contractors --all
assert_output "frank in it-admins" "frank" \
    ipa group-show it-admins --all
assert_output "grace in developers" "grace" \
    ipa group-show developers --all
assert_output "dave in security-viewers" "dave" \
    ipa group-show security-viewers --all
assert_output "eve in workload-agents" "eve" \
    ipa group-show workload-agents --all

# ── HBAC rules ──────────────────────────────────────────────────────
log_section "HBAC Rules"
for rule in arbiter-admin-access arbiter-ops-access arbiter-viewer-access \
            agent-verified-access agent-untrusted-deploy idm-admin-access \
            deny-contractors-ssh allow-all-fallback; do
    assert "hbacrule $rule exists" ipa hbacrule-show "$rule"
done
assert_output "deny-contractors-ssh bound to external-contractors" "external-contractors" \
    ipa hbacrule-show deny-contractors-ssh --all

# ── HBAC evaluation (rule-specific; allow_all stays enabled) ─────────
log_section "HBAC Evaluation"
assert_output "HBAC: alice → ${HUB_FQDN} sshd via arbiter-admin-access = GRANTED" \
    "Access granted: True" \
    ipa hbactest --user=alice --host="$HUB_FQDN" --service=sshd \
        --rules=arbiter-admin-access
assert_output "HBAC: mallory → ${HUB_FQDN} sshd via deny-contractors-ssh = DENIED" \
    "Access granted: False" \
    ipa hbactest --user=mallory --host="$HUB_FQDN" --service=sshd \
        --rules=deny-contractors-ssh

# ── Sudo rules ──────────────────────────────────────────────────────
log_section "Sudo Rules"
for rule in arbiter-server-admin arbiter-restart agent-host-admin \
            developer-workload compliance-audit deny-all-contractors; do
    assert "sudorule $rule exists" ipa sudorule-show "$rule"
done

# alice: full sudo (security-admins, cmdcat=all)
assert_output "alice has full sudo (arbiter-server-admin → security-admins)" \
    "security-admins" ipa sudorule-show arbiter-server-admin --all
assert_output "arbiter-server-admin grants all commands" \
    "All" ipa sudorule-show arbiter-server-admin --all
# grace: limited to podman (developers → developer-workload)
assert_output "grace's rule has developers group" \
    "developers" ipa sudorule-show developer-workload --all
assert_output "developer-workload limited to podman" \
    "/usr/bin/podman" ipa sudorule-show developer-workload --all

# ── Password policies ───────────────────────────────────────────────
log_section "Password Policies"
assert "strict tier: security-admins pwpolicy exists" \
    ipa pwpolicy-show security-admins
assert_output "security-admins minlength=16" "16" \
    ipa pwpolicy-show security-admins --all
assert "standard tier: developers pwpolicy exists" \
    ipa pwpolicy-show developers
assert_output "developers maxlife=90" "90" \
    ipa pwpolicy-show developers --all
assert "service tier: workload-agents pwpolicy exists" \
    ipa pwpolicy-show workload-agents
assert_output "workload-agents minlength=24" "24" \
    ipa pwpolicy-show workload-agents --all

# ── Automember ──────────────────────────────────────────────────────
log_section "Automember Rules"
assert "automember developers rule exists" \
    ipa automember-show --type=user developers
assert "automember sysadmins rule exists" \
    ipa automember-show --type=user sysadmins
assert "automember workload-agents (host) rule exists" \
    ipa automember-show --type=host workload-agents

# ── automember trigger (post-upgrade / post-rollback only) ──────────
if [[ "$STAGE" == "post-upgrade" || "$STAGE" == "post-rollback" ]]; then
    TS=$(date +%s)
    AUTOTEST_USER="dev-autotest-${TS}"
    ipa user-add "$AUTOTEST_USER" --first=Auto --last=Test 2>/dev/null
    assert_output "automember: '${AUTOTEST_USER}' auto-added to developers" \
        "$AUTOTEST_USER" ipa group-show developers --all
    ipa user-del "$AUTOTEST_USER" 2>/dev/null || true
fi

# ── Summary ─────────────────────────────────────────────────────────
log_section "Unified Verify — ${STAGE}"
echo "  Total: ${TOTAL}"
log_ok "Pass:  ${PASS}"
if [[ $FAIL -gt 0 ]]; then
    echo -e "${_RED}  Fail:  ${FAIL}${_NC}" >&2
else
    echo "  Fail:  0"
fi

if [[ $FAIL -gt 0 ]]; then
    exit 1
fi
