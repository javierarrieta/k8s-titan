# AGENTS.md — k8s-titan

Flux CD GitOps tree for a single-node k3s cluster. Read the spec in
`docs/superpowers/specs/` before changing structure; it records why each choice was
made and what was deliberately left out.

## Layout

    apply/00-bootstrap/     namespaces + the stage Kustomizations + Flux itself
    apply/10-secrets/       SOPS-encrypted Secrets (decrypted by kustomize-controller)
    apply/20-infra/         cert-manager + OVH DNS-01 webhook + Reflector + Reloader + the
                            CloudNativePG operator + the read-only agent identity + the
                            Flux-managed Traefik + promtail and kube-state-metrics + the
                            `local-path-retain` StorageClass
    apply/30-databases/     the shared Postgres `Cluster` and its daily `ScheduledBackup`,
                            in namespace `databases`
    apply/40-certificates/  the titan.arrieta.eu wildcard, in namespace `certificates`
    apply/50-apps/          authentik with its declarative `Database`/`DatabaseRole` in
                            namespace `auth`, coder with its own, open-webui with its own in
                            namespace `open-webui`, grafana with its own in namespace
                            `observability`, the `llm` front door for the halogen endpoint on
                            llm01 with its bearer token, and any future app that passes the
                            admission test below
    apply/60-tesla/         TeslaMate with its own `Database`/`DatabaseRole`, Grafana and the
                            Tesla Fleet Telemetry intake, in namespace `apps`
    apply/70-backup/        restic PV backups to casa's MinIO: one discovery CronJob per
                            participating namespace, repo-wide retention and integrity, and the
                            RBAC Reflector cannot mirror. A volume is in scope only if its PVC
                            carries `backup.titan.arrieta.eu/class` — there is no volume list in
                            this directory, and `make backup-coverage` is what proves the
                            annotation, the runner, the Reflector mirror lists and the RBAC agree.

**One numbered directory is one stage is one Flux `Kustomization`.** That is the layout
convention: a stage is a top-level numbered directory under `apply/`, never a subdirectory of
another stage. It matters because Flux applies a `Kustomization` atomically — one object failing
server-side dry-run means nothing in that unit is applied — so the directory boundary is the
failure boundary, and nesting stages would collapse separate failure domains back into one.

Stage order: `flux-system` → `secrets` → `infra` → `databases` → `certificates` → `apps` →
`tesla` → `backup`, wired by `dependsOn` in `apply/00-bootstrap/stage-*.yaml`. The numbers are build and
reading order; `dependsOn` is what actually orders reconciles. Add a stage as its own file there;
do not merge stage objects into one file.

**Adding a small app means one new subdirectory under `apply/50-apps/` and one line in
`apply/50-apps/kustomization.yaml`** — the same shape `auth/` and `coder/` already have. It is not a
new stage, so it gets no numbered directory and no `stage-*.yaml`. Whether a workload belongs in the
shared `apps` stage at all is decided by the admission test in
`docs/superpowers/specs/2026-10-19-titan-app-scale-out-design.md` §3.1 — a stage name is not a policy,
and that test exists because Tesla landed in `apps` before anyone wrote one. A workload that earns
its own stage gets a numbered directory under `apply/`, a `stage-<name>.yaml` in `00-bootstrap`, and
that file listed in `00-bootstrap/kustomization.yaml`. Either way the manifest must be listed
somewhere: a manifest in a directory no `kustomization.yaml` names is a manifest Flux never applies,
and `make kustomize-listing` is what catches it.

Namespaces are declared centrally rather than inside the charts that need them:
`apply/00-bootstrap/namespaces.yaml` holds all nineteen of them — `apps`, `auth`,
`cert-manager`, `certificates`, `cnpg-system`, `coder`, `coder-workspaces`, `databases`,
`files`, `gatus`, `llm`, `mealie`, `monitoring`, `observability`, `open-webui`, `site`, `sure`,
`traefik-system` and `vikunja`. `k8s-reader` is the one exception — its own manifest under `20-infra`
creates it, because the identity and the namespace are one thing. Nothing else may declare a
namespace twice. `traefik-system` used to be declared in `apply/20-infra/traefik/traefik.yaml` as
well, and that was a live trap, not untidiness: two stages applying one object means each reconcile
rewrites the live object's `kustomize.toolkit.fluxcd.io/name` label, and kustomize-controller
deletes a stale object only when that label still names the stage doing the pruning — so deleting
either copy had a coin-flip chance of cascading the namespace and the ingress path with it. #221
removed the duplicate behind a temporary `prune: false` on `stage-infra`; the full reasoning is in
`traefik.yaml`'s header.

For cluster investigation, use the `k8s-reader` ServiceAccount rather than an admin
kubeconfig — read-only, and it cannot read Secrets. Minting, verification and
rotation are in `docs/agent-read-access.md`. That identity can read `postgresql.cnpg.io`
(`clusters`, `databases`, `databaseroles`, `backups`, `scheduledbackups`, `poolers`) as of
2026-10-19, so `get cluster`/`get database`/`get backup` no longer need an admin context — CNPG
CRs reference Secrets by name only, so this discloses topology, never credential values. It still
cannot read Secrets, and `docs/authentik-runbook.md` §5 remains the record of what the identity
could prove by effect before that grant, which is still the stronger evidence when it is available.

**For `DatabaseRole`, `status.applied` is the signal and `status.message` may be history.** `kubectl get databaseroles` prints `status.message` in its `MSG` column, and two roles carried `applied: true` alongside `secrets "…" is forbidden` for 28 and 13 days while nothing re-ran the path that wrote it. The denial was genuinely true when it was written — the operator grants the instance ServiceAccount access to a password Secret by editing the instance `Role`, and the instance manager can reach the Secret before that edit lands — and it stops being reproducible the moment the `Role` gains the name, but the status field is never cleared afterwards. So before believing an RBAC denial there: read `Role/postgres` in `databases` and check its `resourceNames`, and read the **`postgres-1` instance-manager logs, not the operator's** — `DatabaseRole` reconciliation runs in the instance manager (`controller=instance-database-role`), so the operator's logs will not show it. **The lever, and the trap inside it:** clearing one needs a real `metadata.generation` bump, and only a change to a field the CRD does *not* default changes the stored spec. `connectionLimit: -1` did nothing at all, because the API server already writes that default into every `DatabaseRole` — #228 was a no-op that looked applied. `spec.comment` is what worked, and it stays on `coder` and `postgres-exporter` as the documented lever. Same class as the other "healthy and broken look identical" traps in this file; full record in #154.

Backups: two independent paths, and the split is the thing to get straight. The Postgres cluster
ships base backups and continuous WAL to S3, drilled for both a scratch-cluster restore and a
point-in-time recovery (`docs/authentik-runbook.md`). Everything else on a PVC goes through
`apply/70-backup/` — restic to `titan-pv-backups` on casa's MinIO — and **a volume is only in
scope if its PVC carries `backup.titan.arrieta.eu/class: daily`**. Ask the cluster, not this
file: `kubectl get pvc -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,CLASS:.metadata.annotations.backup\.titan\.arrieta\.eu/class'` — and not `-L backup.titan.arrieta.eu/class`, because `-L` prints a label, this is an annotation, and the label column reads `<unset>` for every volume, which looks exactly like an empty backup set. Two deliberate exclusions, both
argued in `docs/superpowers/specs/2026-10-22-titan-restic-pv-backups-design.md`: `postgres-1`,
because a file copy of a live datadir can restore corrupt and CNPG owns that path; and
`files/opencloud-data`, because OpenCloud's state is a metadata tree plus a blob bucket and
restoring one without the other is a restore that looks healthy and is corrupt — so with no
capacity to mirror the bucket, **files uploaded to `files.titan.arrieta.eu` have no backup of any
kind**; `coder-workspaces`, by operator decision — a coder workspace must be reproducible
from its image and from git, so **anything in a workspace home that is neither is not
recoverable**; and both Grafana volumes, because every provider sets `allowUiUpdates: false`, the
datasources and the admin credentials are in git, and a wiped PVC rebuilds itself — what it loses
is anything built by hand in the UI. Both paths are monitored, and **the rules do not live in this repo**: titan runs no Prometheus, so
alerting for backups lives in `../k8s-casa` — `apply/50-apps/monitoring/titan-pv-backup-alerts.yaml`
(a failed Job; per-volume staleness at 26h; each of the `backup-discovery` / `-housekeeping` /
`-integrity` loops scored separately; and an `absent()` guard so the file cannot go decorative when the
series vanish) and `titan-backup-alerts.yaml` for the etcd snapshots. **They have been observed
firing in production, not merely deployed** — 2026-11-04, a stale restic lock (k8s-titan#240) paged
`TitanBackupJobFailed` for 37h, which is also the story behind that rule's 26h recency bound. Read
that file before changing anything about backup alerting; its comments are the record of what was
measured. **The gap that survives all of it:** a volume whose `backup.titan.arrieta.eu/class`
annotation was removed produces no Job, so it has no series and therefore cannot be stale. Nothing on
the metrics side can see that; only `make backup-coverage`, on the tree side, can. **One restic volume has been restored and verified** —
`mealie/mealie-data`, 2026-11-03, `DRILL_RESULT … match=yes`, recorded in
[`pv-restore-drill.md`](pv-restore-drill.md). The other five opted-in volumes
(`apps/investing-agent-pv-claim`, `apps/portfolio-prism-data`, `open-webui/open-webui-data`,
`sure/sure-storage`, `vikunja/vikunja-data`) have **not** been restored, so "the restic backups
are drilled" is still false; what is proven is
the mechanism — repository, mirrored credentials, tag lookup, `--target` layout, byte-for-byte
content. Two things that drill found belong here, because both would otherwise be discovered
during a real restore: **a restore needs more privilege than a backup** (the nightly jobs'
`drop ALL` + `DAC_OVERRIDE` reads a heterogeneous-uid volume fine and cannot write one back —
`lchown` needs `CHOWN`, and `utimensat` on a file whose owner is not you needs `FOWNER`), and
**restic stores paths with the leading slash** (`"path":"/volume/.secret"`), so a restore that
assumes `volume/...` reports a false mismatch. The spec's §10 is still the list of what is not
proven; the drill script is `tools/backup-restore-drill.sh` and it needs an admin context,
because `k8s-reader` cannot create Jobs.

That covers TeslaMate's driving history and TeslaMate's settings,
which are rows in that same cluster and are not in git. The runbook at
`docs/authentik-runbook.md` records what has actually been drilled (a scratch-cluster
restore and a point-in-time recovery, both passing), and the two credentials with special
rules: `AUTHENTIK_SECRET_KEY` (never rotate casually — it signs sessions and derives user IDs,
and the sops file is its only copy) and the S3 backup key (the one exposed in a chat transcript
was replaced on 2026-10-05, the cluster archives on the replacement, and the superseded key was
deleted in IAM on 2026-10-06 — that deletion is the proof the rotation took, since anything still
using the old key would have stopped archiving). TeslaMate's own runbook is
`docs/teslamate-runbook.md`, and its §10 is the list of what has NOT been proven yet — read that
before trusting anything else in that file.

Metrics: this cluster runs no Prometheus. k8s-casa's central Prometheus pulls node, control-plane,
kubelet, cAdvisor and kube-state-metrics metrics over the WireGuard mesh from `192.168.133.1`, and
`docs/titan-metrics-scrape.md` is the runbook. **The consumer of all of it now lives on titan**:
`apply/50-apps/grafana/` runs a Grafana in namespace `observability` whose Prometheus datasource is
casa's, reached over the mesh at `https://prometheus.local.arrieta.eu`. It is a whole-homelab view by
decision, not misconfiguration — that Prometheus holds casa, titan and techdelivery, and `cluster` is
absent on titan's own node_exporter and comin scrapes, so it is not a usable filter. Both
datasources are unauthenticated and Grafana proxies them server-side, so casa putting
`prometheus.local` behind authentik empties every panel at once with the pod still healthy.
`docs/grafana-runbook.md` is that runbook. Two things there are load-bearing and easy to undo by
accident: node metrics come from the NixOS `node_exporter` and never from a DaemonSet (the host owns
`:9100`, and the `k3s_etcd_snapshot_*` gauges a broken backup depends on cannot be produced by a pod),
and kube-state-metrics leaves the cluster through the kube-apiserver service proxy rather than a
NodePort, because `publicHost.meshTCPPortExtraSources` opens mesh ports to the whole home LAN and KSM
is unauthenticated. etcd is **not** scraped and no rule will ever report it unhealthy.

Logs: pod logs are **pushed** to k8s-casa's Loki by the promtail DaemonSet in
`apply/20-infra/monitoring/promtail.yaml`, while metrics are pulled — opposite directions,
and `docs/titan-logs-loki.md` is the runbook. Two things there are load-bearing: titan's host
journald is already in that same Loki via the host's own `rsyslog.enable` in nixos-configurations,
so a `journal` job here would ship it twice; and casa's Loki caps `max_label_names_per_series` at
18, so the `labeldrop` list in that ConfigMap is a hard limit and not cleanup — over the line and
the stream is rejected per-pod, silently, with promtail reporting healthy.

## Rules

- Every stage directory has a `kustomization.yaml` listing its resources explicitly.
  Plain-directory fallback works at runtime but cannot be built offline, and offline
  validation is the only kind this repo can run.
- Never set a top-level `namespace:` in a `kustomization.yaml`. These trees span
  several namespaces and that field rewrites them all.
- Secrets go in `apply/10-secrets/` only, encrypted with sops — see
  `docs/ovh-dns-credential.md` for the staging flow (`sops --encrypt --in-place` on a
  git-ignored name under `apply/10-secrets/`), which exists because sops picks its
  recipients from the file's own path. Never write a plaintext Secret manifest anywhere
  else. `make secrets-placement` enforces four halves: no `kind: Secret` outside
  `apply/10-secrets/`, every file there actually carrying `ENC[`, every file there actually
  listed in that directory's `kustomization.yaml` — an unlisted Secret builds fine and is
  silently never applied — and no `data:` in a file there. That last one is not stylistic: a
  Secret's `data:` values are base64 by contract, a sops ciphertext is not base64, and the API
  server refuses the undecrypted tree on server-side dry-run, so `make dry-run` stops at
  `10-secrets` and never reaches the stage you changed. Use `stringData`.
- The cluster key is `titan-k8s`, not the titan host key. Do not "simplify" the two
  into one: the separation is what caps a pod compromise at titan's own secrets.
- **sops matches creation rules against the path you hand it, not the path the output lands at.** So
  `sops --encrypt /tmp/x.yaml > apply/10-secrets/y.yaml` dies with `no matching creation rules found`
  *after* the shell redirect has already truncated `y.yaml` to zero bytes — the damage reads like the
  encrypt failed, not like the redirect ate the file. Stage the plaintext inside `apply/10-secrets/`,
  encrypt to a temp file, confirm it is non-empty, then move it into place. To change one key, the quiet
  path is `sops set <file> '["stringData"]["KEY"]' --value-stdin` with the value JSON-encoded — file
  before index, and `--value-file` errors with `Invalid set index format` in sops 3.13.3. Neither form
  prints the secret, which is the point.
- This repo is public. No credentials, and no concrete public IPv4 — write
  `<OVH_PUBLIC_IP>`.
- Ingress is the **Flux-managed** `traefik` `HelmRelease` in namespace `traefik-system`
  (`apply/20-infra/traefik/traefik.yaml`), not k3s' bundled chart. The handover landed
  2026-11-02 and `docs/traefik-cutover-runbook.md` is the runbook, so Traefik configuration is
  a commit in this repo and no longer something set from `nixos-configurations`. The class
  name is unchanged — `ingressClassName: traefik` — and so are the entry point names, `web`
  and `websecure`. `titan-tls` is produced in namespace `certificates` by the wildcard
  `Certificate` and reflected into consuming namespaces by Reflector; reference it as
  `secretName: titan-tls` from the namespace your Ingress lives in. Nothing else
  receives it — the allow-list is the `secretTemplate` annotations on
  `apply/40-certificates/titan-wildcard.yaml`, today `apps,auth,open-webui,observability,files,mealie,llm,sure,gatus,vikunja`,
  so a new consuming namespace means editing that file, never copying the Secret by hand — and
  `make tls-reflection-check` fails if a namespace consumes `titan-tls` without being on that list, or if
  the copy of the list in this file drifts from the annotation it quotes. **The one deliberate exception is
  `streaming.titan.arrieta.eu`, which points at `tesla-streaming-tls` from
  `apply/40-certificates/tesla-streaming.yaml`. That is not duplication to collapse back into the
  wildcard: TeslaMate's Erlang stream client rejects wildcard SANs and crash-loops every time a car
  comes online. Read that file's header before changing it.**
- Live drift is **not** corrected here. The HelmReleases run `driftDetection.mode: enabled`, which is
  notify-only, and Helm's new-vs-old patching lets an out-of-band env var survive every later upgrade
  indefinitely — so `kubectl edit` on a Helm-managed Deployment makes a permanent change that git never
  sees and `make dry-run` cannot detect. Prefer a commit; if you must poke live, remove it explicitly
  afterwards (`kubectl -n <ns> set env deploy/<name> FOO-`) and say so. Forcing a sync does not undo
  drift, and the `requestedAt` annotation only fires when its value changes — `docs/flux-manual-sync.md`.
  See `docs/authentik-runbook.md` §9, which is written because this was assumed false once.
- `make validate` deliberately fails when `apply/10-secrets` holds nothing. Do not
  soften that guard to make a check pass: a gate that passes vacuously is worse than
  no gate.
- **No attribution trailers in commit messages.** No `Co-Authored-By:`, no `Generated with`,
  nothing naming a model, vendor or agent as a co-author or contributor. Written 2026-10-26,
  after an agent session put `Co-Authored-By: Claude <noreply@anthropic.com>` on four commits of
  a branch while its own `PI_MODEL` read `halogen-qwen3.8-flash-next` and `origin/main` had never
  carried the trailer once. One trailer, two failures: it named a contributor who was not
  involved, and it survived review, because a trailer is the sort of line an agent emits from
  habit and a reviewer skims. The model behind a session is not a repo contributor and is not
  always what it claims to be. If provenance has to be recorded, record the session id — it is in
  `PI_SESSION_ID`, it is verifiable, and it does not invent a person.

## Before committing

    git add -A
    make check

`make check` runs `leak-check` first, and `leak-check` reads the **index** — so stage
first, because the diff pass is what names the change you are about to publish. With
nothing staged it falls back to the working tree, and independently of both it re-scans
the whole tracked tree at HEAD plus untracked non-ignored files on every run, so it can
never pass vacuously and never goes red just because there is nothing to commit. It
greps for the credential shapes spec §0 names (age key, PEM private key, OpenSSH key
prefix) plus the concrete public IPv4 check spec §0 mandates, and it always scans
untracked non-ignored files on top — a key dropped next to a manifest is what this gate
is for. It is assembled so it can never match its own source. Note the key *shape*, not
the bare word: this repo's own docs quote the pattern inside their leak checkers.

`make scan` runs ggshield when it is installed and `GITGUARDIAN_API_KEY` is set, and
says `SKIPPED` out loud when either is missing — it no longer reports a found secret as
a skip. CI runs GitGuardian on every push and warns, rather than failing, when
`GITGUARDIAN_API_KEY` is absent from the repo.

What runs automatically is `make check-ci` — leak-check, kustomize-check, kustomize-listing,
secrets-placement, release-secrets, secret-refs, ingress-auth, tls-reflection-check,
blueprint-mount-check,
outpost-binding-check, opencloud-check, backup-coverage, crd-check and namespace-check — the gates provable from the
tree alone,
and the only control here that `--no-verify` cannot skip. `release-secrets` fails when a
`HelmRelease` reaches for a Secret that is not in `apply/10-secrets` with a matching
namespace, so a typo'd name surfaces on the laptop instead of as a red release three
time zones away; its honest limit is that it proves a name and a namespace exist in the
tree, not that the keys inside are what the chart wants. `secret-refs` is that gate for the
hand-written half of the tree, because `release-secrets` walks `HelmRelease` objects and
nothing else and `secrets-placement` never asks who consumes a Secret file: it fails when a
built `Deployment`/`StatefulSet`/`DaemonSet`/`CronJob`/`Job` names a Secret — `envFrom`,
`secretKeyRef`, a `secret` volume, a projected source, an `imagePullSecret` — that no `Secret`
in the same namespace declares. Secrets the cluster itself produces are the one hole, listed by
name and namespace with a producer in `PRODUCED_IN_CLUSTER` (today: `apps/titan-tls`, reflected in
by Reflector); an entry there is a deliberate gap, not a fix. Same honest limit as
`release-secrets`: a name and a namespace, never the keys inside. It was written because the
investing-agent migration had to hand-check its `envFrom` name and nothing in the tree would
have caught a typo. `ingress-auth` is that gate one object type further on, for the
annotation-shaped decisions on an `Ingress`: it fails when a built `Ingress` serving a
`*.titan.arrieta.eu` host carries no `router.middlewares` and is not named in `NOT_PROXY_GATED` with
a citation, when a reference names no `Middleware` this tree builds or a namespace other than its own
Ingress's, or when the resolved `Middleware` is not a `forwardAuth` — an annotation naming a
`stripPrefix` satisfies "has a middleware" while gating nothing — or when a `forwardAuth` anywhere in
the tree is neither the canonical outpost `Middleware` (`apps/teslamate-auth`), nor a field-for-field
copy of it, nor named in `OTHER_FORWARD_AUTH` with the reason it is a different endpoint. That last rule
exists because `gatus` cannot reference `apps/teslamate-auth` across a namespace and so carries a hand
copy; the copy is not generated by authentik, as its header used to claim — Flux owns the original, so
the only way the two diverge is a commit, and a commit is what a gate here can catch. Drift in
`trustForwardHeader` is the one that bites: the embedded outpost picks the provider from
`X-Forwarded-Host`, so a copy that loses it 403s every consumer of the shared outpost behind a healthy
login page. It reports without failing the one reference that crosses a Flux stage (`50-apps`' investing-agent Ingress → `60-tesla`'s Middleware),
because neither stage depends on the other and a cold restore can leave that reference briefly
unresolvable. Its honest limits: it proves a gate resolves, never that the policy behind it is the
policy you meant — an authentik provider with `access_group` unset gates a host open to every
authenticated account, and that is a row in authentik's database, not in this tree — and it reads
`router.entrypoints` only for the hosts named in `PIN_REQUIRED`: the seven whose allow-list justification
is "the app authenticates in-app" (both Grafanas, both Home Assistant passthroughs, portfolio-prism,
vikunja and jev) and the six whose `forwardAuth` would otherwise also run on cleartext
`:80` (llm, investing-agent, teslamate, bentopdf, vert-sh, gatus). The other apex
hosts are still free to answer on `:80`, and `http://meals.titan.arrieta.eu/` does. It was written
because PR #192 gated a public host with an annotation, and that same file said, twice, that no gate
reads Traefik annotations. `tls-reflection-check` is that gate for the half of TLS that this tree cannot
see: it fails when a built `Ingress`, or a `HelmRelease` whose rendered `values` name a
Reflector-mirrored Secret (`titan-tls`, `coder-tls`, `tesla-streaming-tls`), sits in a namespace that
Secret's `secretTemplate` annotations do not both name — because Reflector rather than this tree creates
the mirrored Secret, so the Ingress applies, reports `Accepted`, and Traefik answers the host with its
fallback certificate while `make dry-run` asks the API server about nothing that is missing. It also
fails when the two annotations disagree with each other or when this file's prose copy of the
`titan-tls` list drifts from the annotation it quotes, since one list kept twice is one edit away from a
silent split. Its honest limit is permission, not delivery: it proves a namespace is allowed the Secret,
never that the mirror landed, and a `HelmRelease` value is matched by name so a chart that renders its
TLS block from something this tree never sets is invisible to it. `sure-check` and `mealie-check` each
already carried a private version of this rule for one app apiece. `outpost-binding-check` is that gate
for the outpost's own admission set: `tesla.titan.arrieta.eu` is gated by group membership with no IdP
integration of its own behind it, so nothing but these bindings separates it from any Tesla account. The
outpost's single `forward_domain` provider resolves every apex host that forwards to it — `vert`,
`bentopdf`, `investing-agent` and `uptime` too — to the same Application, which is why the host set is
recorded in the blueprint and this gate asserts only the bindings; a list kept in three files goes stale
in two of them, which is what happened to the sentence this gate's own docstring used to carry. Nothing
proved the three bindings still exist — `blueprint-mount-check`
only asks whether a binding names a group this tree declares. It fails when the `tesla` application's
bindings drift from the reviewed set, when `policy_engine_mode` stops being `any`, when a second proxy
provider appears, when `cookie_domain` moves off the apex, or when `skip_path_regex` grows — the last
being the exact field `docs/teslamate-runbook.md` §9's rejected alternative turns on. Its honest limit is
the repo's standing one: committed bindings are not applied bindings. For which VPS host got which
mechanism on titan — and what the four mystery gated VPS hosts turned out to be — see
`docs/vps-auth-cutover.md`. `opencloud-check` is that gate for OpenCloud's admission set: OpenCloud's
Application had no policy binding before #388, so every authentik account could reach
files.titan.arrieta.eu while the proxy's `PROXY_ROLE_ASSIGNMENT_DRIVER=default` never consulted its
groups; it pins the `opencloud` Application's `policy_engine_mode: any`, the exact three-group binding
set, and requires the two same-blueprint groups to be referenced through `!KeyOf` handles so a cold
restore cannot silently lose them. Its honest limit is the standing one - committed bindings are not
applied bindings - plus membership is a row in authentik's database, not in this tree.
`blueprint-mount-check` is that
gate for authentik's blueprints, which
nothing here could see before it: authentik applies blueprints itself, on its own schedule, and
reports nothing back to Flux, so a blueprint can be committed, built green, applied by Flux, and
never reach the worker — the shape `docs/authentik-runbook.md` §5 records twice, including a
blueprint the startup discovery pass silently skipped. `oidc-check` and `sure-check` guard the
contents of individual blueprints and only for the apps they were each written for; nobody guarded
the mount. It fails when a blueprint-bearing `ConfigMap` (or an `authentik-*-blueprint` `Secret`)
sits anywhere in the tree unlisted under `blueprints.configMaps`/`secrets` — tree-wide on purpose,
because the chart mounts by name inside the release's own namespace only, so a blueprint committed
into the wrong namespace is mounted by nothing; when a listed name has no such object; when a mounted
`ConfigMap` is undiscoverable, which is three cases taken from authentik's own pass
(`blueprints/v1/tasks.py:126-143`): no `.yaml` key at all, no `.yaml` body parsing to a mapping with
`entries`, or a `version` that is not 1; when a mounted name is absent from the worker's reloader
annotation — the slow-landing case that reads as "my change did nothing" — or when that annotation
names an object that no longer exists; and when there is no authentik `HelmRelease` or an unreadable
`blueprints` block, so it cannot pass vacuously. Adding the gate immediately failed on
`authentik-opencloud-blueprint`, mounted since it was written and missing from that annotation, so
every edit to it had been landing up to an hour late. Its honest limits: it proves a mount is wired
and its body parses, never that the worker applied the blueprint or that the blueprint was valid, and
it reads Secret *names* only, so a mounted Secret's contents are outside its view — which also means
an unmounted `authentik-*-blueprint` `Secret` is judged on its name alone. It was written while adding
a new blueprint, and found a bug that predated it; review of that PR found the `.yaml`-key case and
then the `version` case, which is why a mounted-but-undiscoverable ConfigMap is a failure and not a
skip — and why `entries` alone marks a blueprint, because authentik defaults a missing `version` to 1
and a gate requiring both rejects a tree that works.
`crd-check` walks every built
object against the CRDs vendored in `vendor/cnpg-crds/` and rejects any field the schema
does not declare at that position — which is the class of error a normal schema validator
waves through, because the CNPG CRDs set no `additionalProperties: false` anywhere, and
the reason a mis-nested `retentionPolicy` once blocked the whole `apps` stage on the live
cluster after a green build. `namespace-check` rejects any built object naming a namespace no
`Namespace` object in this tree declares, and any namespaced object that omits
`metadata.namespace` and would land in `default`, which exists, so nothing downstream ever
notices. It was written because a dashboard ConfigMap copied from k8s-casa carried
`namespace: casa` into the `apps` stage on 2026-10-21: the build and `crd-check` were both
green, the API server answered `namespaces "casa" not found` at apply time, and since Flux
applies a stage atomically that one line held the whole stage red for three hours and took an
exporter down with it. Its honest limit is existence, not intent — `namespace: apps` on a
Grafana dashboard passes, because `apps` exists. It also enforces the Flux-side half of the
no-top-level-`namespace` rule: no `Kustomization` may set `spec.targetNamespace`. Refresh those CRDs with `make update-cnpg-crds CNPG=vX.Y.Z`
whenever the operator pin moves: a stale schema answers confidently and wrongly. It
deliberately excludes
`validate`, which needs the age private key; that key must never be placed in CI. So
`make check` locally is still the full gate, and still yours to run.

Two gates exist because coder stores one credential in files nothing else ties together.
`db-url-check` fails when the Postgres URL in `coder-secrets` and the password CNPG owns in
`coder-db-credentials` disagree — one password kept twice is one rotation away from a silent split.
`oidc-check` goes further: coder's copy, the authentik blueprint's copy, the reviewed template, and
whether the HelmRelease actually mounts that blueprint all have to agree, because an unmounted
blueprint is indistinguishable from one never written. Both read sops-encrypted values, so both are
in `check` and not `check-ci` — the same rule that keeps `validate` out. `db-url-check` is
reference-driven, so a tree with no references reports zero instead of passing vacuously.

`open-webui-oidc-check` is the same shape one app further on, with one extra failure mode: open-webui's
role mapping reads a `groups` claim, and with role management enabled a missing or unmatched claim is a
403 rather than a fallback role — so a dropped `profile` scope or `OAUTH_ALLOWED_ROLES` left at its
default locks every non-admin out of a login page that still looks healthy. `db-url-check` is
reference-driven across both `HelmRelease` and `Deployment` env — including a `DATABASE_URL` that
arrives through `envFrom` rather than a named `secretKeyRef` — so a tree with no references reports
zero instead of passing vacuously.

`sure-check` is that class one app further on, and it exists because every older gate is shape-bound in a
way that misses Sure: `db-url-check` walks a `HelmRelease` env named `*PG_CONNECTION_URL` or a
`Deployment`'s `DATABASE_URL`, and Sure is a `HelmRelease` carrying `DATABASE_URL`, so that gate reports
zero references and passes. `sure-check` reads the `values` block instead and ties the OIDC client across
blueprint, mount and `sure-secrets`, the DB password across both files that hold it, the Redis password
across the two keys and the pod that reads them, and the chart defaults that fail silently at
`health=ok` — including the one where `rails.existingSecret` makes the chart emit only `SECRET_KEY_BASE`
and the three Active Record encryption keys, so anything else in that Secret has to be named in
`rails.extraEnvVars` or the Secret has it, the pod does not, and the feature stays off at `health=ok`. Its
honest limit is written in its docstring: it proves `ALLOWED_OIDC_DOMAINS` is non-empty and cannot prove
it contains the domain of the identity that will sign in, and a non-empty list is exclusive — a miss
refuses that identity after a successful IdP login, with every gate green.

`make chart-values-check` is in `check` and in its own CI job, and it is deliberately not in
`check-ci`: it pulls every pinned chart over the network, and `check-ci`'s contract is the tree
alone. It exists because PR #176 bumped `cert-manager-webhook-ovh` `0.6.0` → `0.9.19`, every
keyless gate went green, and the chart cannot render those values at all — chart 0.7.0 added
`values.schema.json`, which requires `issuers[].ovhAuthenticationMethod` and rejects the older
`consumerKeyRef`, so helm fails before it applies anything and the `HelmRelease` sits red while
the old pod keeps solving challenges. Nothing here could see it: the `HelmRelease` object is
legal, its `values` map is `x-kubernetes-preserve-unknown-fields` in the Flux CRD, and
`release-secrets` never looks at the shape around a Secret name. The only authority on a chart's
value contract is the chart. Its honest limits are in `tools/chart-values-check.py`: it proves
the values render, not that the rendered manifest is what was meant; a `HelmRelease` using
`valuesFrom` or a range pin is skipped out loud and a clean result does not cover it; and it
renders the pinned version, so it catches an automated bump after it is proposed and never
before.

`make kustomize-listing` is in both, and it is not stylistic: `apply/50-apps/coder/coder-db.yaml` was
committed, built green, reviewed green, and named by no kustomization, so Flux would never have
applied it. A manifest nobody lists is a manifest that does not exist.

`make dry-run DRYRUN_CONTEXT=<admin context>` is the only check that asks the live API server, and it
is the one `make check` cannot do: core-type validation rules live in the API server, not in any
schema vendored here. A `PersistentVolumeClaim` LimitRange carrying `default` and no `max` is the
true story — it passed every offline gate and took the `apps` stage down on merge. It skips out loud
without an admin context; the read-only `k8s-reader` identity is Forbidden for it, which was checked
rather than assumed.
