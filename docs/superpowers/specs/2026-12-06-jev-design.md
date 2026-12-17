# jev on titan — design

jev (the open implementation of the TypeSafe Jev API, branded **jevos**, upstream
[feder-cr/jev](https://github.com/feder-cr/jev)) at `jev.titan.arrieta.eu`: a single-binary,
CPU-only model that answers yes/no, multiple-choice and score questions about a text and returns a
probability per answer, over HTTP. Public hostname, bearer API key as the only credential.
Written 2026-12-06. Tracked as issue #360, which carries the operator's two decisions of
2026-12-06 that this spec records as D3 and D4.

Everything asserted below as *measured* was measured in this session against the upstream README
and the Hugging Face repo file listing (`https://huggingface.co/api/models/feder-cr/jev/tree/main`).
**The live cluster was not reachable from this laptop** (titan's API at its LAN address timed out),
so nothing here is measured against the cluster; assertions that could not be checked are collected
in §7 rather than written as though they were.

## 1. What it is

One process, no database, no files it needs to keep. From the upstream README:

- `./jev serve` listens on `--host`/`--port` (defaults `127.0.0.1:8017`); `--threads` defaults to
  all logical CPUs; `--model-dir` defaults to `model` beside the binary.
- `GET /health` reports readiness and the SHA-256 of the model files, unauthenticated. With
  `JEV_API_KEY` set, every other call requires `Authorization: Bearer <key>`.
- About 1 GB of memory, 1.4 GB with the text cache full — that is runtime RAM, not disk. The cache
  is in-process and disposable. **Amended 2026-12-10: that figure is the steady state only if the
  idle warm-up is off.** With the default `--warmup 384` the process climbs past 3 GB while warming
  and never plateaus inside the warm-up window, so the figure quoted here is not the number a
  memory limit has to clear — see D8 and D10. With `--warmup 0` measured **565 Mi flat** on this
  node, comfortably under the 1 GB the upstream docs promise.
- The model directory it needs measures **~699 MB** from the Hugging Face repo:
  `model/openvino_model.bin` 683 MB, `model/tokenizer.gguf` 5 MB, `model/tokenizer.json` 10 MB.
  The repo also carries two GGUF files (619 MB q4_k_m, 943 MB q8_0) for the llama.cpp path, which
  this design does not take.
- **Upstream ships no container image.** Releases are a tar/zip archive plus a separate model zip;
  the model is on Hugging Face at `feder-cr/jev`. Producing an image is therefore part of this
  design, not an assumption it inherits (D4).

## 2. Decisions

| # | decision | why |
|---|---|---|
| D1 | `apply/50-apps/jev/` subdirectory, namespace `apps`, no new namespace, no new stage | §3.1 of `2026-10-19-titan-app-scale-out-design.md`: one pod, no database, no own `Certificate` — the hostname buys nothing because the wildcard already serves `*.titan.arrieta.eu` and `apps` is already on the Reflector allow-list, so no `Certificate`, no DNS-object work and no `namespaces.yaml` entry appear (the 2026-10-27 amendment: the "no public hostname" clause decides by what a hostname *costs the cluster*). §3.2 keeps it in the shared `apps` stage, with that section's recorded cost accepted: a malformed manifest here freezes every member of the stage, coder and authentik included. |
| D2 | Hostname `jev.titan.arrieta.eu`, public | Operator direction in #360: exposed via Ingress rather than cluster-internal. Traefik reference is `secretName: titan-tls`, reflected by Reflector into `apps` — no new TLS objects. |
| D3 | **App-side auth: `JEV_API_KEY`, no Traefik middleware** | jev natively requires a bearer key on every route but `/health` when the env var is set, so one sops Secret feeds one enforcement point and the app is the only thing that can meaningfully check this key anyway. The rejected alternative was the `llm`-style edge check (throwaway nginx `forwardAuth`): it duplicates the same key into a second Secret and a second pod, and leaves jev itself running unauthenticated behind a proxy. Consequence recorded in §5: with no middleware, the host's gate story lives entirely in the two `ingress-auth-check.py` tables, and the app is the sole line of defence. |
| D4 | **Build our own image, in this repo, pushed to GHCR** | Upstream ships no image (§1). Chosen over a separate image repo because the recipe lives next to the manifests that consume it, so a model or release bump is one repo and one PR; and over init-container-download because pod start would then depend on Hugging Face availability and a ~700 MB download on every start. Build runs in `.github/workflows/jev-image.yml` with the built-in `GITHUB_TOKEN` — same-repo GHCR push needs no additional secret — and is a separate workflow from the offline gates, which are unaffected. |
| D5 | Model **baked into the image** | Reproducible pod start, no runtime coupling to HF, and the ~700 MB layer is content-addressed so rebuilds with an unchanged model add almost no storage (D7 depends on this). The image lands at roughly 700 MB–1 GB plus the binary. |
| D6 | Manifest pins the image **by digest**, never by tag | Fleet rule ("never `:latest`") taken to its honest end: with D7's cleanup deleting unpinned versions, a tag pin could name a deleted version. The digest is the only pin that survives the workflow that produces it. |
| D7 | **Cleanup job in the build workflow**, keep-set = {digest pinned in the tree, version just built, previous pin} | GHCR has no built-in retention policy. Naive "keep last N" retention is *destructive* under D6: it can delete the exact digest the tree runs, and a restore from git then pulls a digest that no longer exists — a broken deploy that fails at the worst moment. So the keep-set is computed from the tree, not a counter, and "from the tree" means two reads of the same file: the digest pinned at `origin/main` (`git show` of the manifest, without a fetch — the cached ref is enough) and the digest pinned at the triggering commit, which differ exactly when the run is part of a pin-move PR. Both plus the version just built are kept, so a rollback manifest still resolves and the old pin of a move being merged is not deleted mid-review. A counter would keep an image the tree does not name and delete one it does. Two builds without a pin move delete nothing, which is correct — an image nobody pinned and nobody just built has no reason to exist. What cleanup actually reclaims is the **model-move** case: when the pin moves to a new HF revision, the old ~700 MB layer stays alive as long as any version referencing it exists, and the keep-set rule is what deletes it. The rule's reason gets a comment in the workflow, because it is the kind of thing the next person "simplifies". |
| D8 | `--threads 2` in the pod args, never the default | The default is all logical CPUs, and this is a single-node cluster sharing CPU with everything else; upstream's own docs advise fewer threads when other heavy apps run. **Amended 2026-12-06 from 4 to 2** after operator review (traffic is ~1 request every few minutes — 4 threads was sized for a load that does not exist) and after the node measurement resolved §7: the node has 12 logical CPUs, so 12 ≥ 4 was never the constraint; the cap is a sharing decision, and 2 matches the revised D10 CPU limit. Threads and the limit move together (Review Focus 5). **Amended 2026-12-10: the traffic premise was defeated by the idle warm-up.** `--threads 2` did not mean "spends 2 cores when busy"; with `--warmup 384` the process spends the whole cap *continuously while idle*, warming prompt lengths 1..384, so a low-traffic service burned 1986m of CPU for no requests (upstream feder-cr/jev#46). The thread cap is kept — it is still the right sharing decision — but it is only meaningful alongside `--warmup 0`, which is what makes "~1 request every few minutes" true of the pod rather than only of its clients. |
| D9 | Readiness and liveness probes on `GET /health` | Unauthenticated by design (§1), so kubelet needs no credential. There are no migrations to survive: the process loads the model at boot, so the readiness probe doubles as the model-load gate and a plain liveness on the same path is honest. **Amended 2026-12-09 in the #377 review pass to startup + readiness + liveness, all on `/health`, one 300 s load budget, `timeoutSeconds: 5`**: the old pair disagreed about that budget — readiness tolerated 300 s while liveness killed at ~180 s — and with `Recreate` and one replica a disagreement is a crash loop, not a slow start. "Honest" was right about the path and wrong about the timing. **Amended again 2026-12-10: `/health` also lied about what the process was about to do.** It reports `ready` while the idle warm-up runs, so a pod passed readiness and then climbed through its memory limit and was OOMKilled ~5 min later, Ready the whole time — this repo's "healthy and broken look identical" class, and no probe on `/health` can see it. The probes are unchanged because with `--warmup 0` (D8) there is no post-ready climb left to miss; the honest statement is that readiness proves the model loaded, nothing more. Measured alongside: `/health` answers in **48 ms**, which settles the open question behind `timeoutSeconds: 5` — the model SHA-256 is not recomputed per request, so 5 s is generous rather than necessary. |
| D10 | Requests `2Gi`/`500m` CPU, limits `8Gi`/`2` CPU | The memory limit sits above the 1.4 GB-with-cache figure with headroom; the CPU limit matches D8's thread cap. The quota gate resolved 2026-12-06: **no ResourceQuota exists in `apps` at all**, so headroom was never the question, and the "trim rather than raise" rule never fired. **Amended 2026-12-06 from `2`/`4` CPU to `500m`/`2`** after operator review: a request is a reservation, and ~1 request every few minutes does not earn a 2-core steady reservation; a single inference burst still gets 2 cores briefly on a node measured at 12% CPU. **Amended 2026-12-10: the headroom was fictional, and the fix is not a bigger number.** Measured with the default warm-up, memory walked straight through 2 Gi at ~270 MB/min and the pod OOMKilled; raising the limit only lengthens the interval, because the warm-up's own bound (384 shapes) sits above any sensible limit — the upstream reporter saw 4.2→5.2 GB and still climbing. The limit stayed at `2Gi` after that amendment because with `--warmup 0` the steady state measured **565 Mi**, so the original figure was right about the process and wrong about what the default args make it do. **Amended 2026-12-17: memory requests `1Gi` -> `2Gi`, limits `2Gi` -> `8Gi`; the CPU pair (`500m`/`2`) is unchanged.** Measured 2026-12-17 against casa's Prometheus: the pod climbs from a ~1.0-1.1 Gi post-restart baseline in steps that correlate with request bursts and does not fully give the steps back, then hits the old `2Gi` limit and is OOMKilled (exit 137) on a ~20-24 h cycle — 3 restarts, the last on 2026-12-17T16:15Z. Growth is request-driven, not the idle warm-up; the state-snapshot cache is capped and not the culprit, and the mechanism is unconfirmed upstream. At the observed ~0.9 Gi/day, `8Gi` stretches the first kill to about a week; the `2Gi` request matches observed live usage (~1.85 Gi before the kill). The node has 126 GiB and no ResourceQuota or LimitRange exists in `apps`. **This is mitigation, not a fix:** if kills continue at the new ceiling, open an upstream issue with these numbers and add a restart alert in `k8s-casa` (jev has no gatus check; and the "nothing pages" claim was wrong — `k8s-casa`'s `titan-container-memory-alerts.yaml` matches every titan namespace with `TitanContainerOOMKilled` and `TitanContainerNearMemoryLimit`, checked in the tree 2026-12-17, though firing for jev has not been observed). |
| D11 | Secret `apply/10-secrets/jev-secrets.yaml`, sops, `stringData: JEV_API_KEY` | Secrets placement rule: `apply/10-secrets/` only, `stringData` not `data`, staged under that directory and encrypted with the temp-file dance AGENTS.md documents (sops matches creation rules against the path handed to it, not the output path). One key, not a set — unlike `llm`'s two literal keys, there is no history here to preserve. Key generation and delivery to consumers is §6's job, not this tree's. **Amended 2026-12-09 in the #377 review pass:** delivery to a *running* pod is Reloader's job — the Deployment carries `reloader.stakater.com/auto`, and `apps` is Reloader's own release namespace, so a rotated key reaches the pod without a manual `kubectl rollout restart` (which stays the fallback). The manifest's ROTATION block is the record. |
| D12 | **No PVC, so no backup annotation — recorded as reasoning, not silence** | The model is in the image (D5) and the only writable state is the in-process text cache, which is disposable (§1). There is no volume to annotate, so `backup-coverage` has nothing to say about jev, and a future PVC would be a new decision with its own exclusion argument in the shape `coder-workspaces` made. |
| D13 | Out of scope, explicitly: gatus check, metrics, NetworkPolicy, authentik integration, HTTP→HTTPS redirect | YAGNI. No consumer exists yet that asks for any of them; gatus and monitoring get added when a consumer does, and the redirect question belongs to Traefik as a whole, not to one host. Recorded so their absence reads as a decision, not an omission. **Amended 2026-12-17 — metrics re-checked: there is still nothing upstream to scrape, and this is the recorded answer so it is not chased again.** Measured 2026-12-17 against upstream `feder-cr/jev` source at `main` (`src/main.cpp`, `src/server.cpp`; the release pin is `jevos-v5`): the server registers exactly three routes — `POST /v1/systemone`, `GET /v1/models`, `GET /health` — and logs only startup/error lines; there is no `/metrics` route, no Prometheus exporter and no per-request access log. The timing data exists in-process (`Timing`: parse/validate/tokenize/queue/inference/respond in `src/server.hpp`) but only leaves per response as the `Server-Timing` header, unaggregated. **Re-check upstream release notes/source when bumping `JEV_VERSION` in `apply/50-apps/jev/Containerfile`, and until then treat "jev has no metrics endpoint" as a known fact rather than an open question.** What is already observable without an upstream change: (a) container/pod metrics — casa's Prometheus scrapes titan's kubelet/cAdvisor (`:10250`) and kube-state-metrics via the apiserver service proxy, covering memory, CPU, throttling and restarts/OOMs (this is how the 2026-12-17 memory-growth measurement was made); (b) request-level rate/status/latency for `jev.titan.arrieta.eu` from Traefik's enabled `accessLog`, shipped by promtail to casa's Loki (Traefik exports no Prometheus metrics here). If upstream adds `GET /metrics` (or a sidecar/exporter is ever justified), titan cannot scrape it itself — titan runs no Prometheus — so the scrape object lives in `k8s-casa`, following the kube-state-metrics precedent: add `services/proxy` in namespace `apps` to the `prometheus-scrape` identity here (`apply/20-infra/monitoring/scrape-identity.yaml`, today scoped to `monitoring`) and a `ScrapeConfig` in `k8s-casa`'s `apply/50-apps/monitoring/titan-k8s-scrape.yaml` targeting `https://192.168.133.1:6443/api/v1/namespaces/apps/services/http:jev:web/proxy/metrics` with `titan-scrape-token` (plus bearer credentials if `/metrics` stays behind `JEV_API_KEY`, or exempt the path as `/health` is). A dedicated mesh port proxied from `nixos-configurations` (the etcd `:2381` shape) is the alternative; the public Ingress is not a path. |

## 3. Files

New:

- `apply/50-apps/jev/jev.yaml` — Deployment + Service (ClusterIP, 80 → 8017) + Ingress
  (`jev.titan.arrieta.eu`, `secretName: titan-tls`, pinned `router.entrypoints: websecure`),
  namespace `apps`. The Ingress carries **no** `router.middlewares` annotation (D3) — a comment in
  the file says why, because "no middleware" on an apex host reads like an oversight without one.
- `apply/50-apps/jev/Containerfile` — the image recipe: base image + jev release binary (linux-x64)
  + the OpenVINO `model/` dir, **both from the same pinned release assets**, verified against the
  release's own `SHA256SUMS.txt`. (Refinement recorded in plan Task 3 Step 1: the model comes from
  the release, not from HF directly, because the release publishes checksums — one tag then pins
  binary and model together.) The base image choice is constrained by the binary's linkage — §7.
- `.github/workflows/jev-image.yml` — build + push + cleanup (D7). `workflow_dispatch` plus pushes
  to `main` touching only `apply/50-apps/jev/Containerfile` or the workflow file itself —
  deliberately not the whole `apply/50-apps/jev/` directory, so a pin-move PR that edits only
  `jev.yaml` does not trigger a rebuild of a digest the registry already holds; `packages: write`
  for the job, nothing else.
- `apply/10-secrets/jev-secrets.yaml` — sops-encrypted, one `stringData` key (D11).

Edited:

- `apply/50-apps/kustomization.yaml` — one line listing `jev/jev.yaml`. A manifest in a directory
  no kustomization names is a manifest Flux never applies (`make kustomize-listing` catches it).
- `tools/ingress-auth-check.py` — the two tables in §5.

No namespace change, no `namespaces.yaml` entry, no `Certificate`, no stage file — D1's point,
restated because its absence is itself part of the design.

## 4. Image build and the pin flow

1. The workflow builds from the `Containerfile` with the jev release and HF revision pinned as
   build inputs, pushes `ghcr.io/javierarrieta/k8s-titan/jev:<version>`, and prints the digest.
2. The manifest is updated to the digest in the same PR that moves the pin — digest and its
   provenance (upstream release tag, HF revision, checksums) travel together, because a bare
   digest is only meaningful with the recipe that produced it, and the recipe is in the tree.
3. The cleanup job then runs (D7): keep the digest currently pinned in `apply/50-apps/jev/`,
   the version just built, and the previous pin; delete the rest via the registry API.

The image is public: the repo is public, the model is MIT-licensed, and nothing in the image
carries a credential — the API key arrives as an env var from the Secret at runtime and never
touches the image or the registry.

## 5. The gate

`ingress-auth-check.py` gains two coordinated rows, citing each other — the shape the two
Grafanas and both Home Assistant passthroughs use:

- `NOT_PROXY_GATED[("apps", "jev")]` — "the app authenticates in-app: `JEV_API_KEY` bearer is
  required on every route but `/health` (apply/50-apps/jev/jev.yaml; spec §2 D3)". This is the
  row that makes the missing `router.middlewares` a recorded decision instead of a failure.
- `PIN_REQUIRED[("apps", "jev")]` — `router.entrypoints: websecure`. Load-bearing, not tidiness:
  this Traefik runs no HTTP→HTTPS redirect and `:80` is published, so an unpinned router serves
  the bearer key in cleartext beside the HTTPS one. Same call `llm` and `investing-agent` made,
  for the same reason.

The gate's honest limit, stated the way the file states its own: it proves a citation row exists
and the pin is present; it cannot prove that jev actually enforces the key, that the key is
strong, or that no consumer left one out. That proof is §6's post-merge check, and the app-side
limit of D3 (§2) is that a bug in jev's own key check is the whole door opening.

## 6. Post-merge, in order

Each step is a check, not an assumption, and step 0 gates the rest:

0. **Quota and node check** (the §7 items): **DONE 2026-12-06, operator-measured.** No ResourceQuota
   exists in `apps` ("No resources found"); the node has 12 logical CPUs and sat at 12% CPU / 9% memory
   at measurement. No trimming was needed and no quota was raised; D8/D10 were amended on their own
   merits (operator review), see their rows.
1. Generate the API key, write `apply/10-secrets/jev-secrets.yaml` through the staged-sops flow
   (D11), list it in that directory's `kustomization.yaml` — an unlisted Secret builds fine and
   is silently never applied.
2. Run the workflow once; pin the resulting digest in the manifest (step 2 of §4).
3. `git add -A && make check` before the commit, per the repo's own rule.
4. Post-deploy proof, in this order, because each one falsifies a different claim:
   `curl https://jev.titan.arrieta.eu/health` answers 200 without a key (proves the app is up and
   `/health` is public by design); the same call to `/v1/systemone` **without** a key answers 401
   (proves D3's enforcement is actually on — this is the check the gate cannot do); with the key,
   a real request answers with probabilities; and `http://jev.titan.arrieta.eu/` is refused or
   unserved (proves the pin took).

## 7. Not proven

The cluster was unreachable from this laptop (titan's API timed out), so all of the following
are open and each is assigned a step above rather than smoothed over:

- ~~**`apps` ResourceQuota headroom** for D10's numbers~~ — **resolved 2026-12-06**: no ResourceQuota
  exists in `apps`; step 0 done, nothing to fit.
- ~~**Node logical-CPU count** vs D8's `--threads 4`~~ — **resolved 2026-12-06**: 12 logical CPUs;
  D8 amended to `--threads 2` on traffic grounds, not CPU-count grounds.
- ~~**The release binary's libc linkage.**~~ — **resolved 2026-12-09**: the release tarball's `jev`
  was read with `readelf` — `NEEDED` satisfied by `debian:bookworm-slim`'s own layer, `RUNPATH`
  `$ORIGIN` — so the base is correct by measurement, not by the `ldd` step the `Containerfile`
  comment claimed exists. That comment asserted a workflow step which does not exist and has
  since been rewritten to name `readelf` as the method actually used.
- ~~**`JEV_API_KEY` behaviour read from the README, not the source**~~ — **measured 2026-12-10**:
  `POST /v1/systemone` with no key returns 401, with a deliberately wrong key also 401, and with
  the real key 200 plus a probability in `answers`. The negative control matters — it proves the
  server checks the key rather than refusing the route. §6 step 4 is done.
- **The HF revision digest and upstream release tag to pin** — chosen at implementation time and
  recorded in the manifest comment then; this spec deliberately names no version it has not
  verified exists in the form the build needs.
- ~~**GHCR `GITHUB_TOKEN` push permission**~~ — **resolved**: `jev-image.yml` has pushed from
  `main` since, and its prune ran fail-closed without deleting the pinned digest.
