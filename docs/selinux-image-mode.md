# SELinux Handling in Image Mode

How SELinux is managed for IPA and Arbiter Hub bootc images. Covers the core
problem, what's implemented, and the audit process for building custom policy.

## The Core Problem

bootc images are immutable (`/usr` read-only, `/var` persistent). This breaks
two SELinux assumptions:

1. **RPM scriptlets don't run on the booted host.** `%post` scripts that call
   `semodule -i` or `restorecon` execute at image build time inside a
   container, not on the running system. Policy modules loaded during build may
   not persist into the host's policy store.

2. **`/var` survives image switches without relabeling.** On `bootc switch` or
   upgrade, `/usr` is replaced but `/var` retains old file contexts. Directories
   like `/var/lib/dirsrv` and `/var/lib/ipa` can end up with wrong labels,
   causing `Access Denied` from 389 Directory Server.

## IPA Image (`idm-image-mode`)

Three layers, all gated on `[[ -f /run/ostree-booted ]]`:

### Layer 1 — Firstboot `/var` Relabel

**File:** `config/idm-firstboot.sh` (lines 74–82)

Runs early in firstboot, before `ipa-server-install`:

```bash
for dir in /var/lib/dirsrv /var/lib/ipa /var/lib/certmonger /var/lib/pki; do
    [[ -d "$dir" ]] && restorecon -Rv "$dir"
done
```

Covers IPA data directories that persist across image switches. Without this,
`dirsrv` gets SELinux denials on its LMDB database files.

### Layer 2 — ahdapa Policy Module Reload

**File:** `config/idm-firstboot.sh` (lines 410–421)

The ahdapa RPM ships a `.pp` policy module, but `semodule -i` during image
build may not persist. Firstboot checks and conditionally reloads:

```bash
AHDAPA_PP="/usr/share/selinux/packages/ahdapa.pp"
if [[ -f "$AHDAPA_PP" ]] && ! semodule -l | grep -q "^ahdapa$"; then
    semodule -i "$AHDAPA_PP"
fi
restorecon -Rv /run/ahdapa /etc/ahdapa /var/lib/ahdapa
```

The ahdapa socket (`/run/ahdapa/ahdapa.sock`) needs `ahdapa_var_run_t` for
httpd to proxy to it. The `.pp` module defines that type.

### Layer 3 — Post-Upgrade SELinux Reconciliation

**File:** `config/post-upgrade.d/05-selinux-relabel.sh`

Runs as a post-upgrade hook (numbered `05` so it executes before schema and
ahdapa hooks that depend on correct contexts). Three steps:

**Step 1 — Load new/updated policy modules:**
Diffs `semodule -l` against `.pp` files in `/usr/share/selinux/packages/`.
Loads any module not present or with a changed checksum. Handles the case
where RPM `%post` ran `semodule -i` at image build time but the host's
persistent `/var/lib/selinux` policy store doesn't have it.

**Step 2 — Diff-based relabel (upstream `selinux-policy` pattern):**
Replicates the `%selinux_relabel_pre`/`%selinux_relabel_post` RPM macro
pattern from upstream `selinux-policy` ([rpm.macros L117](https://gitlab.com/redhat/centos-stream/rpms/selinux-policy/-/blob/c10s/rpm.macros#L117)).
On mutable RHEL, RPM scriptlets save `file_contexts` before update and
run `fixfiles -C` after to only relabel paths where context definitions
changed. On bootc, scriptlets don't run, so the hook does it:
- Saves `/etc/selinux/targeted/contexts/files/file_contexts` to
  `/var/lib/idm-image-mode/.file_contexts.pre` after each run
- On upgrade, diffs old vs new `file_contexts` and runs
  `fixfiles -C <old> restore` — only touches paths with changed definitions
- On first run (no baseline), falls back to targeted `restorecon -Rv` on
  IPA core + ahdapa + kerberos + httpd directories

**Step 3 — Reconcile booleans:**
Re-applies required booleans (`httpd_can_network_connect`,
`httpd_can_connect_ldap`, `httpd_manage_ipa`) if they differ from expected
values. Handles the case where the host's persistent boolean store retains
old-image values after `bootc upgrade`.

Stamp file `/var/lib/idm-image-mode/.selinux-policy-version` tracks the
`selinux-policy` RPM version that was last reconciled.

## Arbiter Hub Images

Containers handle most workload, so SELinux concerns are mainly about nginx
reverse-proxying to Podman container ports.

### Build-Time Boolean

**File:** `deploy/containerfiles/Containerfile.bootc-hub` (line 59)

```bash
RUN setsebool -P httpd_can_network_connect on
```

Baked into the image. nginx needs this boolean to proxy to container ports
(API on 8400, MCP on 8401, UI on 8402). `-P` makes it persistent across
reboots.

### Firstboot Belt-and-Suspenders

**Files:** `deploy/bootc/hub-firstboot.sh` (line 82),
`deploy/bootc/server-firstboot.sh` (line 239)

```bash
setsebool -P httpd_can_network_connect on
```

Re-set at firstboot in case an image switch or policy update cleared the
boolean.

## The `dontaudit` Problem

Standard permissive-mode testing misses some denials. SELinux `dontaudit` rules
suppress certain AVCs even in permissive mode.

**Example:** The kuipad socket 503 error was invisible in permissive. Only
appeared after running `semodule -DB` (disable dontaudit rules + disable
booleans) in enforcing mode.

## Audit Process for Building Custom Policy

Run both permissive and enforcing to capture all denials:

| Step | Mode | Command | What It Catches |
|------|------|---------|-----------------|
| 1 | Permissive | `setenforce 0` → full workflow → `ausearch -m avc -ts boot` | Bulk of denials |
| 2 | Enforcing | `setenforce 1` → re-run workflow → collect | Denials masked by dontaudit in permissive |
| 3 | Enforcing + `-DB` | `semodule -DB` → re-run → collect | Denials hidden by dontaudit rules |
| 4 | Build policy | Merge logs → `audit2allow -M idm-imagemode` → `.pp` | Custom policy module to ship |

The resulting `.pp` module gets added to either the Containerfile (build-time)
or firstboot (runtime), with a conditional `semodule -l` check to avoid
reloading if already present.

## Policy Review — Do NOT Ship Blind audit2allow Output

`audit2allow` is a "dumb" tool — it allows whatever access it finds in the
audit log without understanding whether that access *should* be allowed. With
`semodule -DB`, dontaudit-suppressed denials appear in the log, and
`audit2allow` will blindly allow them. Every generated `.te` must be manually
reviewed before shipping.

### enforcement-mcp Tools for Policy Assessment

Instead of blind `audit2allow`, use enforcement-mcp's SELinux analysis tools:

| Tool | Purpose | Replaces |
|------|---------|----------|
| `avc_denials()` | Parse AVC denials from audit log or raw text. Structured JSON with source/target types, class, permissions. Supports offline mode (raw_text param). | Manual `ausearch` + grep |
| `denial_explain()` | Per-denial: checks if a boolean fixes it, if no allow rule exists, or if it's a constraint/type mismatch. Returns root cause + fix options. | Blind `audit2allow` |
| `policy_query()` | Queries `sesearch --allow` for a source type. Shows existing rules with conditionals. | Manual `sesearch` |
| `generate_module()` | Creates CIL module from denials with deduplication. **Includes risk scoring and boolean alternatives.** | `audit2allow -M` |
| `assess_risk()` | Scores policy changes 0–100: blast radius, permission severity (execmem/relabelto = high), target sensitivity (shadow_t/kernel_t = high). Returns low/medium/high/critical + recommendation. | Manual review |
| `file_context()` | Compares expected vs actual SELinux context for a path. Returns mismatch + fix command. | Manual `restorecon -nv` |

### Recommended Workflow

1. Collect denials (permissive + enforcing + `-DB`, as above)
2. `avc_denials(raw_text=<log>)` → structured denial list
3. `denial_explain()` each denial → boolean fix or new rule needed?
4. `generate_module()` for denials that need rules → CIL module with risk scores
5. `assess_risk()` on generated module → refuse if critical, review if high
6. Manual review of `.te` — remove probes, shadow_t access, execmem unless justified
7. Ship only after review

## Implementation Status

| Mechanism | IPA Image | Arbiter Hub | Status |
|-----------|-----------|-------------|--------|
| `/var/lib/*` restorecon on firstboot | 4 directories | N/A (containers) | Working |
| ahdapa `.pp` reload + restorecon | Conditional on ostree | N/A | Working, needs CI validation |
| `httpd_can_network_connect` boolean | N/A | Build + firstboot | Working |
| Post-upgrade SELinux reconciliation | `idm-upgrade-audit` tool + pre-upgrade hook ordering | N/A | Working |
| Full permissive + enforcing audit | Planned | Planned | Not started |
| Custom `.pp` module from audit | Not yet | Not yet | Blocked on audit |
| `semodule -DB` dontaudit sweep | Done once (kuipad) | Not done | Needs CI automation |

## CI Build History (SELinux-related failures)

- **#16766** — `dirsrv` Access Denied after `bootc switch`. Root cause: `/var/lib/dirsrv` had wrong SELinux context. Fixed by Layer 1 restorecon.
- **#16848** — ahdapa 404 on bootc. Partial root cause: SELinux policy module not loaded, httpd couldn't connect to ahdapa socket. Fixed by Layer 2 policy reload.
- **kuipad socket 503** — invisible in permissive. Only caught with `semodule -DB` in enforcing. Led to the dual-mode audit recommendation.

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

Add pre/post upgrade phases to metadata YAML:

```yaml
# Phase 1.9: Pre-upgrade SELinux snapshot
- name: selinux-snapshot
  hosts: all
  command: /usr/local/lib/idm-image-mode/idm-upgrade-audit snapshot

# Phase 3.1: Post-upgrade SELinux validation
- name: selinux-validate
  hosts: all
  command: /usr/local/lib/idm-image-mode/idm-upgrade-audit validate
  failed_when: selinux_result.rc == 2
```

## References

- Alexander Bokovoy's design doc: "Considerations for RHEL IdM in RHEL Image Mode"
- `semodule -DB`: disables dontaudit rules and resets booleans to defaults, exposing all denials
- `restorecon -Rv`: recursively restores file contexts from policy, verbose output
- `ausearch -m avc -ts boot`: searches audit log for AVC denials since last boot
