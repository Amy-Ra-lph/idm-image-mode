# idm-upgrade-audit Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a tool that captures, validates, and repairs SELinux state across bootc image upgrades for IdM Image Mode hosts.

**Architecture:** Shared function library (`selinux-audit.sh`) used by both the CLI tool (`idm-upgrade-audit.sh`) and the existing post-upgrade hook. The hook runner (`idm-post-upgrade.sh`) is refactored to split pre-upgrade hooks (SELinux) from post-upgrade hooks (schema/ahdapa). The semodule checksum bug is fixed by storing our own SHA256 checksums.

**Tech Stack:** Bash, policycoreutils, setools, coreutils. No external deps.

**Spec:** `docs/superpowers/specs/2026-12-17-idm-upgrade-audit-design.md`

## Global Constraints

- Must work on Fedora 44/45 and RHEL 10 bootc images
- No dependencies beyond coreutils, policycoreutils, setools (already in image)
- Exits cleanly (rc=0, "not a bootc system") on non-ostree hosts
- All output also goes to `logger -t idm-upgrade-audit` for journald
- JSON emitted via printf/heredoc — no jq dependency
- `ausearch -m avc` returns rc=1 when no denials found — must handle
- Follow existing code style from `scripts/lib/common.sh` (log_info/log_ok/log_err/log_warn)

## Review Focus

1. **Snapshot dir doesn't exist when validate runs** — validate without snapshot should run all checks in "no-baseline" mode (skip diffs, check current state only), not error out. Task 2 test covers this.
2. **semodule -l output format differs between Fedora and RHEL** — Fedora uses `module_name` per line, RHEL may include version. Use `awk '{print $1}'` to normalize. Task 1 step 3.
3. **Concurrent upgrades** — if two boots race through post-upgrade hooks, the snapshot dir and stamp files must not corrupt. Task 1 uses atomic `mv` for stamp file writes.
4. **Missing restorecon/semodule on minimal images** — `command -v` guard before each policycoreutils call, skip with warning if missing. Task 1 step 3.
5. **Empty /var/lib/dirsrv on fresh image** — relabel loops skip non-existent dirs silently. Already handled by `[[ -d "$dir" ]]` guard. Task 1 step 3.

---

### Task 1: Shared SELinux audit functions (`scripts/lib/selinux-audit.sh`)

Extracts and fixes the three-layer logic from `05-selinux-relabel.sh` into a sourceable library. Fixes the semodule checksum bug.

**Files:**
- Create: `scripts/lib/selinux-audit.sh`
- Create: `tests/test-selinux-audit.sh`

**Interfaces:**
- Consumes: nothing (leaf library)
- Produces: Functions sourced by Task 2 and Task 3:
  - `seaudit_snapshot_state(output_dir)` — captures all state files to `output_dir/`
  - `seaudit_load_policy_modules(dry_run)` — Layer 1, returns count of changes via `SEAUDIT_CHANGES`
  - `seaudit_relabel_contexts(dry_run)` — Layer 2, diff-based or targeted relabel
  - `seaudit_reconcile_booleans(dry_run)` — Layer 3, fix drifted booleans
  - `seaudit_validate(snapshot_dir)` — compare current state against snapshot, sets `SEAUDIT_RC` (0/1/2)
  - `seaudit_check_services()` — IPA service health check
  - Constants: `SEAUDIT_DIR="/var/lib/idm-image-mode/upgrade-audit"`, `SEAUDIT_IPA_DIRS`, `SEAUDIT_REQUIRED_BOOLEANS`

- [ ] **Step 1: Write test scaffolding**

Create `tests/test-selinux-audit.sh` with the test framework pattern matching existing tests. Tests run on the build host (not inside bootc), so they test function logic via mocking:

```bash
#!/bin/bash
# tests/test-selinux-audit.sh — Unit tests for selinux-audit.sh
# Runs outside bootc — mocks SELinux commands to test logic paths.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../scripts/lib/common.sh"

PASS=0 FAIL=0 TOTAL=0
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
assert_rc() {
    TOTAL=$((TOTAL+1))
    if [[ "$1" -eq "$2" ]]; then PASS=$((PASS+1)); log_ok "$3"
    else FAIL=$((FAIL+1)); log_err "$3: expected rc=$2, got rc=$1"; fi
}
```

Tests to include:
- `test_snapshot_creates_all_files` — mock semodule/getsebool/ausearch, verify 8 output files created
- `test_snapshot_handles_no_denials` — ausearch rc=1, verify empty avc-denials.log created
- `test_checksum_store_created` — verify `.pp.sha256` files written alongside snapshot
- `test_validate_no_baseline_mode` — validate with no snapshot dir runs checks, returns rc based on current state
- `test_validate_detects_missing_module` — module in snapshot not in mock semodule output → rc=1
- `test_validate_detects_boolean_drift` — boolean differs from required → rc=1
- `test_dry_run_no_side_effects` — dry_run=1, verify no semodule/setsebool/restorecon calls made (via call counter)
- `test_non_ostree_exits_clean` — no `/run/ostree-booted` → rc=0 with message

- [ ] **Step 2: Run tests to verify they fail**

Run: `bash tests/test-selinux-audit.sh`
Expected: FAIL — `selinux-audit.sh` doesn't exist yet, source fails.

- [ ] **Step 3: Implement `scripts/lib/selinux-audit.sh`**

Key design decisions for the implementer:

**Checksum bug fix:** Don't use `semodule -l --full` column 3. Instead, when snapshotting or after loading a module, store `sha256sum "$pp" > "${SEAUDIT_DIR}/.module-checksums/${mod_name}.sha256"`. On validate/repair, compare stored checksum against current `.pp` file checksum.

**Dry-run pattern:** Each function accepts a `dry_run` parameter (0 or 1). When `dry_run=1`:
- `semodule -i` → `echo "WOULD load: $mod_name"`
- `restorecon -Rv` → `restorecon -nv` (built-in check mode)
- `setsebool -P` → `echo "WOULD set: $bool=$value"`

**IPA dirs constant:**
```bash
SEAUDIT_IPA_DIRS=(
    /var/lib/dirsrv /var/lib/ipa /var/lib/certmonger /var/lib/pki
    /var/lib/softhsm /var/lib/sss /var/kerberos
    /run/ahdapa /etc/ahdapa /var/lib/ahdapa
    /var/lib/httpd /run/httpd
)
```

**Required booleans:**
```bash
declare -A SEAUDIT_REQUIRED_BOOLEANS=(
    [httpd_can_network_connect]=on
    [httpd_can_connect_ldap]=on
    [httpd_manage_ipa]=on
)
```

**Logging:** Use `logger -t idm-upgrade-audit` alongside stdout. When `--from-hook` is set (detected via `SEAUDIT_FROM_HOOK=1` env var), suppress colored stdout and log to journald only.

**Non-ostree guard:** Top of every public function:
```bash
if [[ ! -f /run/ostree-booted ]]; then
    echo "Not a bootc system — skipping"
    return 0
fi
```

**`seaudit_snapshot_state(output_dir)`:** Creates `output_dir/`, writes all 8 files from the design spec, creates `latest` symlink. Uses `ausearch -m avc -ts boot 2>/dev/null || true` to handle rc=1 (no denials). Writes `metadata.json` via heredoc with timestamp, hostname, `rpm -q` versions, and `bootc status --json 2>/dev/null | grep -o '"image":[^,}]*'` for image ref.

**`seaudit_validate(snapshot_dir)`:** When `snapshot_dir` is empty or doesn't exist, runs in no-baseline mode — checks current state only (modules loaded? booleans correct? services running? recent AVCs?). Sets `SEAUDIT_RC`: 0=clean, 1=auto-fixable, 2=manual investigation (new AVC types or service crash).

- [ ] **Step 4: Run tests to verify they pass**

Run: `bash tests/test-selinux-audit.sh`
Expected: All 8 tests PASS.

- [ ] **Step 5: Commit**

```bash
git add scripts/lib/selinux-audit.sh tests/test-selinux-audit.sh
git commit -m "feat: add shared SELinux audit functions for upgrade validation

Extract three-layer SELinux fix logic into sourceable library. Fix
semodule checksum comparison bug (was comparing CRC column against
SHA256). Add dry-run support and snapshot/validate/repair functions.

8 unit tests covering snapshot creation, no-baseline validate,
boolean drift detection, dry-run safety, and non-ostree exit."
```

---

### Task 2: CLI tool (`scripts/idm-upgrade-audit.sh`)

Main script with subcommand interface: snapshot, validate, repair.

**Files:**
- Create: `scripts/idm-upgrade-audit.sh`
- Create: `tests/test-upgrade-audit-cli.sh`

**Interfaces:**
- Consumes: `seaudit_*` functions from Task 1's `scripts/lib/selinux-audit.sh`
- Produces: Executable script installed to `/usr/local/lib/idm-image-mode/idm-upgrade-audit` (Task 5 handles COPY)

- [ ] **Step 1: Write CLI test**

Create `tests/test-upgrade-audit-cli.sh`:
- `test_usage_shown_no_args` — no args → usage text + rc=1
- `test_unknown_subcommand` — `badcmd` → error + rc=1
- `test_snapshot_subcommand_accepted` — `snapshot` runs (may fail on non-ostree, but parses OK)
- `test_validate_subcommand_accepted` — `validate` runs
- `test_repair_dry_run_flag` — `repair --dry-run` parses correctly
- `test_repair_from_hook_flag` — `repair --from-hook` sets `SEAUDIT_FROM_HOOK=1`
- `test_validate_against_flag` — `validate --against=/tmp/test` passes dir through
- `test_non_ostree_clean_exit` — on build host (non-bootc), all subcommands exit 0 with "not a bootc system"

- [ ] **Step 2: Run tests to verify they fail**

Run: `bash tests/test-upgrade-audit-cli.sh`
Expected: FAIL — script doesn't exist.

- [ ] **Step 3: Implement `scripts/idm-upgrade-audit.sh`**

Structure:
```
#!/bin/bash
set -euo pipefail
# Source shared libs
source "$(dirname "$0")/lib/selinux-audit.sh"

# Parse subcommand + flags
# Dispatch to seaudit_* functions
# Format output per design spec report format
```

**Subcommand dispatch:**
- `snapshot` → `seaudit_snapshot_state "$SEAUDIT_DIR/$(date +%Y-%m-%d-%H%M%S)"`
- `validate` → parse `--against=` flag, default to `$SEAUDIT_DIR/latest`, call `seaudit_validate`, format report
- `repair` → parse `--dry-run` and `--from-hook`, call three-layer functions with dry_run flag, then auto-validate

**Report formatting:** Use the structured format from the design spec. Each section (POLICY MODULES, FILE CONTEXTS, BOOLEANS, AVC DENIALS, SERVICES) with ✓/⚠ markers and CI ref lines for known failure patterns. Map known patterns:
- Missing module + dirsrv context mismatch → "CI ref: build #16766"
- ahdapa policy not loaded → "CI ref: build #16848"
- dontaudit-masked denial → "CI ref: kuipad socket 503"

**JSON output:** Also write report as JSON to `$SEAUDIT_DIR/latest-report.json` for CI artifact collection.

- [ ] **Step 4: Run tests to verify they pass**

Run: `bash tests/test-upgrade-audit-cli.sh`
Expected: All 8 tests PASS.

- [ ] **Step 5: Make executable and commit**

```bash
chmod +x scripts/idm-upgrade-audit.sh
git add scripts/idm-upgrade-audit.sh tests/test-upgrade-audit-cli.sh
git commit -m "feat: add idm-upgrade-audit CLI tool

Subcommands: snapshot, validate, repair (with --dry-run).
Structured report with CI reference links for known failure patterns.
JSON output for CI artifact collection."
```

---

### Task 3: Refactor hook + fix pre/post ordering

Refactors `05-selinux-relabel.sh` to wrapper and splits `idm-post-upgrade.sh` to run SELinux hooks before `ipa-server-upgrade`.

**Files:**
- Modify: `config/post-upgrade.d/05-selinux-relabel.sh` (full replacement → wrapper)
- Modify: `config/idm-post-upgrade.sh:27-55` (split `run_hooks` into `run_pre_hooks` + `run_post_hooks`)
- Create: `tests/test-hook-ordering.sh`

**Interfaces:**
- Consumes: `seaudit_*` functions from Task 1, CLI from Task 2
- Produces: Updated hook system where `0x-*` hooks run before upgrade, `1x+` hooks run after

- [ ] **Step 1: Write hook ordering test**

Create `tests/test-hook-ordering.sh`:
- `test_pre_hooks_found` — hooks numbered `0[0-9]-*` are classified as pre-upgrade
- `test_post_hooks_found` — hooks numbered `[1-9][0-9]-*` are classified as post-upgrade
- `test_wrapper_sources_lib` — `05-selinux-relabel.sh` sources `selinux-audit.sh` or calls the main script
- `test_wrapper_fallback` — if main script missing, wrapper runs inline repair (not error)

- [ ] **Step 2: Run tests to verify they fail**

Run: `bash tests/test-hook-ordering.sh`
Expected: FAIL — current `run_hooks` doesn't distinguish pre/post.

- [ ] **Step 3: Modify `config/idm-post-upgrade.sh`**

Replace single `run_hooks()` with two functions:

`run_pre_upgrade_hooks()` — finds hooks matching `$HOOKS_DIR/0[0-9]-*.sh`, runs them. Called BEFORE `ipa-server-upgrade` on line 100.

`run_post_upgrade_hooks()` — finds hooks matching `$HOOKS_DIR/[1-9][0-9]-*.sh`, runs them. Called AFTER `ipa-server-upgrade` succeeds (where `run_hooks` currently is on line 103).

The existing `run_hooks` call on line 113 (first-boot stamp path, no version change) should run all hooks — keep a `run_all_hooks()` that calls both.

- [ ] **Step 4: Replace `config/post-upgrade.d/05-selinux-relabel.sh`**

Replace entire file with wrapper:

```bash
#!/bin/bash
# 05-selinux-relabel.sh — Pre-upgrade SELinux reconciliation (wrapper)
# Calls idm-upgrade-audit repair in hook mode. Falls back to inline
# if the main script is not installed.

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
```

- [ ] **Step 5: Run tests to verify they pass**

Run: `bash tests/test-hook-ordering.sh`
Expected: All 4 tests PASS.

- [ ] **Step 6: Commit**

```bash
git add config/post-upgrade.d/05-selinux-relabel.sh config/idm-post-upgrade.sh tests/test-hook-ordering.sh
git commit -m "fix: run SELinux hooks before ipa-server-upgrade, not after

Split hook runner into pre-upgrade (0x-*) and post-upgrade (1x+)
phases. SELinux relabel must happen before ipa-server-upgrade because
dirsrv won't start with wrong labels (build #16766).

Refactor 05-selinux-relabel.sh to thin wrapper calling idm-upgrade-audit
with inline fallback for images without the tool installed."
```

---

### Task 4: Containerfile integration + install paths

COPY the new files into the bootc image so they're available on the booted host.

**Files:**
- Modify: `Containerfile.server` (add COPY lines)
- Modify: `Containerfile.server-f45` (same COPY lines)

**Interfaces:**
- Consumes: Files from Tasks 1-3
- Produces: `/usr/local/lib/idm-image-mode/selinux-audit.sh` and `/usr/local/lib/idm-image-mode/idm-upgrade-audit` available on booted host

- [ ] **Step 1: Add existing test assertion**

Add to `tests/test-build.sh` (or verify it already checks COPY targets):
- `assert_file_in_image /usr/local/lib/idm-image-mode/idm-upgrade-audit`
- `assert_file_in_image /usr/local/lib/idm-image-mode/selinux-audit.sh`
- `assert_file_in_image /usr/local/sbin/idm-post-upgrade` (already there)
- `assert_executable_in_image /usr/local/lib/idm-image-mode/idm-upgrade-audit`

- [ ] **Step 2: Modify `Containerfile.server`**

After the existing `COPY config/idm-firstboot.sh` block (line 33-35), add:

```dockerfile
# Post-upgrade hooks and SELinux audit tool
COPY config/idm-post-upgrade.sh /usr/local/sbin/idm-post-upgrade
COPY config/idm-post-upgrade.service /etc/systemd/system/idm-post-upgrade.service
COPY config/post-upgrade.d/ /usr/local/lib/idm-image-mode/post-upgrade.d/
COPY scripts/lib/selinux-audit.sh /usr/local/lib/idm-image-mode/selinux-audit.sh
COPY scripts/idm-upgrade-audit.sh /usr/local/lib/idm-image-mode/idm-upgrade-audit
```

After the existing `chmod` block (line 43), add:
```dockerfile
RUN chmod 755 /usr/local/lib/idm-image-mode/idm-upgrade-audit \
    && chmod 755 /usr/local/lib/idm-image-mode/post-upgrade.d/*.sh
```

Check if `idm-post-upgrade.sh` and its `.service` are already COPYed. If not, add them. If yes, verify paths match what `idm-post-upgrade.sh` expects for `HOOKS_DIR`.

Update `HOOKS_DIR` in `idm-post-upgrade.sh` to match the COPY destination: `/usr/local/lib/idm-image-mode/post-upgrade.d`.

- [ ] **Step 3: Apply same changes to `Containerfile.server-f45`**

Mirror the COPY lines from step 2.

- [ ] **Step 4: Verify image builds**

Run: `podman build -t localhost/idm-image-mode-server:test -f Containerfile.server .`
Expected: Build succeeds, all COPY targets resolve.

If build host lacks bootc base image, verify COPY syntax is correct by dry-run inspection only.

- [ ] **Step 5: Commit**

```bash
git add Containerfile.server Containerfile.server-f45
git commit -m "feat: install idm-upgrade-audit and SELinux hooks in bootc image

Add COPY lines for selinux-audit.sh, idm-upgrade-audit, post-upgrade
hooks, and post-upgrade service to server Containerfiles. Update
HOOKS_DIR to match install path."
```

---

### Task 5: Documentation update

Update existing SELinux doc and add CLI usage to README.

**Files:**
- Modify: `docs/selinux-image-mode.md` (add tool usage section)
- Modify: `README.md` (add upgrade audit to quick reference)

**Interfaces:**
- Consumes: All prior tasks
- Produces: Updated docs

- [ ] **Step 1: Add tool usage section to `docs/selinux-image-mode.md`**

After the "Implementation Status" table, add a new section:

```markdown
## Using idm-upgrade-audit

### Pre-upgrade snapshot
```bash
idm-upgrade-audit snapshot
```

### Post-upgrade validation
```bash
idm-upgrade-audit validate
# With specific snapshot:
idm-upgrade-audit validate --against=/var/lib/idm-image-mode/upgrade-audit/2026-12-17-143022
```

### Repair (apply three-layer fix)
```bash
# See what would change:
idm-upgrade-audit repair --dry-run
# Apply fixes:
idm-upgrade-audit repair
```

### idm-ci integration
```yaml
# In upgrade metadata YAML:
- name: selinux-snapshot
  hosts: all
  command: /usr/local/lib/idm-image-mode/idm-upgrade-audit snapshot

- name: selinux-validate
  hosts: all
  command: /usr/local/lib/idm-image-mode/idm-upgrade-audit validate
  failed_when: selinux_result.rc == 2
```
```

Update the Implementation Status table: change "Post-upgrade SELinux reconciliation" status from "Implemented, needs CI validation" to "Working — `idm-upgrade-audit` tool + pre-upgrade hook ordering fix".

- [ ] **Step 2: Add to README.md**

Under the Testing section, add:

```markdown
## Upgrade Audit

```bash
./scripts/idm-upgrade-audit.sh snapshot     # before bootc upgrade
./scripts/idm-upgrade-audit.sh validate     # after upgrade
./scripts/idm-upgrade-audit.sh repair --dry-run  # see what repair would do
./scripts/idm-upgrade-audit.sh repair       # apply SELinux fixes
```
```

- [ ] **Step 3: Commit**

```bash
git add docs/selinux-image-mode.md README.md
git commit -m "docs: add idm-upgrade-audit usage and update SELinux status"
```

---

## EnMaaS Testing Handoff

Tasks 1-2 produce scripts testable without a live bootc system (mocked SELinux commands). These are good candidates for EnMaaS:

| What to test | EnMaaS session | How |
|---|---|---|
| CLI parsing + flag handling | `poc` | Run `test-upgrade-audit-cli.sh` directly — no bootc needed |
| Shared function unit tests | `poc` | Run `test-selinux-audit.sh` with mocked commands |
| Hook ordering logic | `poc` | Run `test-hook-ordering.sh` — file classification only |
| Full integration (snapshot→upgrade→validate→repair) | `poc` with Beaker | Needs bootc VM. Trigger idm-ci with upgrade metadata + audit phases |
| Containerfile build validation | `poc` | `podman build` smoke test |
| Dry-run safety (no mutations) | `poc` | Mock env, run `repair --dry-run`, assert no state changed |

The first three are unit-testable on any Fedora host. The Beaker integration test reuses the existing `bootc-idm-upgrade-rollback-fedora-44.yaml` metadata with two new phases injected.
