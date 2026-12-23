# Cosign Verification Keys

This directory holds public keys and trust roots for container image
signature verification via `/etc/containers/policy.json`.

## Files

- `cosign.pub` — Konflux pipeline signing key (fetch from your
  Konflux tenant or Red Hat's TUF root). Not committed — place it
  here before building the production image.

## How to obtain the Konflux signing key

```bash
# From Konflux tenant (replace TENANT with yours):
cosign public-key --key k8s://tekton-chains/signing-secrets > config/cosign/cosign.pub

# Or from Red Hat's TUF root for RHEL production images:
# See https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/
```

## Dev/test images

Dev images built outside Konflux (GitHub Actions, local podman build)
are not signed. The policy.json uses `insecureAcceptAnything` as the
default transport policy so unsigned dev images still work. Only the
Konflux registry path enforces signatures.
