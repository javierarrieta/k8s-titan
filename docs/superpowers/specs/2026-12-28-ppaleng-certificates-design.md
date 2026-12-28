# Design: PrincipalEng certificates on titan

Date: 2026-12-28
Status: draft for operator review

## 1. Purpose and scope

Issue certificates for the three PrincipalEng DNS zones managed in
`../ppaleng-dns-tf` with cert-manager on titan. The zones are:

- `principaleng.eu`
- `yourprincipaleng.eu`
- `yourprincipaleng.com`

Each certificate covers its zone apex and its wildcard. DNS-01 uses a separate
OVH application credential belonging to the second OVH account that hosts these
zones. The existing titan OVH credential and certificates are not changed.

The domain inventory was read from the sibling repository's cached `origin/main`
at commit `9713e01`. This change does not modify that repository or its DNS
records.

## 2. Decisions

### D1 — separate issuer and credential boundary

Add two ClusterIssuers through the existing OVH webhook chart:

- `le-prod-ppaleng` for the Let's Encrypt production ACME endpoint.
- `le-staging-ppaleng` for the Let's Encrypt staging ACME endpoint.

Both use `ovh-eu`, `cnameStrategy: None`, application authentication, and the
existing ACME email `javier@techdelivery.es`. Both read the new Secret
`ppaleng-ovh-domain-secrets` in namespace `cert-manager`. The existing
`le-prod-titan` and `le-staging-titan` issuers continue to use
`ovh-domain-secrets` and remain untouched.

The webhook chart derives its Secret-reader RBAC from the issuer references, so
the new Secret reference must be present in the HelmRelease values.

### D2 — three Certificates, one per zone

Create three Certificate objects in namespace `certificates`. Each uses
`le-prod-ppaleng` and has the apex as `commonName` and both the apex and wildcard
in `dnsNames`:

| Certificate | DNS names | Resulting Secret |
| --- | --- | --- |
| `principaleng-eu` | `principaleng.eu`, `*.principaleng.eu` | `principaleng-eu-tls` |
| `yourprincipaleng-eu` | `yourprincipaleng.eu`, `*.yourprincipaleng.eu` | `yourprincipaleng-eu-tls` |
| `yourprincipaleng-com` | `yourprincipaleng.com`, `*.yourprincipaleng.com` | `yourprincipaleng-com-tls` |

Separate Certificates keep renewal and TLS Secret distribution independent for
each zone. A single six-SAN Certificate was considered but rejected because it
couples renewal and distribution across all three zones.

### D3 — no consumer wiring in this change

There are no PrincipalEng Ingresses or other consumers in this repository. This
change therefore adds no namespace, stage, Ingress, or Reflector annotations.
The certificate Secrets remain in namespace `certificates`.

When a consumer is later added, its namespace must be added to both
`reflection-allowed-namespaces` and `reflection-auto-namespaces` on the relevant
Certificate, and the consumer must reference the resulting Secret. Hand-copying
TLS Secrets is not an alternative.

## 3. OVH credential handling

The new credential belongs only to the second OVH account. It must not reuse or
modify `ovh-domain-secrets`.

The webhook 0.9.20 implementation needs these operations for each zone:

- read `/domain/zone/<zone>/status`;
- list and read `/domain/zone/<zone>/record` entries;
- create `/domain/zone/<zone>/record` entries;
- delete `/domain/zone/<zone>/record/<id>` entries; and
- POST `/domain/zone/<zone>/refresh`.

The corresponding OVH application-token grants are GET, POST, and DELETE scoped
to the three zone paths. `PUT` is not used by the pinned webhook. The optional
`GET /domain/zone` grant is not needed with the pinned DNS-only zone resolution.
Credentials must be scoped to these zones rather than account-wide
`/domain/zone/*`.

The three values are `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, and
`OVH_CONSUMER_KEY`. They are supplied by the operator through hidden local
input and encrypted with SOPS. The git-ignored staging file
`apply/10-secrets/.staging.ppaleng-ovh.yaml` is moved only after encryption; it
is never decrypted, printed, or committed in plaintext. No credential or
concrete public IPv4 address may be added to the repository.

Credential validity and actual DNS-01 issuance are not proven by the encrypted
file or by offline rendering. They require the live checks below.

## 4. Files changed

| File | Change |
| --- | --- |
| `apply/20-infra/cert-manager/ovh-webhook.yaml` | Add the production and staging PrincipalEng issuers and their Secret references. |
| `apply/10-secrets/ppaleng-ovh-domain-secrets.yaml` | Move the encrypted staging file to this final name. |
| `apply/10-secrets/kustomization.yaml` | List the new Secret explicitly. |
| `apply/40-certificates/ppaleng.yaml` | Add the three Certificate objects. |
| `apply/40-certificates/kustomization.yaml` | List the new certificate file explicitly. |

No new Flux stage or namespace is introduced. The existing `secrets` → `infra`
→ `certificates` stage ordering is sufficient.

## 5. Validation and acceptance

Before implementation is considered complete:

- The kustomize build includes the new Secret and all three Certificates.
- `make check-ci` passes.
- `make chart-values-check` passes against the pinned webhook chart; if a
  missing tool requires `nix-shell`, ask the operator before using it.
- `make validate` or the full local `make check` is run when the operator's age
  key is available; no private key is placed in CI.
- The staged diff contains no plaintext credential or concrete public IPv4.

After separate operator approval to reconcile the live cluster:

- Confirm the `secrets`, `infra`, and `certificates` Flux Kustomizations
  reconcile successfully.
- Confirm both new ClusterIssuers are Ready and the webhook can read the new
  Secret.
- Test with `le-staging-ppaleng` before relying on production issuance.
- Confirm each Certificate becomes Ready and each expected Secret exists in
  namespace `certificates`.
- Record the actual DNS-01 result; a green HelmRelease or an offline build is
  not evidence that issuance succeeded.

No live apply, push, merge, DNS change, or production certificate issuance is
authorized by this specification.
