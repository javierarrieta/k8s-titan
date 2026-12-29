# Design: PrincipalEng certificates on titan

Date: 2026-12-28
Status: draft for operator review

## 1. Purpose and scope

Prepare cert-manager for the three PrincipalEng DNS zones managed in
`../ppaleng-dns-tf` on titan. This change adds staging Certificates for the
proof in §5; production Certificate objects remain deferred until that proof.
The zones are:

- `principaleng.eu`
- `yourprincipaleng.eu`
- `yourprincipaleng.com`

Each certificate covers its zone apex and its wildcard. DNS-01 uses a separate
OVH application credential belonging to the second OVH account that hosts these
zones. The existing titan OVH credential and certificates are not changed.

The domain inventory was read from the sibling repository's cached `origin/main`
at commit `9713e01`. This change does not modify that repository or its
checked-in DNS definitions; live DNS-01 challenges are described in §5.

## 2. Decisions

### D1 — separate issuer and credential boundary

Add two ClusterIssuers through the existing OVH webhook chart:

- `le-prod-ppaleng` for the Let's Encrypt production ACME endpoint.
- `le-staging-ppaleng` for the Let's Encrypt staging ACME endpoint.

Both use `ovh-eu`, which the operator confirmed during the PR #415 review.
They use `cnameStrategy: None`, application authentication, and the existing
ACME email `javier@techdelivery.es`. Both read the new Secret
`ppaleng-ovh-domain-secrets` in namespace `cert-manager`. The existing
`le-prod-titan` and `le-staging-titan` issuers continue to use
`ovh-domain-secrets` and remain untouched.

The webhook chart derives its Secret-reader RBAC from the issuer references, so
the new Secret reference must be present in the HelmRelease values.

### D2 — staging Certificates now, production later

This change creates three Certificate objects in namespace `certificates`, each
using `le-staging-ppaleng`. Each covers its zone apex and wildcard. Distinct
staging Secret names keep the proof separate from production:

| Zone | Staging Certificate / Secret | Production Certificate / Secret |
| --- | --- | --- |
| `principaleng.eu` | `principaleng-eu-staging` / `principaleng-eu-staging-tls` | `principaleng-eu` / `principaleng-eu-tls` |
| `yourprincipaleng.eu` | `yourprincipaleng-eu-staging` / `yourprincipaleng-eu-staging-tls` | `yourprincipaleng-eu` / `yourprincipaleng-eu-tls` |
| `yourprincipaleng.com` | `yourprincipaleng-com-staging` / `yourprincipaleng-com-staging-tls` | `yourprincipaleng-com` / `yourprincipaleng-com-tls` |

After the §5 staging proof, the follow-up will replace the staging objects with
the production names above and use `le-prod-ppaleng`. Separate Certificates keep
renewal and TLS Secret distribution independent for each zone. A single six-SAN
Certificate was considered but rejected because it couples renewal and
distribution across all three zones.

### D3 — no consumer wiring in this change

There are no PrincipalEng Ingresses or other consumers in this repository. This
change therefore adds no namespace, stage, Ingress, Reflector annotations, or
production Certificate Secrets. The staging Secrets remain in namespace
`certificates` and are not distributed. Any future production Certificate
Secrets will remain there until consumer wiring is added.

When a consumer is later added, the relevant Certificate must carry the
enabling annotations
`reflector.v1.k8s.emberstack.com/reflection-allowed: "true"` and
`reflector.v1.k8s.emberstack.com/reflection-auto-enabled: "true"`, and its
namespace must be added to both
`reflector.v1.k8s.emberstack.com/reflection-allowed-namespaces` and
`reflector.v1.k8s.emberstack.com/reflection-auto-namespaces`; the consumer must
reference the resulting Secret. Hand-copying TLS Secrets is not an alternative.

## 3. OVH credential handling

The new credential belongs only to the second OVH account. It must not reuse or
modify `ovh-domain-secrets`. It is a newly minted OVH application and consumer
key created in the second OVH account for titan's cert-manager; it is not the
existing `ppaleng-ovh-domain-secrets` Terraform apply credential used by the
sibling `ppaleng-dns-tf` repository in k8s-casa's `flux-system` (same Secret
name in a different cluster). Do not copy or rotate that sibling credential for
this change: sharing it would couple the Terraform apply path to titan's
webhook.

The pinned 0.9.20 webhook needs these operations for each zone:

- read `/domain/zone/<zone>/status`;
- list and read `/domain/zone/<zone>/record` entries;
- create `/domain/zone/<zone>/record` entries;
- delete `/domain/zone/<zone>/record/<id>` entries; and
- POST `/domain/zone/<zone>/refresh`.

The required OVH application-token grants are GET, POST, and DELETE scoped
to the three zone paths; the encrypted Secret does not prove the token's actual
grants. `PUT` is not expected to be used by the pinned webhook. The optional
`GET /domain/zone` grant is not expected to be needed with the pinned DNS-only
zone resolution.
The pinned 0.9.20 source supports this narrowed DNS operation set: it uses
GET, POST, and DELETE for the zone/record paths and does not use PUT or a
zone-collection `GET /domain/zone`. The go-ovh client also makes an
unauthenticated `GET /auth/time`, which needs no credential grant. Credentials
must be scoped to these three zones rather than account-wide `/domain/zone/*`.

The operator confirmed titan egress IP restriction and rights limited to the
three zones. The operator reported that OVH does not permit a finite validity
longer than 30 days; unlimited is the only option above that bound. The operator
elected to keep unlimited validity as an accepted exception to the
finite-validity requirement. This exception is recorded in
`docs/ovh-dns-credential.md`. Do not add a concrete public IPv4 or credential
values to the repository.

The single shared webhook release and pod can technically read both OVH Secrets
(`ovh-domain-secrets` and `ppaleng-ovh-domain-secrets`), so the credential
boundary is at the issuer and rotation layer, not pod runtime isolation.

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
| `apply/10-secrets/ppaleng-ovh-domain-secrets.yaml` | The operator authors and encrypts the ppaleng OVH credential Secret per §3 and §5, staged and moved to this final name before implementation completes. |
| `apply/10-secrets/kustomization.yaml` | List the new Secret explicitly. |
| `apply/40-certificates/ppaleng-staging.yaml` | Add the three staging Certificate objects with distinct staging Secret names. |
| `apply/40-certificates/kustomization.yaml` | List the staging Certificate file explicitly. |
| `docs/ovh-dns-credential.md` | Record the source-confirmed 0.9.20 verb set, the new ppaleng credential and rotation, and the accepted unlimited-validity exception. |
| `docs/cert-manager-webhook-ovh.md` | Record the staging Certificate DNS-01 results after the approved live reconcile; keep production Certificates deferred until they pass. |

No new Flux stage or namespace is introduced. This change adds only staging
Certificates to `apply/40-certificates`; production Certificates remain deferred.
The production follow-up must complete §5's live staging-proof gate first.
Suspending the shared `certificates` Kustomization is not a substitute: it does
not pause cert-manager renewals and affects `databases`, `apps`, and `tesla`.

## 5. Validation and acceptance

### Checks for this change

- The operator has supplied all three credential values through hidden local
  input per §3, and `apply/10-secrets/ppaleng-ovh-domain-secrets.yaml` exists as
  the SOPS-encrypted operator-authored file. Implementation stops until that
  file exists; no placeholder or plaintext Secret is committed.
- The kustomize build includes the new Secret and all three staging Certificates,
  but no production Certificates; the follow-up must replace the staging objects
  with all three production Certificates.
- `make check-ci` passes.
- Rendering the pinned webhook chart shows both new ClusterIssuers and shows the
  rendered `secret-reader` Role's `resourceNames` includes both
  `ovh-domain-secrets` and `ppaleng-ovh-domain-secrets`.
  `make chart-values-check` proves only that the values render, not that the
  rendered RBAC is correct; see `docs/cert-manager-webhook-ovh.md`.
- `make chart-values-check` passes against the pinned webhook chart; if a
  missing tool requires `nix-shell`, ask the operator before using it.
- `make validate` or the full local `make check` is run when the operator's age
  key is available; no private key is placed in CI.
- The staged diff contains no plaintext credential or concrete public IPv4.

### Operator confirmations

- **Endpoint confirmed:** The operator confirmed `ovh-eu` for the second account
  during the PR #415 review. Both issuers already use that value; no endpoint
  change is required. Do not use the sibling Terraform credential as evidence.
- **Token restrictions and validity exception confirmed:** The operator
  confirmed titan egress IP restriction and rights limited to the three zones.
  The operator reported that finite validity longer than 30 days is unavailable
  and elected to keep unlimited validity as an accepted exception. The exception
  is recorded in `docs/ovh-dns-credential.md`.

### Live staging proof and production follow-up

After separate operator approval to reconcile the live cluster:

- Reconcile `secrets`, `infra`, and `certificates` so the new Secret, both
  PrincipalEng ClusterIssuers, and the three staging Certificates are applied.
  Do not suspend the shared `certificates` Kustomization: it contains existing
  Certificates and is depended on by `databases`, `apps`, and `tesla`, and Flux
  suspension does not stop cert-manager renewals.
- Confirm the `secrets` and `infra` Flux Kustomizations reconcile successfully,
  both new ClusterIssuers are Ready, and the webhook can read the new Secret.
  In the live cluster, use an admin context (the read-only `k8s-reader` identity
  has no `impersonate` verb) to inspect the `secret-reader` Role's
  `resourceNames`; that inspection is the authoritative proof that the role
  permits `ppaleng-ovh-domain-secrets` in `cert-manager`. As a secondary signal
  only, `kubectl auth can-i get secrets/ppaleng-ovh-domain-secrets -n
  cert-manager --as=system:serviceaccount:cert-manager:cert-manager-webhook-ovh`
  should report yes; `auth can-i` has been recorded as unreliable on this
  cluster in `docs/pv-restore-drill.md`.
- Confirm that each of the three staging Certificates covers its zone apex and
  wildcard and that every DNS-01 challenge succeeds. Record each challenge
  result in `docs/cert-manager-webhook-ovh.md`; a green HelmRelease or an
  offline build is not evidence that issuance succeeded. Keep the staging
  Certificates and Secrets while the results are reviewed.
- After the staging results are recorded and accepted, the production follow-up
  will replace the three staging objects with the production names above, use
  `le-prod-ppaleng`, reconcile `certificates`, and confirm each production
  Certificate becomes Ready and each expected production Secret exists in
  namespace `certificates`. Any cleanup of staging Secrets requires separate
  approval.

No live apply, push, merge, DNS change, or production certificate issuance is
authorized by this specification without the separate operator approval named in
§5.
