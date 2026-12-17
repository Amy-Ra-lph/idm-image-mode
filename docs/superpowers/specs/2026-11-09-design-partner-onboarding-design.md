# Design Partner Onboarding — Arbiter Hub PoC with PQC

## Intent

A design partner (customer) wants to evaluate the full Arbiter Hub stack
in their own data center. They need a self-contained onboarding package
that lets a senior sysadmin deploy, configure, and begin enrolling mixed
workloads without depending on Red Hat lab infrastructure.

The partner wants both IAM (identity/auth) and attestation (runtime trust),
with post-quantum cryptography readiness. They have existing CI/CD (GitHub
flow) and ITSM (ServiceNow) tooling they want to integrate.

**Why now:** Arbiter Hub Phase 1-3 is complete with 9 enrolled workloads
in our lab. RHCS has shipped ML-DSA support, enabling a full PQ cert chain
for the first time. The RHCS→akamu ML-DSA subordinate CA flow is tested
and documented. All Hub APIs (workload CRUD, state queries, cosign
signing) are functional. EDA controller emits OCSF events. The partner
has accepted Fedora 44 bootc for evaluation. The partner represents the
first external validation of the architecture.

## Goals

1. Partner can deploy a working 3-node cluster (IPA + Hub + Agent) in
   under 4 hours with the onboarding guide
2. Partner can enroll at least one workload of each type (container, VM,
   bare metal) within the first day
3. PQC is configured end-to-end: RHCS root (ML-DSA) → akamu subordinate
   (ML-DSA-65) → end-entity PQ certs, with kuipa credential lifecycle
4. Partner understands how to wire Hub into their GitHub Actions and
   ServiceNow workflows
5. Known gaps and prototype-vs-production boundaries are clearly documented

## Non-Goals

- Production hardening (HA, backup/restore, disaster recovery)
- Multi-site federation (single-site PoC only)
- Automated VMware deployment (we provide images, they handle VMware)
- Building their CI/CD pipelines or ServiceNow workflows for them
- Replacing their existing CA hierarchy — RHCS integrates alongside it

## Anti-Goals (failure even if it technically works)

- Partner needs Red Hat engineer on call to keep it running
- Partner can deploy but can't onboard their own workloads without help
- PQC is a checkbox rather than a demonstrable capability they can show
  their security team
- Integration section is API reference with no workflow context

## Constraints

- **Environment:** Partner's own data center, VMs (KVM or VMware) or bare
  metal. We provide KVM/bare-metal paths; VMware is their conversion.
- **CA:** Partner uses RHCS for root CA. akamu chains to their RHCS as
  subordinate. RHCS latest ships ML-DSA — full PQ chain available.
- **Network:** Assumed flat or routed network between nodes. No assumption
  of internet access (air-gapped friendly for core deployment; GitHub/ACME
  integrations need outbound if used).
- **OS:** Fedora 44 bootc (partner accepted for evaluation).
- **Auth:** All inter-node auth via SPNEGO (Kerberos). No shared secrets
  between nodes. ahdapa provides OAuth2/OIDC for human/API access.
- **kuipa build dependency:** Rust 1.89+ required, build from source. No
  pre-built packages yet. Partner needs Rust toolchain on one build host.

## Architecture

### Node Roles

```
 ┌─────────────────────────────────────────────────────────────────┐
 │                     Design Partner Site                         │
 │                                                                 │
 │  ┌──────────────┐   ┌──────────────┐   ┌──────────────────┐    │
 │  │  IPA Primary  │   │  Arbiter Hub │   │  Agent Node(s)   │    │
 │  │              │   │              │   │                  │    │
 │  │  FreeIPA     │   │  Hub API     │   │  arbiter-agent   │    │
 │  │  ahdapa OIDC │   │  Hub MCP     │   │  keylime_agent   │    │
 │  │  akamu CA    │◄──│  Hub UI      │──►│  IPA client      │    │
 │  │  kuipa       │   │  Keylime     │   │  kuipa           │    │
 │  │  RHCS sub-CA │   │  Trustee     │   │  workloads...    │    │
 │  └──────────────┘   │  cosign      │   └──────────────────┘    │
 │         ▲           │  Rekor       │            ▲               │
 │         │           └──────────────┘            │               │
 │         │                  │                    │               │
 │  ┌──────┴──────────────────┴────────────────────┴──────┐       │
 │  │              Kerberos / SPNEGO / DNS                 │       │
 │  └─────────────────────────────────────────────────────┘       │
 │                                                                 │
 │  ┌──────────────┐                                               │
 │  │  RHCS Root   │  (existing or new — ML-DSA enabled)           │
 │  │  CA Server   │                                               │
 │  └──────────────┘                                               │
 └─────────────────────────────────────────────────────────────────┘
```

**Node 1 — IPA Primary** (8 GB RAM, 2 vCPU, 40 GB disk)
- FreeIPA server with DNS
- ahdapa OAuth2/OIDC provider (Unix socket, proxied via httpd)
- akamu ACME CA (ML-DSA-65, subordinate to RHCS root)
- kuipa PQ credential lifecycle
- LDAP, Kerberos KDC, Dogtag sub-CA

**Node 2 — Arbiter Hub** (4 GB RAM, 2 vCPU, 20 GB disk)
- Hub API (port 8400) — enrollment, signing, policy, state machine
- Hub MCP (port 8401) — read-only agent/AI query interface
- Hub UI (port 8402) — web dashboard
- Attestation backends: Keylime verifier, Trustee KBS, cosign, Rekor
- EDA controller (port 5001) — event-driven automation
- IPA-enrolled, SPNEGO auth to IPA

**Node 3+ — Agent Nodes** (2 GB RAM, 1 vCPU, 20 GB disk each)
- arbiter-agent (reports to Hub)
- keylime_agent (TPM/IMA attestation)
- IPA client (Kerberos identity)
- kuipa (PQ credential enrollment)
- Workloads: user's containers, services, applications

**Node 0 (existing) — RHCS Root CA**
- Partner's existing RHCS instance, or new standalone for PoC
- ML-DSA enabled (latest RHCS release)
- Issues subordinate CA cert to akamu on Node 1

### Authentication Flow

```
Agent → SPNEGO (Kerberos keytab) → Hub API → verify via IPA KDC
Human → ahdapa (OIDC/PKCE) → Hub UI → JWT bearer to API
CI/CD → ahdapa (client_credentials) → Hub API → service token
```

### PQC Certificate Chain

```
RHCS Root CA (ML-DSA)
  └─► akamu subordinate CA (ML-DSA-65)
        └─► End-entity certs (ML-DSA-65)
              ├── Node TLS certificates
              ├── Workload identity certs
              └── Code signing certs (cosign)

kuipa PQ Credential Lifecycle:
  ├── Sealed keytabs (ML-KEM-768 wrapping)
  ├── PQ enrollment (5 methods: OTP, password, TGT, blind voucher, offline)
  ├── Key rotation with transparency logging
  └── N-of-M recovery shards
```

## Deliverables

### 1. Onboarding Guide (GDoc, RH Only → Partners when ready)

Sections:
- **Prerequisites** — hardware, network, DNS, RHCS root CA with ML-DSA
- **Quickstart** — deploy 3 nodes in order (IPA → Hub → Agent)
- **PQC Configuration** — RHCS→akamu chain, kuipa enrollment, hybrid TLS
- **Workload Onboarding** — per-type guides (see below)
- **Integration Patterns** — GitHub Actions, ServiceNow (see below)
- **Verification** — test matrix (11-point OAuth2 check, attestation
  state transitions, PQ cert validation)
- **Known Gaps** — prototype boundaries, upstream blockers
- **Troubleshooting** — common failure modes and fixes

### 2. Deploy Script (`deploy.sh` + `site.env`)

Single entry point. Partner fills out `site.env` with their site-specific
values (domain, IPs, RHCS CA URL, passwords). Script handles:

```bash
# site.env — partner fills this out
SITE_DOMAIN=example.corp
SITE_REALM=EXAMPLE.CORP
IPA_HOSTNAME=ipa.example.corp
HUB_HOSTNAME=hub.example.corp
AGENT_HOSTNAMES="agent1.example.corp agent2.example.corp"
RHCS_CA_URL=https://ca.example.corp:8443
RHCS_CA_CERT=/etc/pki/ca-trust/source/anchors/rhcs-root.pem
ADMIN_PASSWORD=<set-by-partner>
DS_PASSWORD=<set-by-partner>
DNS_FORWARDER=10.0.0.1

# PQC options
PQC_ENABLED=yes
PQC_ALGORITHM=ML-DSA-65
PQC_KEM=ML-KEM-768
KUIPA_ENROLL=yes

# Deployment target
DEPLOY_TARGET=kvm    # kvm | bare-metal | image-only
```

Deployment paths:
- **KVM:** `deploy.sh --target=kvm` — downloads qcow2 from Quay, runs
  `virt-install` with cloud-init user-data generated from `site.env`
- **Bare metal:** `deploy.sh --target=bare-metal` — generates kickstart
  with embedded `site.env`, partner boots from ISO
- **Image-only:** `deploy.sh --target=image-only` — generates cloud-init
  user-data and config files only; partner handles provisioning (VMware,
  OpenStack, etc.)

### 3. Workload Onboarding Playbooks

Per workload type, each enrolls with both IPA (identity) and Hub
(attestation):

**Container workloads:**
```
1. ipa service-add container/<name>@REALM
2. kuipa enroll --method=otp --service=container/<name>
3. arbiter-agent enroll --workload-type=container \
     --image=registry/image:tag --cosign-verify
4. Hub state: Registered → Attesting → Healthy
```

**VM workloads:**
```
1. ipa-client-install on VM (auto-enrollment via DNS/Kerberos)
2. keylime_agent start (TPM attestation)
3. arbiter-agent enroll --workload-type=vm --keylime-verify
4. kuipa enroll --method=tgt (uses existing Kerberos TGT)
```

**Bare metal workloads:**
```
1. ipa-client-install (Kerberos join)
2. keylime_agent + IMA policy
3. arbiter-agent enroll --workload-type=bare-metal \
     --keylime-verify --ima-policy=/etc/ima/ima-policy
4. kuipa enroll --method=otp
```

**Edge devices:**
```
1. ipa-client-install --force-join (intermittent connectivity)
2. arbiter-agent enroll --workload-type=edge --offline-capable
3. kuipa enroll --method=offline (pre-provisioned credential bundle)
4. Sealed keytab for offline operation (kuipa protect)
```

### 4. Integration Patterns

#### GitHub Flow (Actions + Branch Protection)

```yaml
# .github/workflows/attest-and-deploy.yml
name: Build, Sign, Deploy with Arbiter Hub

on:
  push:
    branches: [main]
  pull_request:

jobs:
  build-and-sign:
    runs-on: self-hosted  # runner in partner's network
    steps:
      - uses: actions/checkout@v4

      - name: Build container image
        run: podman build -t $IMAGE .

      - name: Get service token from ahdapa
        run: |
          TOKEN=$(curl -sk -u "$CLIENT_ID:$CLIENT_SECRET" \
            -X POST "https://$IPA_HOST/idp/token" \
            -d "grant_type=client_credentials&scope=openid" \
            | jq -r .access_token)
          echo "ARBITER_TOKEN=$TOKEN" >> $GITHUB_ENV

      - name: Sign with cosign via Hub
        run: |
          cosign sign --key arbiter-hub://$HUB_HOST:8400/signing/key \
            --token $ARBITER_TOKEN $IMAGE

      - name: Register workload with Hub
        run: |
          curl -sk -H "Authorization: Bearer $ARBITER_TOKEN" \
            -X POST "https://$HUB_HOST:8400/api/v1/workloads" \
            -d '{"name":"$IMAGE","type":"container","cosign_verified":true}'

  deploy:
    needs: build-and-sign
    runs-on: self-hosted
    steps:
      - name: Verify attestation state before deploy
        run: |
          STATE=$(curl -sk -H "Authorization: Bearer $ARBITER_TOKEN" \
            "https://$HUB_HOST:8400/api/v1/workloads/$WORKLOAD_ID/state" \
            | jq -r .state)
          if [ "$STATE" != "ATTESTED" ] && [ "$STATE" != "HEALTHY" ]; then
            echo "Workload not in trusted state: $STATE"
            exit 1
          fi

      - name: Deploy
        run: podman pull $IMAGE && podman run -d $IMAGE
```

**Branch protection rule:** Require "Verify attestation state" check to
pass before merge to main.

#### ServiceNow Integration

**Catalog Item: "Onboard Workload to Arbiter Hub"**
- Request fields: workload name, type (container/VM/bare-metal/edge),
  owner, criticality, attestation requirements
- Approval: security team reviews, approves
- Fulfillment: automation calls Hub API to register workload, IPA to
  create service identity, kuipa to issue PQ credentials
- Completion: ticket updated with workload ID, enrollment status, cert
  serial numbers

**Incident Auto-Creation:**
```
Hub EDA event (OCSF v1.3) → webhook → ServiceNow Incident API
Trigger: workload state = SUSPECT or QUARANTINED or REVOKED
Priority: based on workload criticality from CMDB
Assignment: security operations team
Resolution: investigate → remediate → Hub API re-attest → auto-close
```

**Event flow:**
```
Hub EDA (port 5001)
  → OCSF security event
  → webhook to ServiceNow instance API
  → Incident created with:
      - CI from CMDB (matched by workload hostname/ID)
      - Category: Security / Attestation Failure
      - Description: state transition details
      - Related change: last change request for this workload
```

### 5. Known Gaps Document

| Gap | Impact | Workaround | Timeline |
|-----|--------|------------|----------|
| kuipa `protect` needs upstream ACIs | Sealed keytabs unavailable | Use kuipa `enroll` without sealing | Waiting on AB's ACI patch |
| kuipa build from source (Rust 1.89+) | Partner needs Rust toolchain | Provide build script + deps list | Pre-built RPMs when COPR ready |
| Existing IPA clients can't re-enroll with kuipa | Must be new enrollment | Fresh ipa-client-install | FreeIPA KEYTAB_GET fix pending |
| Hub nginx TLS (internal) | API traffic unencrypted hub-internal | Pods on same host, localhost only | GH Issue #5, M4 |
| http-01 ACME blocked in RFC1918 | Can't use ACME for internal certs | Use akamu CLI direct issuance | tkauth-01 support pending |
| cosign OIDC client not in ahdapa | cosign keyless signing needs manual setup | Register client in clients.toml | Automate in deploy.sh |

## Builder-Check Settled Items (my calls)

- **TPM on VMs:** Partner VMs may not have vTPM. Deploy script configures
  swtpm for evaluation. Prerequisites doc notes vTPM is preferred for
  production; swtpm is evaluation-only.
- **Air-gapped delivery:** `deploy.sh --offline` mode reads images from
  local paths instead of pulling from Quay. Provide a `bundle.sh` that
  creates a USB-ready tarball of all images + scripts.
- **Rekor:** Standalone instance on Hub node (air-gap rules out public
  Rekor). Transparency log is local to the PoC.
- **RHCS scope in deploy.sh:** Assume partner's RHCS already exists and
  is ML-DSA-enabled. Prerequisites section specifies exact RHCS version
  and profile requirements. deploy.sh only handles akamu subordinate CA
  CSR generation + submission to RHCS.

## What's Left to the Builder

- Shell script implementation of `deploy.sh` with the three deployment
  paths (KVM, bare-metal, image-only)
- Cloud-init user-data templates for each node role
- Ansible playbooks for post-deploy configuration (RHCS subordinate CA
  setup, Hub backend configuration, agent enrollment)
- GDoc formatting and structure of the onboarding guide
- ServiceNow webhook receiver example (Python/Node script that maps OCSF
  events to SNOW Incident API calls)
- Test matrix script that validates the deployment end-to-end
- Decision: whether to ship kuipa as source tarball or pre-built binary
  for the partner (builder's call based on partner's Rust toolchain
  availability)

## Branding (my call)

Using upstream project names (FreeIPA, ahdapa, Arbiter Hub, akamu, kuipa)
throughout since this is a PoC. Partner-facing doc will note the RH
product equivalents (FreeIPA → Red Hat IdM, RHCS → Red Hat Certificate
System) but code/config uses upstream names.
