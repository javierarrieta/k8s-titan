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
at commit `9713e01`. This change does not modify that repository or its
checked-in DNS definitions; live DNS-01 challenges are described in §5.

## 2. Decisions

### D1 — separate issuer and credential boundary

Add two ClusterIssuers through the existing OVH webhook chart:

- `le-prod-ppaleng` for the Let's Encrypt production ACME endpoint.
- `le-staging-ppaleng` for the Let's Encrypt staging ACME endpoint.

Both use `ovh-eu` (confirm the second account's endpoint per §5; if it is not
`ovh-eu`, change `ovhEndpointName` on both issuers before implementation),
`cnameStrategy: None`, application authentication, and the existing ACME email
`javier@techdelivery.es`. Both read the new Secret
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

The webhook 0.9.20 implementation is expected to need these operations for each
zone:

- read `/domain/zone/<zone>/status`;
- list and read `/domain/zone/<zone>/record` entries;
- create `/domain/zone/<zone>/record` entries;
- delete `/domain/zone/<zone>/record/<id>` entries; and
- POST `/domain/zone/<zone>/refresh`.

The corresponding OVH application-token grants are GET, POST, and DELETE scoped
to the three zone paths. `PUT` is not expected to be used by the pinned webhook.
The optional `GET /domain/zone` grant is not expected to be needed with the
pinned DNS-only zone resolution.
That narrowing from the four-verb set currently recorded in
`docs/ovh-dns-credential.md` is a claim about the pinned 0.9.20 webhook and must
be confirmed from its source before implementation. If source evidence is not
supplied, use the documented GET/PUT/POST/DELETE set and do not assert that PUT
or `GET /domain/zone` is unused. Credentials must be scoped to these three zones
rather than account-wide `/domain/zone/*`.

The new token must also be restricted to titan's public egress IPv4 and have a
finite validity per `docs/ovh-dns-credential.md`; if either control is omitted,
record the reason in `docs/ovh-dns-credential.md` before implementation.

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
| `apply/40-certificates/ppaleng.yaml` | Add the three Certificate objects. |
| `apply/40-certificates/kustomization.yaml` | List the new certificate file explicitly. |
| `docs/ovh-dns-credential.md` | Record the confirmed narrower 0.9.20 OVH verb set (or retain the documented four verbs if evidence is not supplied), plus the new ppaleng credential and rotation. |
| `docs/cert-manager-webhook-ovh.md` | Record the staging-proof outcome and the first end-to-end DNS-01 result in its existing "Not proven" section. |

No new Flux stage or namespace is introduced. The existing `secrets` → `infra`
→ `certificates` stage ordering provides object dependency ordering only, and
`certificates` is in turn depended on by `databases`, `apps`, and `tesla`; the
§5 live staging-proof gate is still required before production Certificates
reconcile.

## 5. Validation and acceptance

Before implementation is considered complete:

- The operator has supplied all three credential values through hidden local
  input per §3, and `apply/10-secrets/ppaleng-ovh-domain-secrets.yaml` exists as
  the SOPS-encrypted operator-authored file. Implementation stops until that
  file exists; no placeholder or plaintext Secret is committed.
- Confirm with the operator, or from `Secret/ppaleng-ovh-domain-secrets` in
  k8s-casa's `flux-system` (or the second OVH account console), which
  `OVH_ENDPOINT` the second account uses; the apply credential's value must be
  `ovh-eu` or both new issuers' `ovhEndpointName` values must be changed to
  match.
- `docs/ovh-dns-credential.md` records the confirmed OVH verb decision (the
  narrowed GET/POST/DELETE set with source evidence, or the retained
  GET/PUT/POST/DELETE set), the new ppaleng credential and its rotation, and any
  recorded reason for omitting IP restriction or finite validity.
- The kustomize build includes the new Secret and all three Certificates.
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

After separate operator approval to reconcile the live cluster:

- Before the revision carrying the new manifests becomes visible to Flux,
  suspend the `certificates` Kustomization so production Certificates do not
  issue before the staging proof. `flux` is not installed in these workspaces;
  use `kubectl -n flux-system patch kustomization certificates --type merge -p
  '{"spec":{"suspend":true}}'` (the same with `false` resumes). The
  `certificates` Kustomization also contains the four existing Certificates in
  `apply/40-certificates/` and is depended on by `databases`, `apps`, and
  `tesla`; while suspended, those existing Certificates stop reconciling and
  the dependent stages' reconcile chain is affected. Keep the suspended window
  limited to the staging probe and resume as soon as the probe and its staging
  Secret are deleted.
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
- Create an operator-run throwaway staging Certificate in namespace
  `certificates` using `le-staging-ppaleng`, with a name and `secretName`
  distinct from all three production Secrets. The probe must cover the apex and
  wildcard of all three zones, either as one multi-SAN Certificate or one probe
  per zone, so the zone-scoped permission is proven for every zone. Confirm each
  DNS-01 challenge succeeds and record each challenge result; then delete the
  probe Certificate and its staging Secret. The probe is live operator work, not
  committed, and is within this separately approved live-reconcile step.
- After the probe Certificate and its staging Secret are deleted, resume the
  `certificates` Kustomization (`kubectl -n flux-system patch kustomization
  certificates --type merge -p '{"spec":{"suspend":false}}'`, or `flux
  resume kustomization certificates` when the CLI is available), confirm it
  reconciles the three production Certificates successfully, and
  confirm each Certificate becomes Ready and each expected Secret exists in
  namespace `certificates`.
- Record the actual DNS-01 result in `docs/cert-manager-webhook-ovh.md`; a
  green HelmRelease or an offline build is not evidence that issuance
  succeeded.

No live apply, push, merge, DNS change, or production certificate issuance is
authorized by this specification without the separate operator approval named in
§5.
