# jev deployment — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deploy jev (jevos, the CPU-only yes/no decision API) to titan at `jev.titan.arrieta.eu`, public with a bearer API key, image built in this repo and pinned by digest.

**Architecture:** One pod in namespace `apps` running a self-built GHCR image with the ~700 MB OpenVINO model baked in; ClusterIP Service on 8017; Ingress on the existing wildcard cert, pinned `websecure`, no Traefik middleware — auth is jev's native `JEV_API_KEY`. A build workflow pushes the image and prunes unpinned GHCR versions under a keep-set computed from the tree.

**Tech Stack:** k3s + Flux GitOps (kustomize tree), GitHub Actions + GHCR, sops/age secrets, python3 gate scripts.

**Spec:** `docs/superpowers/specs/2026-12-06-jev-design.md` (decisions D1–D13 cited throughout). Issue: #360.

## Global Constraints

- Repo is **public**: no credentials, no concrete public IPv4 anywhere (spec §4).
- No attribution trailers in commit messages (AGENTS.md).
- Secrets only in `apply/10-secrets/`, sops-encrypted, `stringData` never `data`; stage plaintext under `apply/10-secrets/` (git-ignored `.staging.*` names), encrypt to the staged path in place, confirm non-empty, then it is already at its destination (spec D11).
- `git add -A` **before** `make check` (leak-check reads the index). On this macOS laptop `make validate` fails with `xargs: command line cannot be assembled, too long` on clean `origin/main` too — a known environmental failure; run `make check-ci` (the keyless gates) plus an explicit `sops -d` decrypt check of any new Secret, and say so in the report rather than claiming `make check` passed.
- Image pinned **by digest**, never tag (spec D6).
- Every task that touches the tree ends with the gates for what it touched passing, then a commit. Pushes, PRs and merges each need explicit operator confirmation (AGENTS.md).

## Review Focus

Things the spec implies but no single task's test exercises — each is pinned to an owning task below:

1. **`--host` must be `0.0.0.0`, not the default `127.0.0.1`** — a pod binding localhost is unreachable through the Service and looks like a network fault. Pinned by Task 4's manifest review step.
2. **Model load time at boot vs probes** — readiness on `/health` must not kill the pod mid-load; liveness must not fire before the model is up. Pinned by Task 4's probe values + Task 6's first-boot check.
3. **Key rotation needs a pod restart** — a changed Secret does not restart a pod consuming it via env; the manifest comment must say so (the `llm` file records the same trap). Pinned by Task 4's comment requirement.
4. **GHCR package/versions API shape** — the cleanup job's endpoints (`repos/.../packages`) are verified on first run, not assumed; a wrong endpoint fails the *cleanup* job while the build succeeded, which reads as "image built, storage never reclaimed". Pinned by Task 3's first-run verification step.
5. **Quota trimming changes D10's numbers everywhere at once** — resources in the manifest, the CPU limit vs `--threads`, and the workflow's assumptions must move together. Pinned by Task 1 gating Task 4.

---

### Task 1: Cluster preflight — quota and node CPU (spec D8, D10, §6 step 0)

**Files:**
- None committed. Output: two measured numbers that Task 4 consumes.

**Interfaces:**
- Produces: `QUOTA_HEADROOM_OK` (yes/no for `1Gi` request / `2Gi` limit / `2` CPU request / `4` CPU limit in `apps`), `NODE_THREADS` (logical CPU count of the single node).
- **Result (2026-12-06, operator-measured):** `QUOTA_HEADROOM_OK` = yes — no ResourceQuota exists in `apps` at all. `NODE_THREADS` = 12 (node at 12% CPU / 9% memory). Separately, operator review amended D8/D10 on traffic grounds: `--threads 2`, CPU `500m` request / `2` limit, memory unchanged. Task 4 uses the amended numbers.

- [ ] **Step 1: Ask the cluster.** titan's API was unreachable from this laptop on 2026-12-06 (LAN address timed out), so this task may need the operator's terminal or a working kubecontext. Hand the operator this checklist — they drive:

  ```
  kubectl -n apps describe resourcequota
  kubectl get nodes -o custom-columns='NAME:.metadata.name,CPU:.status.capacity.cpu,MEM:.status.capacity.memory'
  kubectl top nodes
  ```

- [ ] **Step 2: Compare against spec D10/D8.** Headroom for `1Gi`/`2Gi` memory and `2`/`4` CPU; `NODE_THREADS` ≥ 4.

- [ ] **Step 3: Decide, do not smooth.**
  - Headroom insufficient → trim requests/limits **and** `--threads` together (spec Review Focus 5), record the new numbers, and note the amendment in the commit that carries Task 4. Do **not** raise the quota as a convenience (spec §6 step 0).
  - `NODE_THREADS` < 4 → `--threads` = `NODE_THREADS`, CPU limit = same number.
  - Cluster unreachable and operator unavailable → **stop**; Tasks 2–3 may proceed (they don't touch the cluster), Task 4 is blocked.

---

### Task 2: API key Secret (spec D11)

**Files:**
- Create: `scripts/setup-jev-secrets.sh`
- Create (by running the script): `apply/10-secrets/jev-secrets.yaml`
- Modify: `apply/10-secrets/kustomization.yaml` (add the listing line)

**Interfaces:**
- Produces: Secret `jev-secrets` in namespace `apps` with key `JEV_API_KEY` — Task 4's Deployment consumes exactly this name and key.

- [ ] **Step 1: Write the minting script.** Model: `scripts/setup-mealie-secrets.sh` — same skeleton (bash, `set -euo pipefail`, trap-cleaned staging, nothing prints a value, fingerprint instead), one value instead of three, no template. Full content:

> **Amended in review 2026-12-09 (the #377 review pass), and the block below is history.** The shipped
> `scripts/setup-jev-secrets.sh` no longer tells the operator that a manual restart is THE rotation
> step: the Deployment gained `reloader.stakater.com/auto` in review, so the refuse-to-clobber message
> now names Reloader as the automatic path and demotes `kubectl -n apps rollout restart deploy/jev`
> to the fallback. **The script file is the authority over this copy; do not write this block verbatim
> over it.**

```bash
#!/usr/bin/env bash
# Mint jev's API key and write it to apply/10-secrets/jev-secrets.yaml.
#
# RUN IT, DON'T READ IT INTO A SHELL. The operator's login shell is fish; this file's
# bash-isms are deliberate and the shebang is the interpreter. Model: setup-mealie-secrets.sh.
#
# ONE VALUE, NOT A SET: unlike llm's two literal keys there is no history here to
# preserve (spec 2026-12-06-jev-design.md D11). The key is consumed by namespace
# `apps` via secretKeyRef; jev requires Authorization: Bearer <key> on every route
# but /health when JEV_API_KEY is set.
#
# NOTHING PRINTS THE VALUE. What you see is a truncated SHA-256 of the file.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO"

DEST=apply/10-secrets/jev-secrets.yaml
STAGE=apply/10-secrets/.staging.jev-secrets.yaml
KEY=${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}

trap 'rm -f "$STAGE"' EXIT

for tool in sops python3; do
  command -v "$tool" >/dev/null || { echo "FAIL: $tool not on PATH"; exit 1; }
done
[ -f "$KEY" ] || { echo "FAIL: no age key at $KEY - set SOPS_AGE_KEY_FILE to the file holding the titan-k8s private key"; exit 1; }
export SOPS_AGE_KEY_FILE="$KEY"

if [ -f "$DEST" ]; then
  echo "FAIL: $DEST already exists and would be replaced with a NEW key."
  echo "Consumers holding the old key would start getting 401. Re-run with FORCE=1 if that"
  echo "is what you want, and restart the jev pod in the same change: a changed Secret does"
  echo "not restart a pod that reads it via env (spec §2 D11 comment; llm.yaml records the trap)."
  [ "${FORCE:-0}" = "1" ] || exit 1
fi

JEVKEY=$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')

# Staging lives under apply/10-secrets/ and the name is git-ignored by pattern: sops picks
# its recipients from the file's own path, not from your intent (AGENTS.md).
JEVKEY="$JEVKEY" STAGE="$STAGE" python3 - <<'PY'
import os, yaml
yaml.safe_dump({
    "apiVersion": "v1", "kind": "Secret",
    "metadata": {"name": "jev-secrets", "namespace": "apps"},
    "type": "Opaque",
    # stringData, never data: a sops ciphertext is not base64 and the API server refuses
    # the undecrypted tree on server-side dry-run (AGENTS.md secrets rule).
    "stringData": {"JEV_API_KEY": os.environ["JEVKEY"]},
}, open(os.environ["STAGE"], "w"), sort_keys=False, width=100)
PY

# sops matches creation rules against the path you hand it (AGENTS.md): encrypt the staged
# path in place, confirm non-empty, then move. The redirect-then-encrypt shape truncates the
# destination before sops can complain.
sops --encrypt --in-place "$STAGE"
[ -s "$STAGE" ] || { echo "FAIL: encrypted staging file is empty - not moving anything"; exit 1; }
mv "$STAGE" "$DEST"
echo "wrote $DEST  (fingerprint $(python3 -c "import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest()[:12])" "$DEST"))"

cat <<'DONE'

Done. One file, one key, encrypted.

Still to do, in order:
  1. List it in apply/10-secrets/kustomization.yaml - an unlisted Secret builds fine and
     is silently never applied (make secrets-placement is the guard).
  2. make check-ci   (and a `sops -d apply/10-secrets/jev-secrets.yaml | grep -c JEV_API_KEY`
     that prints 1 - the count, never the value).
DONE
```

- [ ] **Step 2: Make it executable and verify it refuses to clobber.**

Run: `chmod +x scripts/setup-jev-secrets.sh && scripts/setup-jev-secrets.sh; echo rc=$?`
Expected: it fails on the missing age key or mints (on the operator's machine with the key). On a laptop without the key: `rc=1` with the age-key FAIL line.

- [ ] **Step 3: Run it where the age key exists** (operator machine, `titan-k8s` key, not the titan host key). Confirm the fingerprint line prints. Do not paste any decrypted value anywhere.

- [ ] **Step 4: List the Secret.** In `apply/10-secrets/kustomization.yaml`, append under `resources:` with a one-line comment:

```yaml
  # jev's bearer API key, consumed by the jev Deployment in namespace apps via secretKeyRef
  # (apply/50-apps/jev/jev.yaml). Unlisted here it would build green and never be applied.
  - jev-secrets.yaml
```

- [ ] **Step 5: Gates.**

Run: `make secrets-placement && make secret-refs`
Expected: both pass. (`secret-refs` will not yet see a consumer — Task 4 adds it; it passing now means nothing is broken.)
Run: `sops -d apply/10-secrets/jev-secrets.yaml | grep -c JEV_API_KEY`
Expected: `1` — the key exists, the value never printed.

- [ ] **Step 6: Commit.**

```bash
git add -A && make check-ci
git commit -m "feat(secrets): jev API key, sops-encrypted, one stringData key (#360)"
```

---

### Task 3: Image recipe and build workflow (spec D4, D5, D6, D7)

> **Amended after PR #361 review (pre-merge):** the Step 2–3 embedded blocks below were the final
> committed content as of #361, and ten fixes went in after the first drafts: (1) the downloads
> keep their release asset names — `SHA256SUMS.txt` lists asset names, so renamed downloads
> (`jev.tar.gz` / `model.zip`) would have failed `sha256sum -c` on every build, confirmed
> against the live sums file 2026-12-06; (2) both greps must find their line — a release
> that drops or renames either asset fails the build instead of verifying half of it;
> (3) the workflow derives its tag from `ARG JEV_VERSION` instead of hardcoding `jevos-v5`,
> so the tag cannot drift from the recipe; (4) cleanup paginates both listings and
> snapshots the version list before deleting, so >100 versions are covered and
> offset-shift cannot skip entries; (5) the concurrency group is workflow-wide, not
> per-ref, so a branch dispatch and a main build cannot run at once and delete each
> other's just-built digest; (6) the keep-set pipeline tolerates `jev.yaml` not existing
> yet — `grep` exits 1 on no match, and under `pipefail` that killed the cleanup step on
> the first run against main (run 47683774966) before jev.yaml's PR had landed; and (7)
> cleanup authenticates its `gh api` calls with a **classic** PAT in repo secret
> `GHCR_TOKEN` (scopes `read:packages` + `delete:packages`), not `GITHUB_TOKEN`, and
> fails loudly when the secret is unset; and (8) the versions and delete calls address the
> package by its URL-encoded **name** (`k8s-titan%2Fjev`), not its numeric id — the id in
> the name slot is a valid route asking for a package literally named "17663797", which is
> the 404 "Package not found." that killed runs 47687138937 and 47688554952 even with a
> perfectly-scoped token. Measured 2026-12-06 by a throwaway probe
> branch (runs 47685638902, 47685814394, 47685958131): `GITHUB_TOKEN` gets HTTP 400
> on `users/<owner>/packages` and `user/packages` and 404 on the repo-linked listing,
> while ghcr.io's registry API — which the token can read — answers manifest DELETE
> with 405 UNSUPPORTED. Listing is the only route to version ids, so a PAT is
> unavoidable; fine-grained PATs do not work because the packages REST API accepts
> classic tokens only. Round 4 (run 47688427259) proved the classic PAT itself is
> correct — HTTP 200 with `x-oauth-scopes: delete:packages, read:packages` on every
> listing call — and round 5 (run 47689086268) isolated fix (8): the unencoded name
> gets a bare "Not Found" (route mismatch), the encoded name gets 200 with the
> versions. Then fix (9), after run 47697956715 came back green but kept all 15
> versions and deleted nothing: the round 6 probe (run 47699169643) dumped the real
> version payload — there is no `package_version` key, `.name` **is** the manifest
> digest, and the tags live at `.metadata.container.tags`. A tab is IFS-whitespace,
> so the always-empty `.package_version` field collapsed the row's empty middle field
> into one delimiter, shifted the digest into the version column and left the digest
> column empty — and `grep -qF ""` matches every line. The TSV is now id, `.name`,
> tags: two always-present fields that cannot collapse — and the loop refuses an
> empty digest loudly instead of guessing. Then fix (10), after the first run whose deletion
> actually worked (run 48012909835) left the tag it kept unpullable: GHCR lists an OCI index's
> children as versions of their own, so keeping the index and deleting `9f6e4520`, its only
> `linux/amd64` child, produces a tag that lists, resolves, and fails `docker pull` with
> `manifest unknown`. The keep-set is now closed over the registry graph, and a manifest the
> registry will not describe fails the job instead of being read as childless.

**Files:**
- Create: `apply/50-apps/jev/Containerfile`
- Create: `.github/workflows/jev-image.yml`

**Interfaces:**
- Produces: image `ghcr.io/javierarrieta/k8s-titan/jev:<version>` in GHCR; the workflow prints `digest=sha256:...` — Task 4 pins exactly that digest.
- Consumes: nothing from Tasks 1–2.

- [x] **Step 1: Pin the inputs.** Upstream latest release as of 2026-12-06 is `jevos-v5` (assets `jev-linux-x64.tar.gz`, `jevos-v5-openvino-int8.zip`, `SHA256SUMS.txt`). **Refinement of spec §7:** take the model from the release zip, not the HF repo — same model, but the release publishes `SHA256SUMS.txt`, so the checksum verification has an official source and one tag pins binary and model together. Record this refinement in the commit message.

- [x] **Step 2: Write the Containerfile.** Full content (base choice and tarball layout are verified in Step 5, not assumed):

```dockerfile
# jev (jevos) decision API - recipe for apply/50-apps/jev/jev.yaml.
# Spec: docs/superpowers/specs/2026-12-06-jev-design.md D4/D5.
# Pinned inputs (spec §7, chosen 2026-12-06): upstream release jevos-v5, both assets
# verified against the release's own SHA256SUMS.txt.
#
# BUMPING THE VERSION means editing ARG JEV_VERSION here - the workflow derives its
# tag from this ARG, so the tag cannot drift. The model asset name follows
# ${JEV_VERSION}-openvino-int8.zip; if an upstream release breaks that convention the
# curl or the grep fails loudly, never silently.
#
# The downloads keep their RELEASE names (curl -O): SHA256SUMS.txt lists the asset
# names (`<hash> *<name>`, verified against the live release 2026-12-06), so
# `sha256sum -c` only passes when the on-disk name matches what the sums file names.
# The first draft renamed them to jev.tar.gz / model.zip, which would have failed the
# checksum step on every build.
#
# debian-slim, NOT alpine: OpenVINO-built binaries need glibc (spec §7). The first
# build verifies this with ldd rather than trusting it - see the workflow's probe step.
FROM debian:bookworm-slim AS fetch
ARG JEV_VERSION=jevos-v5
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates unzip \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
RUN MODEL_ASSET="${JEV_VERSION}-openvino-int8.zip" \
 && curl -fsSL -O "https://github.com/feder-cr/jev/releases/download/${JEV_VERSION}/jev-linux-x64.tar.gz" \
 && curl -fsSL -O "https://github.com/feder-cr/jev/releases/download/${JEV_VERSION}/${MODEL_ASSET}" \
 && curl -fsSL -O "https://github.com/feder-cr/jev/releases/download/${JEV_VERSION}/SHA256SUMS.txt" \
 && { grep -F 'jev-linux-x64.tar.gz' SHA256SUMS.txt && grep -F "$MODEL_ASSET" SHA256SUMS.txt; } > selected.txt \
 && sha256sum -c selected.txt \
 && rm selected.txt \
 && tar -xzf jev-linux-x64.tar.gz \
 && unzip -q "$MODEL_ASSET" -d unzipped \
 && rm jev-linux-x64.tar.gz "$MODEL_ASSET"

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends libgomp1 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -r -u 10001 -d /nonexistent jev
COPY --from=fetch /src/jev/ /opt/jev/
COPY --from=fetch /src/unzipped/model/ /opt/jev/model/
USER 10001
EXPOSE 8017
# serve args live in the Deployment (the tree's convention is explicit args in the manifest),
# so the image ships a bare entrypoint and no CMD opinions.
ENTRYPOINT ["/opt/jev/jev"]
```

Notes baked into the file on purpose: `libgomp1` is the usual OpenVINO runtime dep — the first build's probe step (§7 linkage) is where a wrong guess surfaces; the unzip is `unzip` in the fetch stage only, so the final image carries no unpacking tools; the model zip's own top-level `model/` directory lands at `/src/unzipped/model` (README: "unzips to a `model/` directory"); the binary path `/opt/jev/jev` assumes the tarball's `jev/` directory layout from the README quickstart — Step 5 verifies. One `ARG JEV_VERSION`, declared once: repeating it without a default after the first RUN silently resets the value to empty and the download URLs come out broken.

- [x] **Step 3: Write the workflow.** Full content — build, digest output, then the D7 cleanup job with the keep-set read from the tree:

> **Amended in review 2026-12-09 (the #377 review pass), and the block below is history.** The shipped
> `.github/workflows/jev-image.yml` gained a fail-closed prune guard that this copy does not carry: it
> reads main's manifest on its own into `MAIN_KEEP` — deliberately **not** the union `KEEP` a few lines
> above, which cannot see main's read come back empty while the working tree's succeeds — and the step
> exits 1 when main carries `apply/50-apps/jev/jev.yaml` but yields no digest. The two sentences below,
> of which the last begins "An empty keep-set is legitimate", are the rule that guard retired.
> **The workflow file is the authority over this copy; do not write this block verbatim over it.**

```yaml
name: jev image

# Builds ghcr.io/javierarrieta/k8s-titan/jev from apply/50-apps/jev/Containerfile and
# prunes unpinned versions (spec 2026-12-06-jev-design.md D7). Manual dispatch is the
# primary trigger: the first run has to happen before any manifest can pin a digest.
#
# The push filter names the Containerfile and this file only, NOT the whole
# apply/50-apps/jev/ directory: a pin-move PR that edits just jev.yaml must not
# trigger a rebuild — the digest it pins already exists in the registry.
on:
  workflow_dispatch:
  push:
    branches: [main]
    paths:
      - 'apply/50-apps/jev/Containerfile'
      - '.github/workflows/jev-image.yml'

permissions:
  contents: read
  packages: write

# ONE group for all refs, not per-ref: a feature-branch dispatch and a push-to-main
# build would otherwise run concurrently, both push the same tag, and one run's
# cleanup could delete the digest the other run just built — which the next PR is
# about to pin. Builds are rare; serialization costs nothing.
concurrency:
  group: ${{ github.workflow }}
  cancel-in-progress: false

jobs:
  build:
    name: Build and push
    runs-on: ubuntu-latest
    outputs:
      digest: ${{ steps.build.outputs.digest }}
    steps:
      - uses: actions/checkout@v4
      - id: meta
        name: Derive the tag from the Containerfile
        # The tag is single-sourced from ARG JEV_VERSION so a version bump cannot
        # leave the tag naming the wrong build; a missing ARG fails here, loudly.
        run: |
          set -euo pipefail
          TAG=$(grep -oE '^ARG JEV_VERSION=.+$' apply/50-apps/jev/Containerfile | cut -d= -f2)
          [ -n "$TAG" ] || { echo "FAIL: no ARG JEV_VERSION in apply/50-apps/jev/Containerfile"; exit 1; }
          echo "tag=$TAG" >> "$GITHUB_OUTPUT"
      - uses: docker/setup-buildx-action@v3
      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}
      - id: build
        uses: docker/build-push-action@v6
        with:
          context: apply/50-apps/jev
          file: apply/50-apps/jev/Containerfile
          push: true
          tags: ghcr.io/javierarrieta/k8s-titan/jev:${{ steps.meta.outputs.tag }}
      - name: Record the digest in the run summary
        # steps.build.outputs.digest is what the pin-move PR consumes; this puts the
        # same digest where a human sees it without opening job logs.
        run: |
          {
            echo "### jev image built"
            echo ""
            echo 'Pin this digest in `apply/50-apps/jev/jev.yaml`:'
            echo ""
            echo '```'
            echo "${{ steps.build.outputs.digest }}"
            echo '```'
          } >> "$GITHUB_STEP_SUMMARY"

  # THE KEEP-SET IS READ FROM THE TREE, NOT A COUNTER (spec D7). The manifests pin the
  # image BY DIGEST, so naive "keep last N" retention can delete the exact version the
  # tree runs and a restore from git then pulls a digest that no longer exists. Do not
  # "simplify" this job into a count.
  cleanup:
    name: Prune unpinned versions
    needs: build
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - name: Compute keep-set and delete the rest
        env:
          # NOT GITHUB_TOKEN, measured 2026-12-06 (probe runs 47685638902, 47685814394,
          # 47685958131): the Actions token is rejected by every package-listing
          # endpoint - HTTP 400 on users/<owner>/ and user/, 404 on the repo-linked
          # one - and ghcr.io's registry API, which the token CAN read (tags/list and
          # HEAD manifests answer 200), refuses DELETE with 405 UNSUPPORTED. Listing is
          # the only route to version ids, so cleanup authenticates with a classic PAT
          # (scopes read:packages + delete:packages) in repo secret GHCR_TOKEN. Build
          # and push keep GITHUB_TOKEN via permissions: packages: write; only the three
          # gh api calls below use the PAT. Fine-grained PATs do not work: the packages
          # REST API accepts classic tokens only.
          GH_TOKEN: ${{ secrets.GHCR_TOKEN }}
          JUST_BUILT: ${{ needs.build.outputs.digest }}
        run: |
          set -euo pipefail
          # Fail on the cause, not on a confusing 401 from gh: an unset or renamed
          # secret arrives here empty.
          [ -n "$GH_TOKEN" ] || { echo "FAIL: repo secret GHCR_TOKEN is not set - mint a classic PAT with scopes read:packages + delete:packages and: gh secret set GHCR_TOKEN --repo ${{ github.repository }}"; exit 1; }
          # Digests the tree names: at the triggering commit, and at origin/main. They
          # differ exactly when this run is part of a pin-move PR, and both must survive.
          # origin/main is the cached ref - the checkout has it; no fetch needed.
          # `|| true` guards the PIPELINE, not the reads: until the follow-up PR lands
          # there is no jev.yaml anywhere, the reads print nothing, and grep exits 1 on no
          # match — under pipefail that fails the assignment and kills the step before a
          # single line prints (run 47683774966, first run on main, 2026-12-06). An empty
          # keep-set is legitimate: the just-built digest is then the only thing to keep.
          KEEP=$( { git show "origin/main:apply/50-apps/jev/jev.yaml" 2>/dev/null || true; \
                    cat apply/50-apps/jev/jev.yaml 2>/dev/null || true; } \
                  | grep -oE 'sha256:[0-9a-f]{64}' | sort -u || true )
          # printf on one line: a literal continuation line inside a run: | block would
          # start at column 0 and end the block scalar (this is how the first draft broke).
          KEEP="$(printf '%s\n%s' "$KEEP" "$JUST_BUILT")"
          # The namespace is a USER account (ghcr.io/javierarrieta/...), not an org: the
          # listing endpoint is users/<owner>/packages, not repos/.../packages and not
          # orgs/.... OWNER is derived, never hardcoded, so a repo rename cannot strand it.
          OWNER=${{ github.repository_owner }}
          PKG_NAME=k8s-titan/jev
          # --paginate: the account may hold more container packages than one page holds.
          # first(...) // empty, NOT `| head -1`: head exits after the first line, gh
          # gets SIGPIPE writing the rest, and pipefail turns that into a step failure
          # on a package that exists.
          PKG=$(gh api --paginate "users/${OWNER}/packages?package_type=container" \
                  --jq 'first(.[] | select(.name=="k8s-titan/jev") | .id) // empty')
          [ -n "$PKG" ] || { echo "FAIL: package k8s-titan/jev not found - check the image name"; exit 1; }
          # The versions and delete routes take the package NAME in the path, and the
          # packages API requires its slash URL-encoded as %2F. Passing the numeric
          # package id there asks for a package literally named "17663797": a valid
          # route, no such package, and the 404 "Package not found." that killed runs
          # 47687138937 and 47688554952. The unencoded name is a different failure -
          # the route does not match and the API answers a bare "Not Found" (probe
          # round 5: E1 unencoded 404, E2 encoded 200 with 12 versions). PKG stays as
          # the existence check: it proves the token can see the package at all.
          PKG_NAME_ENC="${PKG_NAME//\//%2F}"
          # CLOSE THE KEEP-SET OVER THE REGISTRY GRAPH, NOT JUST OVER THE LISTING.
          # GHCR lists every manifest an OCI index references as a version of its own,
          # and buildx pushes exactly that shape: the platform manifest and the
          # attestation manifest sit in the listing as separate rows next to the index
          # that names them. Keeping only the index therefore protects one row and
          # deletes what the index points at - the tag still lists, still resolves to a
          # digest, and fails to pull with "manifest unknown". Measured 2026-12-08 on
          # run 48012909835, the first run whose deletion actually worked: it kept
          # sha256:b5deb620 (tag jevos-v5) and deleted sha256:9f6e4520, its only
          # linux/amd64 child, and its attestation sha256:bb54f8d5. The tag has been
          # unpullable ever since and every prune since would repeat it.
          # So the keep-set is the rows the tree names, closed under the index graph.
          # Transitive because a multi-platform build nests index over index; three
          # rounds covers any shape buildx emits today, and a round that discovers
          # nothing closes the set early.
          KEEP_FILE=jev-keep.txt
          printf '%s\n' "$KEEP" | grep -oE 'sha256:[0-9a-f]{64}' | sort -u > "$KEEP_FILE" || true
          # The backstop. An empty keep-set deletes every version this package ever had,
          # including the one just built. It cannot happen while JUST_BUILT is set - and
          # "cannot happen" is what each of the last three rounds of this job said about
          # its own failure mode.
          [ -s "$KEEP_FILE" ] || { echo "FAIL: keep-set is empty - refusing to prune anything"; exit 1; }
          # Registry auth is a second and different authenticator: the packages REST API
          # above is gh plus the classic PAT; the registry below needs a bearer token from
          # ghcr.io's own token endpoint, scoped to this repository for pull.
          # No -f here on purpose: a refused token must land in the guard below with its
          # explanation, not die as a bare `curl: (56)` from inside a command
          # substitution - the same reason this job already checks GH_TOKEN is non-empty
          # before it lets gh make its first call.
          REG_TOKEN=$(curl -sS -u "${OWNER}:${GH_TOKEN}" \
                        "https://ghcr.io/token?service=ghcr.io&scope=repository:${OWNER}/${PKG_NAME}:pull" \
                      | jq -r '.token // .access_token // empty' || true)
          [ -n "$REG_TOKEN" ] || { echo "FAIL: ghcr.io refused a pull token for ${OWNER}/${PKG_NAME} - without it there is no way to tell an index from a plain manifest, and that is the one question this step must not guess"; exit 1; }
          # Broad Accept on purpose: the registry answers with whatever the digest
          # actually is and jq decides. A plain image manifest has no .manifests and so
          # contributes no children - the correct answer, not a miss.
          MANIFEST_ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
          cp "$KEEP_FILE" jev-todo.txt
          for _round in 1 2 3; do
            [ -s jev-todo.txt ] || break
            : > jev-new.txt
            while IFS= read -r D; do
              [ -n "$D" ] || continue
              # "The registry says this manifest is not here" and "the registry did not
              # answer" are different facts and only one of them is evidence. 404 means
              # absent, and an absent manifest has no children to protect - tolerating it
              # is what keeps a digest some earlier prune already deleted from bricking
              # this job forever. Anything else (5xx, timeout, a PAT that stopped working)
              # is not evidence at all, and the only safe reading of an unreadable
              # manifest is that it might have children. The Accept list covers every
              # image-manifest and index type either ecosystem has shipped, because a
              # registry answers 404 for a manifest that EXISTS but whose type it was
              # not told to serve - that is the one way this branch could lie.
              CODE=$(curl -sS -o jev-manifest.json -w '%{http_code}' \
                       -H "Authorization: Bearer ${REG_TOKEN}" -H "Accept: ${MANIFEST_ACCEPT}" \
                       "https://ghcr.io/v2/${OWNER}/${PKG_NAME}/manifests/${D}" || echo 000)
              case "$CODE" in
                200) jq -r '.manifests[]?.digest // empty' jev-manifest.json >> jev-new.txt ;;
                404) echo "note: ${D} is not in the registry, so nothing is protected beneath it" ;;
                *) echo "FAIL: ghcr.io answered $CODE for kept manifest ${D} - refusing to prune rather than guess it is childless" >&2; exit 1 ;;
              esac
            done < jev-todo.txt
            sort -u jev-new.txt -o jev-new.txt
            # What this round found that was not already kept; empty means the set is closed.
            comm -13 "$KEEP_FILE" jev-new.txt > jev-todo.txt
            sort -u "$KEEP_FILE" jev-new.txt -o "$KEEP_FILE"
          done
          echo "keep-set, closed over index children:"; cat "$KEEP_FILE"
          # Snapshot the versions BEFORE deleting any: gh pagination is offset-based, so
          # deleting while listing shifts the pages and can skip versions. per_page=100
          # plus --paginate covers the whole set, not just the first page.
          # The TSV is id, NAME (the manifest digest), tags - read off the real payload
          # (probe round 6, run 47699169643): the version object carries NO
          # package_version key, .name IS the required manifest-digest field, and tags
          # live at .metadata.container.tags. The previous jq emitted .package_version
          # (always null -> empty middle field) plus the digest in field three, and a
          # tab is IFS-whitespace: runs of tabs collapse to one delimiter, so the empty
          # middle field shifted the digest into VERSION and left DIGEST empty - and
          # grep -qF "" matches every line, a silent keep-everything no-op (run
          # 47697956715: 15 versions kept, 0 deleted, job green). Two always-present
          # fields cannot collapse, and the loop refuses an empty digest loudly instead.
          gh api --paginate "users/${OWNER}/packages/container/${PKG_NAME_ENC}/versions?per_page=100" \
            --jq '.[] | [.id, .name, ((.metadata.container.tags // []) | join(","))] | @tsv' \
            > jev-versions.tsv
          while IFS=$'\t' read -r VID DIGEST TAGS; do
              [ -n "$DIGEST" ] || { echo "FAIL: version $VID has no digest in .name - the payload shape changed again"; exit 1; }
              if grep -qF -- "$DIGEST" "$KEEP_FILE"; then
                echo "keep  version $DIGEST [tags: ${TAGS:-none}]"
              else
                echo "delete version $DIGEST [tags: ${TAGS:-none}]"
                gh api -X DELETE "users/${OWNER}/packages/container/${PKG_NAME_ENC}/versions/$VID"
              fi
            done < jev-versions.tsv
```

Two of the three first-run questions (Review Focus 4) are now answered by measurement, not assumption (2026-12-06, probe runs 47685638902, 47685814394, 47685958131): the `users/<owner>/packages` endpoint shape is right for a user-namespace image **but only for a classic PAT** — `GITHUB_TOKEN` gets HTTP 400 there, 404 on the repo-linked listing, and cannot DELETE at all because ghcr.io's registry API refuses manifest deletion with 405 UNSUPPORTED. That is amendment (7): repo secret `GHCR_TOKEN`. The third question — the digest field name in the version metadata — was answered by the round 6 probe (run 47699169643) and is fix (9): the payload has no `package_version` key, `.name` **is** the manifest digest (the REST schema marks it required, and the documented `container_metadata.config.digest` never existed here), and the tags live at `.metadata.container.tags`. The TSV now carries id, `.name`, tags — and the loop fails loudly on an empty digest, so a future payload-shape change cannot silently degrade back into keep-everything.

- [x] **Step 4: Commit.**

```bash
git add -A && make check-ci
git commit -m "ci(jev): image recipe and GHCR build+cleanup workflow (#360)"
```

> Steps 1–4 above were executed when the recipe and the workflow were written and the image first
> built; they are ticked on the evidence recorded at Step 5, not on a fresh measurement.

- [x] **Step 5: First run — this is the test.** Needs the branch pushed (operator confirmation per AGENTS.md), then dispatch:

```
gh workflow run jev-image.yml --ref <branch>
gh run watch
```

Expected: build green; the digest printed. On the first run also verify, from the build log or a local `docker run --rm <image> ldd /opt/jev/jev`: the binary resolves against glibc and the layout `/opt/jev/jev` + `/opt/jev/model/` is right (spec §7 linkage item). If the tarball layout differs, fix the `COPY` paths in the same commit and re-run — the checksum step already guarantees the bytes are the release's.

> **Settled 2026-12-08 by the PR #377 review loop, by measurement — and not by `docker run`, which was
> never run.** What this step actually demanded was two facts: that the binary resolves against glibc,
> and that the layout is `/opt/jev/jev` + `/opt/jev/model/`. Both were proven against the registry and
> the release assets instead, with the registry HTTP API, `readelf`, and a zip central-directory read:
>
> - `sha256:84dd09a9ab0215ed70ca7bdd2b1a87d9af99a26c4e8c5a18e0803d48560da91a` resolves as an OCI index
>   (HTTP 200); the tag `jevos-v5` resolves to that same digest; both index children are present; and
>   the `linux/amd64` child's config plus all four layer blobs return HTTP 200, including the 629 MB
>   model layer. So the prune did not break its children — unlike run `48012909835`, which is what
>   `fec241e` repaired.
> - **And a kubelet can pull it, which is the check that actually matters.** Those 200s were taken with
>   a scoped token and only prove the objects exist for the credential used. Re-run through the
>   standard anonymous GHCR token exchange with no credential at all, the index and the 629 MB layer
>   blob both return 200 — the same result as the production control
>   `ghcr.io/javierarrieta/portfolio-prism/frontend:v0.1.0-M7`, which likewise has no
>   `imagePullSecrets` anywhere in this tree. So spec §4's "the image is public" holds and the pod
>   needs no pull secret.
> - The release asset `jev-linux-x64.tar.gz` (jevos-v5) unpacks to `jev/jev` plus bundled
>   `libopenvino*.so` / `libtbb*.so`, so the Containerfile's `COPY --from=fetch /src/jev/` and the
>   `ENTRYPOINT ["/opt/jev/jev"]` name a path that exists.
> - The model asset's own central directory — read over an HTTP range request, without downloading the
>   630 MB — lists exactly `model/`, `model/model.json`, `model/openvino_model.bin`,
>   `model/openvino_model.xml`, `model/tokenizer.gguf`, `model/tokenizer.json`. So `unzip -d unzipped`
>   followed by `COPY --from=fetch /src/unzipped/model/` really does land `/opt/jev/model/` holding
>   the three files spec §1 names.
> - `readelf -d` on that binary: `RUNPATH` is `$ORIGIN` (plus a build-machine path that resolves to
>   nothing), and `NEEDED` is `libopenvino.so.2640` — bundled beside the binary, so `$ORIGIN` finds it
>   — plus `libstdc++.so.6`, `libgcc_s.so.1`, `libc.so.6`, `libm.so.6`, `libpthread`/`libdl`.
>   `debian:bookworm-slim` was pulled and its layer's file list grepped: it carries `libstdc++.so.6`
>   and `libgcc_s.so.1`, so the glibc linkage holds and the alpine-style failure the Containerfile
>   worried about does not apply.
>
> What this does **not** settle: that the process answers `/health` non-2xx until the model is loaded,
> that it enforces `JEV_API_KEY`, and whether `/health`'s model-file SHA-256 is cached at load or
> recomputed per request (the last is why the probes set `timeoutSeconds: 5` rather than the 1 s
> default). Those are Task 6's curls, and no offline check reaches them.

- [ ] **Step 6: Verify cleanup ran and kept the right things.** The GHCR package should now hold exactly the versions in the keep-set — and **post-#377 the keep-set is main's pin + the triggering commit's pin + the just-built digest, each closed over the index graph**, not "just the built one": the pre-#377 expectation this step was written with died the moment `jev.yaml` landed on `main` and the tree began naming a digest. Left unticked on purpose — it has not been re-verified since the tree started pinning, which is exactly what this step exists to check. Record this as the endpoint-shape verification for Review Focus 4.

---

### Task 4: Manifests, gate rows, listing (spec D1, D2, D3, D8, D9, D10) — one commit, so no commit exists where the gate is red

**Files:**
- Create: `apply/50-apps/jev/jev.yaml`
- Modify: `apply/50-apps/kustomization.yaml` (one line)
- Modify: `tools/ingress-auth-check.py` (two table rows)

**Interfaces:**
- Consumes: `jev-secrets`/`JEV_API_KEY` (Task 2); the digest from Task 3 Step 5; `QUOTA_HEADROOM_OK`/`NODE_THREADS` (Task 1).
- Produces: the deployed host; Task 6 verifies it.

- [x] **Step 1: Write `apply/50-apps/jev/jev.yaml`.** Replace `<DIGEST-FROM-TASK-3>` with the digest Task 3 printed — this is execution data, not a placeholder to ship; the manifest never merges with angle brackets in it. Full content:

```yaml
# jev.titan.arrieta.eu — jev (jevos), the CPU-only yes/no decision API.
# Design and the thirteen decisions: docs/superpowers/specs/2026-12-06-jev-design.md (#360).
#
# NO router.middlewares ANNOTATION, ON PURPOSE (spec D3, operator decision 2026-12-06):
# the bearer key is jev's own JEV_API_KEY, enforced by the app on every route but /health.
# The gate exemption lives in tools/ingress-auth-check.py's NOT_PROXY_GATED, which cites
# this file — "no middleware" on an apex host reads like an oversight without that row.
#
# THE websecure PIN IS LOAD-BEARING: this Traefik runs no HTTP->HTTPS redirect and :80 is
# published, so an unpinned router serves the bearer key in cleartext beside the HTTPS one
# (spec D3/§5; same call llm and investing-agent made). Asserted by PIN_REQUIRED.
#
# ROTATION: changing the Secret does NOT restart this pod — env-from-secret is read once at
# start. After a key rotation, `kubectl -n apps rollout restart deploy/jev` in the same
# change (llm.yaml records the same trap).
apiVersion: apps/v1
kind: Deployment
metadata:
  name: jev
  namespace: apps
  labels:
    app: jev
    app.kubernetes.io/name: jev
spec:
  replicas: 1
  # Recreate: a RollingUpdate would briefly run two pods, each loading the ~700 MB model
  # and each claiming --threads workers, doubling RAM and CPU on a single-node cluster for
  # no benefit — there is no volume to fight over, and one replica is the whole design.
  # (No ResourceQuota exists in apps — measured 2026-12-06 — so this is node pressure, not quota.)
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: jev
  template:
    metadata:
      labels:
        app: jev
        app.kubernetes.io/name: jev
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: jev
          # Pinned BY DIGEST (spec D6): the workflow's cleanup deletes unpinned versions,
          # so a tag pin could name a deleted one. Built from apply/50-apps/jev/Containerfile,
          # upstream release jevos-v5 (jev-linux-x64.tar.gz + jevos-v5-openvino-int8.zip,
          # verified against the release SHA256SUMS.txt) — spec §7.
          image: ghcr.io/javierarrieta/k8s-titan/jev@<DIGEST-FROM-TASK-3>
          # --host 0.0.0.0, NOT the 127.0.0.1 default: a localhost bind is unreachable
          # through the Service and reads like a network fault (Review Focus 1).
          # --threads 2, NOT the all-logical-CPUs default: single-node cluster, CPU is
          # shared with everything else, and traffic is ~1 request every few minutes
          # (spec D8 as amended 2026-12-06; matches the CPU limit below — Review Focus 5).
          # NOTE 2026-12-10: the shipped manifest gained `--warmup 0` after this copy was written.
          # The idle warm-up OOMKilled the pod ~5 min after readiness (upstream feder-cr/jev#46);
          # see Task 6 Step 3. **apply/50-apps/jev/jev.yaml is the authority over this copy.**
          args: ["serve", "--host", "0.0.0.0", "--port", "8017", "--threads", "2", "--model-dir", "/opt/jev/model"]
          env:
            - name: JEV_API_KEY
              valueFrom:
                secretKeyRef:
                  name: jev-secrets
                  key: JEV_API_KEY
          ports:
            - name: web
              containerPort: 8017
          # /health is unauthenticated by design (spec D9): readiness doubles as the
          # model-load gate — the process serves nothing until the model is in memory.
          # Liveness gets a slow start and generous failure budget so a slow load is not
          # a crash loop (Review Focus 2).
          readinessProbe:
            httpGet: {path: /health, port: 8017}
            periodSeconds: 10
            failureThreshold: 30
          livenessProbe:
            httpGet: {path: /health, port: 8017}
            initialDelaySeconds: 60
            periodSeconds: 30
            failureThreshold: 5
          # Spec D10 as amended 2026-12-06: no ResourceQuota exists in apps (measured),
          # and the CPU pair is sized for ~1 request every few minutes, not for throughput.
          resources:
            requests: {memory: 1Gi, cpu: 500m}
            limits: {memory: 2Gi, cpu: "2"}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
---
apiVersion: v1
kind: Service
metadata:
  name: jev
  namespace: apps
  labels:
    app: jev
spec:
  selector:
    app: jev
  ports:
    - name: web
      protocol: TCP
      port: 80
      targetPort: web
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: jev
  namespace: apps
  annotations:
    traefik.ingress.kubernetes.io/router.entrypoints: websecure
spec:
  ingressClassName: traefik
  rules:
    - host: jev.titan.arrieta.eu
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: jev
                port:
                  name: web
  tls:
    - hosts: [jev.titan.arrieta.eu]
      secretName: titan-tls
```

> **Amended in review 2026-12-09 (the #377 review pass); the block above is the manifest as first
> written.** Three behaviour-bearing deltas landed against the shipped file: (1) the Deployment carries
> `reloader.stakater.com/auto: "true"`, so a rotated `JEV_API_KEY` reaches the pod by itself and the
> header's rotation note names Reloader rather than a manual `kubectl rollout restart`; (2) a
> `startupProbe` on `/health` makes 300 s the single model-load budget and liveness lost its
> `initialDelaySeconds`, because the old pair disagreed (readiness 300 s, liveness ~180 s) and with
> `Recreate` and one replica that is a crash loop; all three probes carry `timeoutSeconds: 5` rather
> than the 1 s default. (3) The header marks the app-side bearer enforcement as a claim read from
> upstream's README, owed to Task 6 Step 1's 401. **`apply/50-apps/jev/jev.yaml` is the authority over
> this copy.**

`readOnlyRootFilesystem: true` is safe by construction: the model is read-only in the image, and the only writable state is the in-process cache (spec §1) — nothing writes to disk. If the first boot proves otherwise (a temp-dir demand), add an `emptyDir` at `/tmp`, do not drop the flag.

- [x] **Step 2: List the manifest.** In `apply/50-apps/kustomization.yaml`, add `jev/jev.yaml` under `resources:` with a one-line comment in the file's existing voice.

- [x] **Step 3: Watch the gate fail, then fix it.** Build first:

> **Executed 2026-12-08, two corrections to this task as written.** (1) The target is `make ingress-auth`,
> not `make ingress-auth-check` — there is no `-check` suffix on that target in the Makefile (the file
> is `tools/ingress-auth-check.py`, the target is `ingress-auth`). Both commands in Steps 3 and 5 below
> are corrected so the next executor does not run a target that does not exist. (2) The pin is
> `sha256:84dd09a9ab0215ed70ca7bdd2b1a87d9af99a26c4e8c5a18e0803d48560da91a`, the index pushed by run
> `48018730770` (2026-12-08, tag `jevos-v5`) — the repair run `fec241e` describes, not a digest
> `48012909835` printed before the prune broke its children. The TDD step did what it claims: the gate
> failed naming `apps/jev` before the two rows existed. (3) The redirect to `/tmp/jev-built.yaml` is
> gone from the command below: `make ingress-auth` builds its own stream from every stage dir (see the
> `ingress-auth` target in the Makefile) and reads no file, so the redirect was dead weight that read
> like a consumed artifact — and it built one stage while the gate needs all of them.

Run: `make ingress-auth`
Expected: **FAIL** naming `apps/jev` — "no `router.middlewares` and no entry in NOT_PROXY_GATED". This failure is the TDD step: it proves the gate reads the new Ingress and that the exemption must be written, not assumed.

- [x] **Step 4: Add the two gate rows** in `tools/ingress-auth-check.py`, citing each other (spec §5):

In `NOT_PROXY_GATED`:

```python
    ("apps", "jev"): "the app authenticates in-app: jev's own JEV_API_KEY bearer is required "
                     "on every route but /health (spec 2026-12-06-jev-design.md D3, operator "
                     "decision 2026-12-06; apply/50-apps/jev/jev.yaml). The rejected alternative "
                     "was the llm-style edge forwardAuth, which would duplicate the same key "
                     "into a second Secret and pod and leave jev unauthenticated behind a proxy.",
```

> The shipped row in `tools/ingress-auth-check.py` continues past this copy with the proof-owed
> sentences added in review (the enforcement is read from upstream's README, not its source, and the
> 401 in Task 6 Step 1 is the proof). That file is the authority.

In `PIN_REQUIRED`:

```python
    ("apps", "jev"): "its NOT_PROXY_GATED row makes the bearer key the gate; the cluster runs no "
                     "HTTP->HTTPS redirect, so an unpinned router serves the key in cleartext on "
                     ":80 (spec 2026-12-06-jev-design.md D3; same call llm and investing-agent made) "
                     "(apply/50-apps/jev/jev.yaml)",
```

- [x] **Step 5: Gates green.**

Run: `make ingress-auth && make kustomize-listing && make secret-refs && make namespace-check && make check-ci`
Expected: all pass. `secret-refs` now sees the `jev-secrets` consumer and the Task 2 Secret — the pair resolves. `ingress-auth` passes with both rows.

- [x] **Step 6: Commit** (one commit: manifests + listing + gate rows together, so no commit on the branch has a red gate):

```bash
git add -A && make check-ci
git commit -m "feat(apps): jev deployment, digest-pinned, app-side bearer auth, gate rows (#360)"
```

---

### Task 5: Push, PR, merge (operator-gated)

**Files:** none.

- [x] **Step 1:** Ask the operator to confirm pushing `docs/jev-design` (it already carries the spec commit `0ebf6de`) plus Tasks 2–4. One confirmation covers the branch push; the PR and the merge are each confirmed separately (AGENTS.md). *Done 2026-12-10 — the work landed as `feat/jev-deployment` / PR #377 off `main`, not `docs/jev-design`; the branch naming drifted, the confirmations did not.*
- [x] **Step 2:** Push, open the PR against `main`, watch CI (`Offline gate`, GitGuardian, and the new `jev image` workflow if its paths trigger). Report results plainly, including anything skipped. *Done 2026-12-10: #377, all four checks green on the merge commit. `jev image` did trigger — the squash commit touched `jev-image.yml`, which is in that workflow's own paths filter — and its prune kept the pinned digest, the first live run of the fail-closed guard.*
- [ ] **Step 3:** ⚠️ **SKIPPED — merged without it, and it is still owed on the next change.** `make dry-run DRYRUN_CONTEXT=<admin context>` — operator-run, it needs an admin kubeconfig (the read-only `k8s-reader` identity is Forbidden for it, which was checked rather than assumed). AGENTS.md: this is the only check that asks the live API server, and core-type validation rules live there rather than in any vendored schema. A single rejected object holds the whole `apps` stage red — coder and authentik included — so this runs before the merge is confirmed, not after it. *Left unticked on purpose: the merge was confirmed without it. The server-side apply did succeed, so nothing was held red, but that is outcome and not evidence — and the dry-run could not have caught the OOM that Task 6 Step 3 found anyway. It validates manifests against the API server, not a pod's runtime trajectory.*
- [x] **Step 4:** On operator confirmation, merge. Flux reconciles `50-apps`; watch `kubectl -n apps get kustomize,deploy,pod -l app=jev` (or the stage's reconciliation) until the pod is Ready. *Done 2026-12-10: merged as `b4723c1`; stage `apps` reported `Applied revision main@sha1:b4723c1` and the pod went Ready in ~34 s (image pull 33.6 s, 685 MB). The pod later OOMKilled repeatedly — see Task 6 Step 3 — so "Ready" here proved the apply, not the sizing.*

### Task 6: Post-deploy proof and close (spec §6 step 4)

**Files:** none committed. Possibly one small fix commit if a proof fails.

- [x] **Step 1:** In order, because each falsifies a different claim. *Measured 2026-12-10, all four:*

```
curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' https://jev.titan.arrieta.eu/health
# expect 200 — app is up, /health public by design; the time_total is what settles whether the
# model SHA-256 is cached at load or recomputed per request (see Task 3 Step 5's not-settled list)
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://jev.titan.arrieta.eu/v1/systemone \
  -H 'Content-Type: application/json' \
  -d '{"model":"jev-latest","state":"test","questions":{"q":{"type":"noul","instructions":"Is this a test?"}}}'
# expect 401 — proves D3's enforcement is actually ON; this is the check no gate can do
curl -s -o /dev/null -w '%{http_code}\n' http://jev.titan.arrieta.eu/health
# expect connection refused / no route — proves the websecure pin took
```

> **Result (2026-12-10, operator-run and agent-witnessed):** `200` on `/health` in **48 ms** ·
> `401` with no key · `404` on cleartext `:80` (Traefik has no router there, so the `websecure` pin
> holds — a 404 from Traefik *is* the no-route answer, not a failure) · `200` + probability with
> the key. Two things this settled that the PR had listed as unproven: the kubelet pulls the digest
> anonymously in production (not just via the registry HTTP probe), and `/health`'s 48 ms means the
> model SHA-256 is **not** recomputed per request, which is the question behind `timeoutSeconds: 5`.

- [x] **Step 2:** With the key (fetched by the operator, never pasted into chat or a log):

```
set KEY (sops -d apply/10-secrets/jev-secrets.yaml | yq '.stringData.JEV_API_KEY')
curl -s https://jev.titan.arrieta.eu/v1/systemone -H "Authorization: Bearer $KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"jev-latest","state":"My invoice shows a charge I do not recognize.","questions":{"billing":{"type":"noul","instructions":"Is this a billing problem?"}}}'
# expect a probability in the answers block
```

> **Result (2026-12-10):** `HTTP 200` in 0.365 s, `{"model":"jevos-v5","answers":{"billing":
> {"type":"noul","noul":0.9733513959166253}},"usage":{"input_tokens":28,"output_tokens":0}}`.
> A wrong key was also tried and returned 401, so the 401 above is key-checking and not a blanket
> refusal. The key was read out of sops into a `0600` header file and passed to curl as `-H @file`,
> so it appeared in neither stdout nor `argv`; only its length and a sha256 prefix were printed.

- [x] **Step 3:** Check memory against D10's numbers (`kubectl -n apps top pod -l app=jev`) and correct the spec's §7 if the measurement contradicts it.

> **Result (2026-12-10): it contradicted them, and the fix is an argument, not a number.** With the
> args as committed, the pod OOMKilled (`exitCode 137`) about 5 min after every `/health` success,
> six restarts in 35 min. `kubectl top` over 23 samples across three pods and two limits: memory
> climbing **~270 MB/min with zero requests** and CPU pinned at **1986m** the whole time — no
> plateau anywhere up to 3031 Mi. Traefik's log held exactly two jev requests in the window, both
> from this verification, so nothing external caused it.
>
> The cause is upstream and already reported: **feder-cr/jev#46**. While idle the process runs
> throwaway prompts for lengths 1..384 (`--warmup 384` default), building and keeping a kernel per
> shape; the reporter's own figures were 4.2→5.2 GB and still climbing, and their words for it are
> "a warm-up that never finished inside a memory-limited container". That is this pod exactly.
>
> **Raising the limit is not the fix** — the warm-up's bound (384 shapes) sits above any sane limit,
> so a bigger number only lengthens the interval. Measured here: `--warmup 0` gives **1m CPU and
> 565 Mi flat over 60 s**, against 1989m and a climbing curve before it. So the arg went into the
> manifest and `limits.memory` stayed at `2Gi`, which is now genuinely the headroom D10 thought it
> had. D8, D9, D10 and §2 of the spec carry the amendments; the `--warmup 0` rationale lives in
> `apply/50-apps/jev/jev.yaml`, which is the authority.
>
> Two things worth keeping from the failure. `/health` reports `ready` *while the warm-up runs*, so
> readiness proved nothing about where the pod was heading — the repo's "healthy and broken look
> identical" class again, and no probe on that path can see it. And the skipped dry-run in Task 5
> Step 3 could not have caught this either: the API server accepts a well-formed manifest no matter
> how wrong its sizing is. Runtime proof is the only check that could, which is the argument for
> this task existing.
- [ ] **Step 4:** Close #360 with a comment linking the spec, the PR, and the four curl proofs. Hand over the operator checklist for cleaning the worktree (`git worktree remove ../wt-k8s-titan-jev-design && git worktree prune`) — only after the branch is merged, never before.
