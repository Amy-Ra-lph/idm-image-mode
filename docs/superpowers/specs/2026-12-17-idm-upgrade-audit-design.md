# idm-upgrade-audit: SELinux + IPA Upgrade Validation Tool

**Date:** 2026-12-17
**Requested by:** afarley (for ftrivino / IdM engineering)
**Context:** Builds #16766, #16848, kuipad socket 503, and #16826 proved that
bootc image switches break SELinux in predictable ways. We built three fix
layers (firstboot relabel, policy module reload, post-upgrade diff-based
reconciliation). This tool makes those failures visible and fixable on demand.

## Intent

Give ftrivino's engineering team a single script that answers: "is this bootc
IdM host's SELinux state correct after an image upgrade, and if not, what
exactly is wrong and how do I fix it?"

## Goals

- Capture SELinux + IPA service state before an upgrade (snapshot)
- Validate state after upgrade against the snapshot (diff + checks)
- Report exactly what changed, what was auto-fixed by hooks, and what's still broken
- Repair a broken system on demand without rebooting (reuse the three-layer fix logic)
- Dry-run mode: show what repair *would* do without changing anything
- Integrate into idm-ci metadata as pre/post-upgrade phases
- Runnable standalone on any bootc IdM host via SSH

## Non-Goals

- Replacing the existing post-upgrade hooks — they still run at boot
- Covering non-SELinux upgrade issues (schema migration, replication health)
- Supporting non-bootc (mutable RPM) RHEL — tool exits early if not ostree-booted

## Anti-Goals

- Blind `audit2allow` policy generation — the tool reports denials and
  suggests investigation, not auto-generated `.te` modules
- Making engineering think they don't need to understand SELinux — the report
  explains *why* each issue matters, referencing the CI build that caught it

## Approaches Considered

**A — Report-only script.** `--snapshot` + `--validate`. Shows what's wrong,
doesn't fix it. Simple, no duplication with existing hooks.
*Dropped:* The killer feature is `--repair --dry-run` — engineering can SSH in,
see exactly what's wrong, see what the fix would do, then apply it. Report-only
leaves them searching for the right `restorecon` incantation.

**B — Report + repair with dry-run (chosen).** Same snapshot/validate, plus
`--repair` and `--dry-run`. The existing `05-selinux-relabel.sh` hook gets
refactored to call this script's repair logic, eliminating duplication. One
source of truth for the three-layer fix.

*Why B:* `--repair --dry-run` is the value-add for ftrivino. Sync concern is
solved by making the hook a thin wrapper around the same functions.

## Design

### Script: `scripts/idm-upgrade-audit.sh`

Four modes via subcommand:

```
idm-upgrade-audit snapshot    # pre-upgrade state capture
idm-upgrade-audit validate    # post-upgrade diff + checks
idm-upgrade-audit repair      # apply three-layer fix on demand
idm-upgrade-audit repair --dry-run  # show what repair would do
```

### Snapshot (`snapshot`)

Captures to `/var/lib/idm-image-mode/upgrade-audit/YYYY-MM-DD-HHMMSS/`:

| File | Content |
|------|---------|
| `modules.list` | `semodule -l` output — all loaded policy modules |
| `modules.checksums` | SHA256 of each `.pp` in `/usr/share/selinux/packages/` |
| `booleans.state` | `getsebool -a` output |
| `file-contexts.snapshot` | Copy of `/etc/selinux/targeted/contexts/files/file_contexts` |
| `ipa-paths.contexts` | `ls -laZ` on `/var/lib/{dirsrv,ipa,certmonger,pki,ahdapa}`, `/run/ahdapa`, `/etc/ahdapa` |
| `services.state` | `ipactl status`, `systemctl is-active` for dirsrv/httpd/certmonger/ahdapa/gssproxy |
| `avc-denials.log` | `ausearch -m avc -ts boot` |
| `rpm-versions.txt` | RPM versions of freeipa-server, selinux-policy, ahdapa |
| `metadata.json` | Timestamp, hostname, ostree commit, bootc image ref |

Also symlinks `latest` → current snapshot dir.

### Validate (`validate`)

Compares current state against `latest` snapshot (or `--against=<dir>`).
Checks in order:

1. **Policy modules** — any new `.pp` files not loaded? Any loaded modules
   with changed checksums vs snapshot?
2. **File contexts** — diff `file_contexts` snapshot vs current. List paths
   where definitions changed.
3. **IPA path labels** — `restorecon -nv` (dry check) on all IPA dirs. Any
   mismatches?
4. **Booleans** — required booleans (`httpd_can_network_connect`,
   `httpd_can_connect_ldap`, `httpd_manage_ipa`) match expected values?
5. **AVC denials** — new denials since snapshot? Parse and categorize.
6. **Service health** — all IPA services running? dirsrv responding to
   LDAPI? httpd serving?
7. **ahdapa** (if installed) — policy module loaded? Socket exists with
   correct context? httpd can proxy?

Output: structured report to stdout + JSON to audit dir. Exit codes:
- 0: all checks pass
- 1: issues found, auto-fixable by repair
- 2: issues found, needs manual investigation (new AVC types, service crash)

### Repair (`repair`)

Runs the three-layer fix. Same logic as `05-selinux-relabel.sh` but
extracted into shared functions:

1. **Layer 1 — Policy modules:** Load any `.pp` not in host policy store,
   update any with changed checksum
2. **Layer 2 — File contexts:** `fixfiles -C` diff-based relabel if baseline
   exists, targeted `restorecon -Rv` on IPA dirs otherwise
3. **Layer 3 — Booleans:** `setsebool -P` for any that drifted

Each layer reports what it did. With `--dry-run`, replaces `semodule -i` with
"WOULD load", `restorecon -Rv` with `restorecon -nv` (check mode),
`setsebool -P` with "WOULD set".

After repair, runs validate automatically to confirm fix.

### Hook Refactor

`config/post-upgrade.d/05-selinux-relabel.sh` becomes a thin wrapper:

```bash
#!/bin/bash
exec /usr/local/lib/idm-image-mode/idm-upgrade-audit repair --from-hook
```

The `--from-hook` flag tells the script it's running in hook context (logs via
`logger`, no interactive output). The shared repair functions live in
`scripts/lib/selinux-audit.sh`, sourced by both the main script and the hook.

### idm-ci Integration

Two phases in upgrade metadata YAML:

```yaml
# Phase 1.9: Pre-upgrade SELinux snapshot
- name: selinux-snapshot
  hosts: all
  command: /usr/local/lib/idm-image-mode/idm-upgrade-audit snapshot

# Phase 3.1: Post-upgrade SELinux validation
- name: selinux-validate
  hosts: all
  command: /usr/local/lib/idm-image-mode/idm-upgrade-audit validate
  register: selinux_result
  failed_when: selinux_result.rc == 2
```

Exit code 1 (auto-fixable) doesn't fail the CI run because the hooks should
have already repaired it — but the report is captured in artifacts.
Exit code 2 (manual investigation needed) fails the run.

### Report Format

Human-readable stdout with structured sections:

```
══════════════════════════════════════════════════════
 IdM Upgrade Audit — validate
 Host: idm1.example.com
 Image: quay.io/fedora/fedora-bootc:44 (abc123→def456)
 Snapshot: 2026-12-17-143022
══════════════════════════════════════════════════════

POLICY MODULES
  ✓ 23 modules unchanged
  ⚠ ahdapa: not loaded (was loaded in snapshot)
    → repair: semodule -i /usr/share/selinux/packages/ahdapa.pp
    CI ref: build #16848 — same failure pattern

FILE CONTEXTS
  ✓ file_contexts unchanged (targeted-4.7.1)
  ⚠ /var/lib/dirsrv/slapd-EXAMPLE-COM/db: context mismatch
    expected: system_u:object_r:dirsrv_var_lib_t:s0
    actual:   system_u:object_r:var_lib_t:s0
    → repair: restorecon -Rv /var/lib/dirsrv
    CI ref: build #16766 — dirsrv Access Denied after bootc switch

BOOLEANS
  ✓ httpd_can_network_connect = on
  ✓ httpd_can_connect_ldap = on
  ✓ httpd_manage_ipa = on

AVC DENIALS
  ✓ No new denials since snapshot

SERVICES
  ✓ dirsrv@EXAMPLE-COM: active
  ✓ httpd: active
  ✓ certmonger: active
  ⚠ ahdapa: failed
    → likely caused by missing SELinux policy (see POLICY MODULES)
    CI ref: build #16848

RESULT: 2 issues found (auto-fixable)
  Run: idm-upgrade-audit repair
  Or:  idm-upgrade-audit repair --dry-run
```

The `CI ref` lines are the bridge from Option C — each known failure pattern
references the build that first caught it, so engineering sees the evidence
chain.

### File Layout

```
scripts/
  idm-upgrade-audit.sh          # main script (snapshot/validate/repair)
  lib/
    selinux-audit.sh             # shared functions (three-layer fix logic)
config/
  post-upgrade.d/
    05-selinux-relabel.sh        # refactored → thin wrapper
```

Both `idm-upgrade-audit.sh` and `selinux-audit.sh` are also installed to
`/usr/local/lib/idm-image-mode/` via Containerfile COPY, so they're available
on the booted host.

### Constraints

- Must work on Fedora 44/45 and RHEL 10 bootc images
- No external dependencies beyond coreutils, policycoreutils, setools
- Exits cleanly (rc=0, "not a bootc system") on non-ostree hosts
- All output also goes to `logger -t idm-upgrade-audit` for journald
