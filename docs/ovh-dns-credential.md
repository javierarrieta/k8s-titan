# Issuing titan's OVH DNS credentials

`apply/20-infra/cert-manager/ovh-webhook.yaml` reads two Secrets in namespace
`cert-manager`: `ovh-domain-secrets` for `le-prod-titan` and `le-staging-titan`,
and `ppaleng-ovh-domain-secrets` for `le-prod-ppaleng` and `le-staging-ppaleng`.
Both carry the same three keys — `OVH_APPLICATION_KEY`,
`OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY`. This page is how each Secret gets
its content, and it is also the rotation procedure.

Each credential is **titan's own**, not the one `k8s-techdelivery` uses and not
the sibling `ppaleng-dns-tf` Terraform credential. That was a deliberate choice:
a public-internet cluster sharing a DNS-write credential with the home cluster
means either one's compromise edits both zones.

## 1. Create the API application

In the [OVHcloud API console](https://api.ovh.com/console/), log in with the account
that hosts the `arrieta.eu` zone, then open the
[application creation page](https://api.ovh.com/createToken/index.cgi?GET=/domain/zone/arrieta.eu/*&POST=/domain/zone/arrieta.eu/*&DELETE=/domain/zone/arrieta.eu/*)
pre-filled for this zone.

| field | value |
|---|---|
| Application name | `k8s-titan-cert-manager` |
| Description | DNS-01 challenge records for titan.arrieta.eu |
| Validity | as short as your patience for rotating allows — see the note on the issued credential below |
| Rights | `GET`, `POST`, `DELETE` on `/domain/zone/arrieta.eu/*` — this zone only |
| Restrict IPs | titan's public egress IPv4 |

The pinned webhook 0.9.20 source (`src/ovh.go` at tag `0.9.20` in
`aureq/cert-manager-webhook-ovh`) uses `GET` on `/domain/zone/<zone>/status`,
`/record`, and `/record/<id>`; `POST` on `/record` and `/refresh`; and `DELETE`
on `/record/<id>`. It does not call `PUT` or `GET /domain/zone`. Scope the three
verbs to the zone rather than `/domain/zone/*`: an account-wide DNS-write
credential sitting in a public-internet cluster can rewrite **every** zone you
own, so a leaked key secret stops being a titan incident and becomes a
domain-loss incident.

Two honest caveats on the narrow scope:

- The webhook probes zone-status endpoints as well as `/record`, so test a narrowed
  credential against **`le-staging-titan`** before trusting production. A credential
  that passes staging is proven; one that fails only at production is a rate-limit
  problem you created for yourself.
- IP-pinning to titan's egress assumes that address is stable. If titan's egress moves,
  certificate renewal fails silently until the 10-minute reconcile starts erroring —
  which is a louder failure than an unpinned key, but still a outage for renewals.

**The credential currently in `apply/10-secrets` predates this page.** It was issued
with account-wide `/domain/zone/*` rights, the four-verb set including the unused
`PUT`, unlimited validity, and no IP restriction, because that is what the first
version of this document asked for. It works. It is also the widest-blast-radius
shape available, so treat it as a rotation candidate: issue a zone-scoped,
IP-pinned application per the table, prove it on `le-staging-titan`, cut over, then
delete the old one.

You get `ApplicationKey` and `ApplicationSecret` immediately and a `ConsumerKey`; if the
page hands you a validation URL, open it and accept, or the consumer key will not
authenticate.

## 2. Encrypt it into the repo

Run this yourself. The values should not pass through a chat, a shell history entry, or a
commit message.

sops reads age identities from `~/.config/sops/age/keys.txt` and does not scan the
directory, so if your `titan-k8s` key is at `~/.config/sops/age/titan-k8s-key.txt`,
export `SOPS_AGE_KEY_FILE` to point at it before encrypting or validating — otherwise
`make validate` reports a bare `FAILED:` on a secret that is fine.

### The way that works

sops picks its recipients by matching the **file's own path** against `path_regex` in
`.sops.yaml`. That has a consequence worth knowing before you try to be clever: you
cannot write the plaintext somewhere else and encrypt it into place.

```bash
$ sops --encrypt /tmp/ovh-plain.XXXXXX > apply/10-secrets/ovh-domain-secrets.yaml
error loading config: no matching creation rules found
```

`/tmp/...` matches no creation rule, so sops refuses — which is the good outcome. The
bad outcome would be a rule that matched and named the wrong key group.

So the plaintext has to live at a path under `apply/10-secrets/`. Give it a name git
ignores, encrypt it there, and move it:

```bash
cd ~/k8s-titan
umask 077
mkdir -p apply/10-secrets
stage=apply/10-secrets/.staging.ovh.yaml     # git-ignored, matches path_regex
cat > "$stage" <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: ovh-domain-secrets
  namespace: cert-manager
type: Opaque
stringData:
  OVH_APPLICATION_KEY: <paste>
  OVH_APPLICATION_SECRET: <paste>
  OVH_CONSUMER_KEY: <paste>
EOF
sops --encrypt --in-place "$stage" && mv "$stage" apply/10-secrets/ovh-domain-secrets.yaml
```

One `&&` chain, so the plaintext sits in the tree for milliseconds and under a name
`git add -A` cannot stage. Encrypting in place at the final path also works — it is
what was done for the first issuance — it just leaves a wider window in which a
well-timed `git add -A` publishes the triple to a public repo.

`stringData` rather than base64 `data` because `encrypted_regex` in `.sops.yaml` only
encrypts `data`/`stringData` — the plaintext never leaves the file, and the encrypted
result keeps `metadata` readable for review.

Then prove it:

```bash
make validate      # OK: apply/10-secrets/ovh-domain-secrets.yaml
make leak-check    # staged diff must carry no credential shape
```

And check the recipients, because a secret encrypted to the wrong key group decrypts
fine on your laptop and fails in the cluster:

```bash
grep -oE 'age1[a-z0-9]{12}' apply/10-secrets/ovh-domain-secrets.yaml | sort -u
grep -oE 'age1[a-z0-9]{12}' .sops.yaml | sort -u    # must print the same five
```

## 3. Confirm it works in the cluster

```bash
kubectl -n cert-manager get clusterissuer le-prod-titan -o jsonpath='{.status.conditions[*]}'
```

A `Ready=True` condition on both `le-prod-titan` and `le-staging-titan` means the
credential was accepted and the webhook answered the ACME server's probe. A `False`
carrying a 403 means the consumer key was never validated or the rights are missing;
`Unhealthy` naming the webhook means the API service is not reachable yet, which is an
install-order problem rather than a credential one.

## PrincipalEng credential (second OVH account)

`apply/10-secrets/ppaleng-ovh-domain-secrets.yaml` is the credential for the
PrincipalEng zones (`principaleng.eu`, `yourprincipaleng.eu`, and
`yourprincipaleng.com`) hosted on the second OVH account. It is a newly minted
OVH application for titan's cert-manager; it is not the existing
`ppaleng-ovh-domain-secrets` Terraform apply credential in k8s-casa's
`flux-system` used by the sibling `ppaleng-dns-tf` repository. Do not copy or
rotate that sibling credential.

The operator confirmed `ovh-eu` as the second account's endpoint during the PR
#415 review; both issuers already use that value. The operator also confirmed
that the token is restricted to titan's egress IP and has rights limited to the
three zones. The IP address and credential values are intentionally not recorded.

Create the application in the second account's OVH console with:

| field | value |
|---|---|
| Application name | `k8s-titan-cert-manager-ppaleng` |
| Description | DNS-01 challenge records for PrincipalEng zones on titan |
| Validity | unlimited — accepted operator exception; finite validity over 30 days is unavailable |
| Rights | `GET`, `POST`, `DELETE` on `/domain/zone/principaleng.eu/*`, `/domain/zone/yourprincipaleng.eu/*`, and `/domain/zone/yourprincipaleng.com/*` — these zones only |
| Restrict IPs | titan's public egress IPv4 |

The pinned webhook 0.9.20 source cited in §1 does not use `PUT` or
`GET /domain/zone`. The table records the operator-confirmed settings and the
accepted validity exception. The operator reported that a finite validity longer
than 30 days is unavailable; unlimited is the only option above that bound. The
staging DNS-01 proof remains a separate prerequisite. Do not record the concrete
IP address or credential values here.

Encrypt it with the same staging flow as §2, using the distinct staging file and
Secret identity:

```bash
stage=apply/10-secrets/.staging.ppaleng-ovh.yaml
# Secret metadata.name: ppaleng-ovh-domain-secrets
# Secret metadata.namespace: cert-manager
# stringData keys: OVH_APPLICATION_KEY, OVH_APPLICATION_SECRET, OVH_CONSUMER_KEY
sops --encrypt --in-place "$stage" && mv "$stage" apply/10-secrets/ppaleng-ovh-domain-secrets.yaml
```

Then list `ppaleng-ovh-domain-secrets.yaml` in
`apply/10-secrets/kustomization.yaml` so Flux applies it.

The single webhook release and pod can technically read both OVH Secrets; the
boundary between the two accounts is at the issuer and rotation layer, not pod
runtime isolation. Prove a narrowed credential with the committed staging
Certificates before the production Certificate follow-up; no staging result is
recorded yet.

## Rotating

Re-issue (step 1), re-encrypt (step 2), then `git push` — Flux reconciles `secrets` every
10 minutes and cert-manager picks the new value up on its next challenge. Delete the old
application in the OVH console once the new one has issued a certificate successfully.
The same steps apply to the PrincipalEng credential in the second OVH account, using
its own Secret and application.
