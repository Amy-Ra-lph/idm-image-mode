# STRIDE Threat Assessment: IdM Image Mode Self-Updating Appliance

**Date:** 2026-12-23
**Scope:** Auto-update lifecycle — registry pull through post-upgrade validation
**Components:** idm-bootc-update.sh, idm-post-upgrade.sh, update-policy.conf, bootc, systemd timer
**Authors:** Amy Ralph, Claude Opus 4.6

## 1. System Overview

```
┌──────────────┐    bootc pull     ┌──────────────┐    reboot     ┌──────────────┐
│   Registry   │ ───────────────►  │  bootc stage  │ ──────────►  │  New rootfs   │
│  (Quay/GHCR) │   TLS + digest   │  (local disk) │   systemd    │  (ostree)     │
└──────────────┘                   └──────────────┘              └──────┬───────┘
                                                                        │
                                   ┌──────────────┐                     │
                                   │ update-policy │                     ▼
                                   │    .conf      │──────►  ┌──────────────────┐
                                   └──────────────┘          │ idm-post-upgrade │
                                                             │  - SELinux audit │
       ┌──────────────┐                                      │  - ipa-upgrade   │
       │  Replication  │◄────── gate check ──────────────────│  - auto-rollback │
       │    peers      │                                      └──────────────────┘
       └──────────────┘
```

**Trust boundaries:**
- TB1: Registry → host (network, image integrity)
- TB2: Config files → update logic (local filesystem)
- TB3: Host → IPA peers (Kerberos, LDAP replication)
- TB4: Update logic → systemd (privilege boundary)

## 2. STRIDE Analysis

### 2.1 Spoofing

| ID | Threat | Component | Severity | Current Mitigation | Gap |
|----|--------|-----------|----------|-------------------|-----|
| S1 | **Registry impersonation** — attacker redirects DNS or MitMs TLS to serve malicious image | TB1: Registry pull | **Critical** | TLS transport (bootc uses HTTPS) | No image signature verification (cosign/sigstore). TLS alone doesn't prove image authenticity if registry account is compromised. |
| S2 | **Peer spoofing in replication gate** — rogue host answers `ipa-replica-manage list` with fake healthy status | TB3: Replication check | **Medium** | Kerberos authentication (GSSAPI bind) | Gate trusts IPA's own tools. If IPA is already compromised, gate is moot — but that's a broader compromise, not specific to auto-update. |
| S3 | **Timer spoofing** — attacker creates a second timer or triggers `systemctl start idm-bootc-update` to force immediate update | TB4: systemd | **Low** | Requires root access | If attacker has root, they can do anything. Not an auto-update-specific threat. |

**Recommendations:**
- **S1 (IMPLEMENTED):** Image signature verification via `/etc/containers/policy.json` with Konflux cosign public key. Enforced at pull time by bootc's `containers/image` library — unsigned or mis-signed images are rejected before reaching disk. `VERIFY_SIGNATURES` knob in update-policy.conf allows dev/test override.

### 2.2 Tampering

| ID | Threat | Component | Severity | Current Mitigation | Gap |
|----|--------|-----------|----------|-------------------|-----|
| T1 | **Image payload tampering** — compromised registry serves image with backdoored binaries | TB1: Image content | **Critical** | None beyond TLS | No content trust. `bootc upgrade` pulls whatever the tag points to. |
| T2 | **Policy config tampering** — attacker modifies update-policy.conf to disable gates, change window, enable AUTO_REBOOT | TB2: Config file | **High** | Standard Unix file permissions (root:root 644) | Config is a plain text file on the root filesystem. Any process with root write can silently change update behavior. |
| T3 | **Rollback target tampering** — attacker plants a compromised image as the "previous" version, then triggers a failure to force rollback into it | TB1+TB4: Rollback | **High** | bootc manages the rollback target | Two-stage attack: (1) push malicious v2, appliance auto-updates to it; (2) push clean v3 that intentionally fails ipa-server-upgrade; (3) auto-rollback reverts to malicious v2. |
| T4 | **Post-upgrade hook injection** — attacker drops a script into /usr/local/lib/idm-image-mode/post-upgrade.d/ | TB2: Hook directory | **High** | /usr is read-only on bootc (ostree) | Strong mitigation — /usr is immutable. Hooks can only be added via a new image build. |
| T5 | **SELinux audit data manipulation** — attacker clears audit.log before validation runs | TB2: Audit pipeline | **Medium** | auditd writes to /var/log/audit/ | Root can truncate audit.log. Persistent journald (now enabled) provides a parallel record. |

**Recommendations:**
- **T1:** Same as S1 — cosign verification.
- **T2:** Add integrity check: hash update-policy.conf at image build time, verify before reading. Or make it a systemd drop-in in /etc/systemd/ with immutable attr.
- **T3:** This is the most subtle attack. Mitigations: (a) cosign on rollback target too, (b) limit auto-rollback count (don't rollback to an image that was itself a rollback source), (c) alert on rollback events.

### 2.3 Repudiation

| ID | Threat | Component | Severity | Current Mitigation | Gap |
|----|--------|-----------|----------|-------------------|-----|
| R1 | **Silent update with no audit trail** — update occurs but logs are lost, no evidence of what image was running | Journald + stamp file | **Medium** | Persistent journald (Storage=persistent, 90d retention). Stamp file at /var/lib/idm-image-mode/.image-version. `.last-auto-update` timestamp. | No remote log shipping. Local-only logs can be tampered by root. |
| R2 | **Rollback without attribution** — auto-rollback occurs but no alert is sent to administrators | Auto-rollback path | **Medium** | Journal entry logged | No external notification. Admin may not know a rollback happened until they check. |

**Recommendations:**
- **R1:** Add remote syslog/journal forwarding config option. Consider integration with Satellite/Insights for fleet-wide visibility.
- **R2:** Add `POST_ROLLBACK_HOOK=` to update-policy.conf — webhook or script that fires on rollback. Essential for fleet management.

### 2.4 Information Disclosure

| ID | Threat | Component | Severity | Current Mitigation | Gap |
|----|--------|-----------|----------|-------------------|-----|
| I1 | **Registry credentials exposed** — bootc pull authenticates to private registry; credentials on disk | TB1: Registry auth | **Medium** | Standard podman/containers auth.json | auth.json at /run/containers or ~/.docker/config.json. Readable by root. |
| I2 | **Kerberos keytab exposure during gate check** — `kinit -k` uses host keytab | TB3: Kerberos | **Low** | Standard IPA keytab permissions (root:root 600) | Normal IPA operation. Not specific to auto-update. |
| I3 | **Policy config reveals maintenance window** — attacker reads update-policy.conf to know when host will reboot | TB2: Config file | **Low** | File permissions | Low-value information. |

**Recommendations:**
- **I1:** Ensure registry auth uses short-lived tokens where possible. Document credential rotation for private registries.

### 2.5 Denial of Service

| ID | Threat | Component | Severity | Current Mitigation | Gap |
|----|--------|-----------|----------|-------------------|-----|
| D1 | **Reboot loop** — malicious image always fails ipa-server-upgrade → rollback → timer re-applies same bad image → reboot → fail → rollback → ... | Auto-update + rollback | **Critical** | None | **Major gap.** No circuit breaker. If the registry keeps serving a bad `:latest`, the appliance will reboot-loop on every timer tick. |
| D2 | **All replicas update simultaneously** — timer fires on same day/window for entire fleet, all reboot at once | Timer + fleet | **High** | RandomizedDelaySec=1800 in timer | 30-min jitter helps but doesn't prevent full-fleet simultaneous updates if window is narrow. No fleet-aware coordination. |
| D3 | **Replication gate causes permanent deferral** — legitimate network issue keeps replica "unhealthy", primary never updates | Gate logic | **Medium** | `--force` flag bypasses gate | Requires manual intervention. Admin must know to use `--force`. |
| D4 | **Resource exhaustion during upgrade** — ipa-server-upgrade + SELinux relabel + schema backup consume all disk/memory | Post-upgrade | **Medium** | Backup rotation not implemented | Backups accumulate in /var/lib/idm-image-mode/backups/ with no cleanup. |

**Recommendations:**
- **D1 (HIGH PRIORITY):** Add circuit breaker. Track consecutive failed-upgrade count in a stamp file. After N failures (default 2), disable auto-update and log CRITICAL. Require manual `idm-bootc-update --reset-breaker` to re-enable.
- **D2:** Document fleet rollout strategy. Consider staggered UPDATE_DAYS across replicas (primary=Sunday, replicas=Monday).
- **D4:** Add backup rotation — keep last 3, delete older.

### 2.6 Elevation of Privilege

| ID | Threat | Component | Severity | Current Mitigation | Gap |
|----|--------|-----------|----------|-------------------|-----|
| E1 | **Image-based privilege escalation** — malicious image adds SUID binaries, new services, or weakens SELinux policy | TB1: Image content | **Critical** | SELinux audit hooks detect policy changes. Post-upgrade validation. | No image content diffing. SELinux hooks catch policy drift but not new binaries. |
| E2 | **PRE_UPDATE_HOOK code execution** — attacker modifies update-policy.conf to point PRE_UPDATE_HOOK at malicious script | TB2: Config | **High** | Hook must be executable, runs as root | Same root-access prerequisite as T2. Config tampering enables arbitrary code execution as root before every update attempt. |
| E3 | **Post-upgrade hook escalation** — hook in post-upgrade.d/ runs as root with full IPA context | TB4: Hooks | **Low** | /usr immutable on bootc | Strong mitigation. Only accessible via new image build. |

**Recommendations:**
- **E1:** Extend SELinux audit to also check for new SUID/SGID binaries post-upgrade. `find / -perm /6000 -newer $STAMP` after boot.
- **E2:** Validate PRE_UPDATE_HOOK path is under /usr (immutable on bootc) or a known safe location. Reject paths under /var or /tmp.

## 3. Risk Summary

| Priority | Threat | Risk | Mitigation |
|----------|--------|------|------------|
| **P0** | D1: Reboot loop | Critical DoS | Circuit breaker (consecutive failure count) |
| **P0** | S1/T1/E1: Unsigned images | Critical supply chain | **IMPLEMENTED** — containers-policy.json + Konflux cosign key |
| **P1** | T3: Rollback weaponization | High integrity | Rollback limit + alert |
| **P1** | T2/E2: Policy config tampering | High EoP | Config integrity check, restrict hook paths |
| **P1** | R2: Silent rollback | Medium repudiation | POST_ROLLBACK_HOOK notification |
| **P2** | D2: Fleet-wide simultaneous reboot | High availability | Staggered UPDATE_DAYS documentation |
| **P2** | D4: Backup accumulation | Medium DoS | Backup rotation (keep 3) |
| **P2** | R1: Local-only logs | Medium repudiation | Remote log forwarding option |

## 4. Recommended Implementation Order

### Phase 1 — Must-have before production recommendation
1. **Circuit breaker** (D1) — 30 lines in idm-bootc-update.sh
2. **Backup rotation** (D4) — 10 lines
3. **POST_ROLLBACK_HOOK** (R2) — 15 lines in idm-post-upgrade.sh
4. **Restrict PRE_UPDATE_HOOK path** (E2) — 5 lines

### Phase 2 — High-value hardening
5. ~~**cosign image verification** (S1/T1)~~ — **DONE** (containers-policy.json, Konflux signing key, VERIFY_SIGNATURES knob)
6. **Rollback limit** (T3) — track rollback count, refuse after 2
7. **SUID/SGID audit** (E1) — post-upgrade hook addition

### Phase 3 — Fleet readiness
8. **Config integrity hash** (T2)
9. **Remote log forwarding** (R1) — Satellite/Insights integration
10. **Fleet rollout documentation** (D2)

## 5. What We Already Got Right

- **ostree immutable /usr** — shuts down T4 and E3 entirely. Hooks can't be injected without a new image.
- **Replication gate** — prevents updates that would take down the last healthy server (D3 mitigated).
- **Persistent journald** — R1 partially addressed; logs survive reboots.
- **SELinux audit hooks** — detect policy drift across image transitions (E1 partial).
- **Maintenance window + day-of-week** — D2 partially addressed via stagger-capable config.
- **`--force` escape hatch** — D3 manual override exists.
- **Auto-rollback** — reduces blast radius of bad images (but introduces T3).
