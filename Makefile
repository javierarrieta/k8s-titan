SHELL := /bin/bash
# Every directory under apply/ that declares a kustomization.yaml. No -maxdepth, and that is a
# fix rather than a tidy-up: the cap was 2. When the apps stage was first split on 2026-10-19 the
# new units landed at apply/50-apps/databases and apply/50-apps/tesla — depth 3 — and both
# `crd-check` and `kustomize-check` silently stopped building them, so the CNPG Cluster left the
# gate while it still reported a pass. `kustomize-listing` walks properly and reported 9
# kustomizations, so nothing looked wrong. Those units are now top-level stage directories
# (apply/30-databases, apply/60-tesla) per the layout convention, which happens to put them back
# at depth 2 — but the cap stays off, because the next nested unit would escape the gate the same
# silent way. A gate whose scope shrinks silently is worse than no gate.
KUSTOMIZE_DIRS := $(shell find apply -name kustomization.yaml 2>/dev/null | sed 's|/kustomization.yaml$$||' | sort)
# Both extensions: .sops.yaml's path_regex matches .yml too, so a .yml secret must
# not be able to slip between the encryption rule and the validation glob.
SECRET_FIND := find apply/10-secrets \( -name '*.yaml' -o -name '*.yml' \) ! -name kustomization.yaml

.PHONY: check check-ci kustomize-check kustomize-listing dry-run py-deps validate update-keys scan leak-check secrets-placement secrets-list secrets-present release-secrets secret-refs ingress-auth tls-reflection-check outpost-binding-check opencloud-check backup-coverage db-url-check oidc-check grafana-oidc-check observability-oidc-check open-webui-oidc-check mealie-check sure-check vikunja-check crd-check namespace-check tesla-forwarder-test chart-values-check traefik-exposure-check update-cnpg-crds update-crds blueprint-mount-check update-flux

# leak-check runs FIRST: make has no -k, so it stops at the first failing prerequisite.
# validate needs the age key, so an operator who forgot SOPS_AGE_KEY_FILE would never
# reach a leak gate placed behind it.
check: py-deps leak-check kustomize-check kustomize-listing validate secrets-placement release-secrets secret-refs ingress-auth tls-reflection-check blueprint-mount-check outpost-binding-check opencloud-check backup-coverage db-url-check oidc-check grafana-oidc-check observability-oidc-check open-webui-oidc-check mealie-check portfolio-prism-check sure-check vikunja-check crd-check namespace-check chart-values-check traefik-exposure-check tesla-forwarder-test
	@echo "check: all offline gates passed"

# The subset provable from the tree alone - no age key, no cluster, no network.
# `validate` is deliberately absent: it needs the sops age private key, and that key must
# never sit in CI for any reason. Leaving it out is the whole point of this target - a
# gate that needs a secret to run is a gate that gets skipped.
#
# Each gate runs even when an earlier one fails, so one red gate cannot hide the others.
# `check` cannot do this (make has no -k), which is exactly how a leak gate ended up
# masked behind a decrypt failure once already.
#
# On a CI checkout nothing is staged and the tree is clean, so leak-check's diff pass
# finds nothing - but its tree pass re-scans the whole tracked tree regardless, which is
# what makes this worth running in CI at all.
#
# db-url-check is absent from this list for the same reason validate is: it has to read
# Secret values, every Secret here is sops-encrypted, and the age key does not go in CI.
# chart-values-check is absent for a third reason: it needs network to pull the charts, and
# this target's contract is the tree alone. It has its own CI job instead - see
# .github/workflows/chart-gate.yml - because a gate that quietly stops running when the
# network is unhappy is worse than one that is not here at all.
check-ci:
	@rc=0; \
	for t in py-deps leak-check kustomize-check kustomize-listing secrets-placement release-secrets secret-refs ingress-auth tls-reflection-check blueprint-mount-check outpost-binding-check opencloud-check backup-coverage crd-check namespace-check tesla-forwarder-test; do \
	  echo "--- $$t ---"; \
	  $(MAKE) --no-print-directory $$t || rc=1; \
	done; \
	if [ $$rc -eq 0 ]; then echo "check-ci: all keyless gates passed"; \
	else echo "check-ci: one or more keyless gates FAILED"; fi; \
	exit $$rc

# Offline gate: every stage directory must build with kubectl kustomize, every stage
# path declared by the bootstrap must exist, and the two invariants that only show up
# as a live-cluster failure are asserted here instead.
# The build loop enumerates directories that DECLARE a kustomization.yaml, not every
# directory under apply/: plain-directory fallback still works at runtime, but it
# cannot be built offline, and offline validation is the only kind this repo can run.
# Why this gate exists, and why it is not a jsonschema validation: the CNPG CRDs declare
# no additionalProperties: false anywhere, so validating a manifest against them reports a
# mis-nested field as VALID. Only the API server's typed-patch path rejects it, and it
# does that at reconcile time - a retentionPolicy nested under barmanObjectStore instead
# of spec.backup blocked every manifest in the apps stage on a live cluster, with a green
# build and a green `make check` beforehand. This walks each built object against the
# vendored CRD and prints the same path the server prints.
#
# The CRDs are vendored rather than fetched so the gate stays offline and deterministic -
# offline is the only kind of validation this repo can run. A stale schema gives
# confidently wrong answers, so refresh with `make update-cnpg-crds CNPG=vX.Y.Z` whenever
# the operator pin in apply/20-infra/cnpg/operator.yaml moves. Provenance is recorded in
# vendor/cnpg-crds/VERSION.
#
# Scope was widened beyond CNPG on 2026-10-19 (flux, cert-manager, traefik) because there is
# no admin context on this box or in CI, so `make dry-run` always skips and this is the only
# validation available against CRs. Those three are vendored from the live cluster through
# the read-only identity (`make update-crds`) rather than from upstream tags - Traefik ships
# its CRDs only inside a release tarball, and the schema the cluster enforces is the one that
# will reject our manifest. The files are committed, so CI never needs cluster access.
#
# What it does NOT catch: values. This checks that a key is declared at its position, not
# that its value is legal - wrong enums, bad quantities and core-type CEL rules are still
# only visible to the API server. Immutable-field changes likewise. That gap is why the apps
# stage split exists; see docs/superpowers/plans/2026-10-19-titan-apps-stage-split.md.
crd-check:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "crd-check: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "crd-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	# Each build is followed by an explicit `---`, and that is not cosmetic. `kubectl kustomize` does
# not terminate its output with a document separator, so concatenating builds merges the LAST
# object of one directory with the FIRST object of the next into a single phantom mapping. This
# was measured: the last Secret of apply/10-secrets and the first Certificate of
# apply/40-certificates parsed as one object carrying `type: Opaque`, `stringData`, `sops` and
# `kind: Certificate`. The bug predates the 2026-10-19 scope widening — it was invisible while
# only CNPG kinds were checked, because the phantom's Kind was not in the vendored set — and the
# new Certificate coverage is what surfaced it. A checker fed a merged stream checks objects that
# do not exist and misses the real ones.
	{ for d in $(KUSTOMIZE_DIRS); do kubectl kustomize "$$d" || exit 1; printf -- '---\n'; done; } \
	  | python3 tools/crd-field-check.py \
	      vendor/cnpg-crds vendor/flux-crds vendor/cert-manager-crds vendor/traefik-crds

# namespace-check: every namespace a built object names must be a namespace this tree declares.
#
# Why this exists, in one line: on 2026-10-21 the apps stage went red for three hours over
# `namespace: casa` in the Grafana Postgres dashboard ConfigMap - a line copied from k8s-casa,
# where `casa` is real. The build was green, crd-check was green (a namespace is a legal field),
# and `make dry-run` - the only gate that asks the API server - was not run. The server answered
# `namespaces "casa" not found` at apply time, and because Flux applies a stage atomically that
# one line blocked every other manifest in `apps`, including the dashboard the operator was
# looking for and the exporter shipped in the same commit.
#
# It also rejects a namespaced object that omits metadata.namespace, which is the same mistake
# wearing a hat: it lands in `default`, `default` exists, so nothing downstream ever complains.
#
# Honest limit, stated so nobody over-trusts it: this proves a namespace EXISTS, not that it is
# the right one. `namespace: apps` on a Grafana dashboard passes. Existence is the half that is
# decidable offline; correctness of intent is still `make dry-run`'s, and that still needs an
# admin context this repo must never have in CI.
namespace-check:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "namespace-check: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "namespace-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	# The kustomize.yaml half of the same rule, checked here because it is the same failure: a
	# top-level `namespace:` rewrites every object in the stage, and AGENTS.md forbids it. Flux's
	# spec.targetNamespace is checked by the python side, on built objects, for the same reason.
	printf 'kustomize top-level namespace: '; \
	bad=$$(for f in $(addsuffix /kustomization.yaml,$(KUSTOMIZE_DIRS)); do grep -Hn '^namespace:' "$$f" 2>/dev/null; done); \
	if [ -n "$$bad" ]; then \
	  echo "FAIL (a top-level namespace: rewrites every object in the stage; these trees span several)"; \
	  printf '%s\n' "$$bad"; exit 1; \
	else echo "none set"; fi; \
	{ for d in $(KUSTOMIZE_DIRS); do kubectl kustomize "$$d" || exit 1; printf -- '---\n'; done; } \
	  | python3 tools/namespace-check.py \
	      vendor/cnpg-crds vendor/flux-crds vendor/cert-manager-crds vendor/traefik-crds

# tesla-forwarder-test: the only hand-written code in the tesla stack lives in a ConfigMap, so nothing
# would otherwise ever execute it before it reaches a cluster. This extracts the script from
# apply/60-tesla/forwarder.yaml — the bytes that actually ship, not a copy that can drift — and
# runs it against a fake Redis and a fake bridge on localhost.
#
# It skips out loud when node is absent, the way `scan` skips when ggshield is. That is a real cost
# and it is stated so on purpose: a laptop without node does not get this gate, and the CI runner has
# to have node for it to mean anything. The alternative — leaving the script untested because a gate
# might be skipped somewhere — is how a RESP parser that stringifies flatbuffers gets merged.
tesla-forwarder-test:
	@scripts/tesla-forwarder-tests.sh

# Re-vendor the non-CNPG CRD groups from a live cluster through the read-only identity.
# Laptop-only by design: it needs cluster access, which CI does not have and which this repo
# must never need. The output is committed, so crd-check itself stays offline. See the
# header of the script for why these come from the cluster rather than from upstream tags.
update-crds:
	@scripts/update-crds.sh $(CRD_CONTEXT)

# Regenerate the Flux controller install (apply/00-bootstrap/flux-system/gotk-components.yaml)
# from an upstream flux2 release. Laptop-only and deliberately NOT in `check` or `check-ci`: it
# needs the network to fetch the release manifest, and the tree alone cannot say what upstream
# shipped. Same class as `validate` and `dry-run` — the gates that need something outside git.
#
# It verifies before it overwrites, and that order is the point. If the committed file does not
# reproduce from the version its own header names, something was hand-edited into it, and that
# edit has to be read before it is overwritten: this file carried a 2026-10-27 CRD swap that
# kept notification-controller from crash-looping, and a blind regenerate would have reverted
# it while every offline gate stayed green. verify reports the differences and does not fail —
# you are supposed to read them, not be told.
#
#   make update-flux FLUX_VERSION=v2.10.1
FLUX_VERSION ?=
update-flux:
	@if [ -z "$(FLUX_VERSION)" ]; then \
	  echo "update-flux: set FLUX_VERSION=vX.Y.Z to the release you are moving to"; \
	  echo "             (current file says: $$(sed -n 's/^# Flux Version: //p' apply/00-bootstrap/flux-system/gotk-components.yaml | head -1))"; \
	  exit 1; \
	fi
	@current=$$(sed -n 's/^# Flux Version: //p' apply/00-bootstrap/flux-system/gotk-components.yaml | head -1); \
	tmp=$$(mktemp -d); trap 'rm -rf $$tmp' EXIT; \
	for v in $$current $(FLUX_VERSION); do \
	  if ! curl -fsSL -o $$tmp/install-$$v.yaml \
	       "https://github.com/fluxcd/flux2/releases/download/$$v/install.yaml"; then \
	    echo "update-flux: could not fetch flux2 $$v install.yaml"; exit 1; \
	  fi; \
	done; \
	printf 'committed file reproduces from %s? read the diff below\n' "$$current"; \
	python3 tools/flux-bundle-export.py verify $$tmp/install-$$current.yaml $$current \
	  apply/00-bootstrap/flux-system/gotk-components.yaml; \
	echo; \
	python3 tools/flux-bundle-export.py emit $$tmp/install-$(FLUX_VERSION).yaml $(FLUX_VERSION) \
	  > apply/00-bootstrap/flux-system/gotk-components.yaml; \
	echo "wrote $(FLUX_VERSION) — now re-vendor the CRDs the live cluster will enforce: make update-crds CRD_CONTEXT=<ctx> after it applies"

# Re-vendor the CRDs against a specific operator tag. The names match the plural resource
# names, which is exactly how upstream spells the file names.
CNPG_TAG ?= v1.30.1
update-cnpg-crds:
	@for k in clusters scheduledbackups databases databaseroles; do \
	  if ! curl -fsSL -o vendor/cnpg-crds/$$k.yaml \
	       "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/$(CNPG_TAG)/config/crd/bases/postgresql.cnpg.io_$$k.yaml"; \
	  then echo "update-cnpg-crds: failed to fetch $$k at $(CNPG_TAG)"; rm -f vendor/cnpg-crds/$$k.yaml; exit 1; fi; \
	done; \
	echo "vendored CNPG CRDs from cloudnative-pg $(CNPG_TAG)" > vendor/cnpg-crds/VERSION; \
	echo "update-cnpg-crds: wrote 4 CRDs from $(CNPG_TAG)"

kustomize-check:
	@fail=0; \
	for d in $(KUSTOMIZE_DIRS); do \
	  printf 'build %s: ' "$$d"; \
	  if kubectl kustomize "$$d" >/dev/null 2>&1; then echo OK; else echo FAIL; fail=1; fi; \
	done; \
	for p in $$(grep -h '^  path:' apply/00-bootstrap/stage-*.yaml apply/00-bootstrap/flux-system/gotk-sync.yaml | awk '{print $$2}'); do \
	  printf 'path %s: ' "$$p"; \
	  if [ ! -d "$${p#./}" ]; then echo "FAIL (declared stage path has no directory)"; fail=1; \
	  elif [ ! -f "$${p#./}/kustomization.yaml" ]; then echo "FAIL (no kustomization.yaml - this stage is never built offline)"; fail=1; \
	  else echo OK; fi; \
	done; \
	printf 'gitrepository auth: '; \
	grdocs=$$(find apply \( -name '*.yaml' -o -name '*.yml' \) -print0 2>/dev/null \
	  | xargs -0 -r awk '/^---[ \t]*$$/{if(isgr)printf "DOC\n%s",buf;isgr=0;buf="";next} /^kind:[ \t]*GitRepository[ \t]*$$/{isgr=1} {buf=buf $$0 "\n"} END{if(isgr)printf "DOC\n%s",buf}'); \
	grcount=$$(printf '%s\n' "$$grdocs" | grep -c '^DOC$$'); \
	if [ "$$grcount" -ne 1 ]; then \
	  echo "FAIL (expected exactly 1 GitRepository document, found $$grcount - the assertion cannot be trusted)"; fail=1; \
	elif printf '%s\n' "$$grdocs" | grep -q 'secretRef'; then \
	  echo "FAIL (secretRef on the GitRepository - the anonymous-clone contract is gone)"; fail=1; \
	else echo "none (anonymous public clone)"; fi; \
	printf 'acme groupName: '; \
	g=$$(grep -rhoE 'groupName:[[:space:]]*[^[:space:]]+' apply/ | sort -u | tr '\n' ' '); \
	if [ "$$g" = "groupName: acme.titan.arrieta.eu " ]; then echo "acme.titan.arrieta.eu"; \
	else echo "FAIL (expected exactly one, acme.titan.arrieta.eu; got: $$g)"; fail=1; fi; \
	exit $$fail

# The gate has to be able to fail. An empty apply/10-secrets is not a pass: the
# sibling Makefiles this was copied from exited 0 while checking zero secrets.
secrets-present:
	@set +e; n=$$($(SECRET_FIND) | wc -l); \
	if [ "$$n" -eq 0 ]; then \
	  echo "FAIL: apply/10-secrets holds no secret manifests - nothing to validate"; \
	  echo "      the secrets stage cannot go Ready without them, and infra, certificates"; \
	  echo "      and apps block behind it. See docs/ovh-dns-credential.md"; \
	  exit 1; \
	fi

# xargs exits 123 if ANY invocation failed, so a single undecryptable secret turns
# this red. `&& echo OK || echo FAILED` would swallow it and exit 0 - the gate would
# print FAILED and still pass, which is worse than having no gate.
validate: secrets-present
	@echo "Validating all secrets can be decrypted:"
	@$(SECRET_FIND) -print0 | xargs -0 -P 4 -I{} sh -c \
	  'if sops --decrypt "{}" >/dev/null 2>&1; then echo "OK: {}"; else echo "FAILED: {}"; exit 1; fi'

update-keys: secrets-present
	@$(SECRET_FIND) -print0 | xargs -0 -P 4 -I{} sh -c \
	  'sops updatekeys -y "{}" >/dev/null && echo "Updated: {}" || { echo "FAILED: {}"; exit 1; }'

# AGENTS.md promises that a plaintext Secret outside apply/10-secrets/ is caught.
# Nothing else does: ggshield detects credential *shapes*, not a misplaced `kind: Secret`,
# and CI is skipped whenever the per-repo key is absent. So the promise needs a gate.
# (b) is belt-and-braces - `sops --decrypt` already exits 1 on a plaintext file - but it
# fails with a sentence instead of a sops stack trace.
# AGENTS.md promises "Secrets go in apply/10-secrets/ only". This is that promise, and
# it scans the whole tree rather than just apply/: a plaintext Secret under docs/ or
# .github/ is exactly as public. Depends on secrets-present so it cannot pass vacuously
# when run on its own.
#
# It also rejects `data:` inside apply/10-secrets, which is a fourth thing and not obvious.
# A Secret's `data:` values are base64 by contract and a sops ciphertext is not base64, so the
# API server refuses the undecrypted tree on server-side dry-run: `make dry-run` stops at
# 10-secrets and never reaches the stage you changed. Flux decrypts before it applies, so the
# cluster never sees this, and only the live gate does. `stringData` takes an arbitrary string,
# which is why every other Secret here already used it (measured: 30 of 32).
#
# One exemption: a Secret that is a ServiceAccount token REQUEST -- typed
# kubernetes.io/service-account-token and carrying no data/stringData. The
# controller fills those in-cluster, so nothing secret is in git. The exemption is
# narrow on purpose: add a data: or stringData: block to such a file, or use any
# other Secret type outside apply/10-secrets, and the gate fails again.
#
# Git-ignored files are skipped, for the same reason leak-check skips them: the sops
# staging flow in docs/ovh-dns-credential.md deliberately writes
# apply/10-secrets/.staging.*.yaml, and demanding that a file which is about to be
# renamed into its real name already be listed in a kustomization would fail the
# documented encrypt-then-move window instead of catching anything.
secrets-placement: secrets-present
	@fail=0; \
	stray=""; \
	for f in $$(grep -rlI --exclude-dir=.git --include='*.yaml' --include='*.yml' -E '^kind: *Secret$$' . 2>/dev/null | grep -v '^\./apply/10-secrets/' || true); do \
	  if grep -q '^type: *kubernetes\.io/service-account-token$$' "$$f" \
	     && ! grep -qE '^(data|stringData):' "$$f"; then continue; fi; \
	  stray="$$stray $$f"; \
	done; \
	if [ -n "$$stray" ]; then echo "FAIL: Secret manifest outside apply/10-secrets:"; for s in $$stray; do echo "  $$s"; done; fail=1; fi; \
	for f in $$($(SECRET_FIND)); do \
	  if git check-ignore -q "$$f" 2>/dev/null; then continue; fi; \
	  if ! grep -q 'ENC\[' "$$f"; then echo "FAIL: $$f is not sops-encrypted (no ENC[)"; fail=1; fi; \
	  if grep -q '^data:' "$$f"; then echo "FAIL: $$f uses data: - a sops ciphertext is not valid base64, so the API server rejects it on server-side dry-run; use stringData"; fail=1; fi; \
	  base=$$(basename "$$f"); \
	  if ! grep -qE "^ *- *(\./)?$$base$$" apply/10-secrets/kustomization.yaml; then \
	    echo "FAIL: $$f is not listed in apply/10-secrets/kustomization.yaml - it builds fine and is silently never applied"; fail=1; fi; \
	done; \
	if [ "$$fail" -eq 0 ]; then echo "secrets-placement: no Secret outside apply/10-secrets, every secret encrypted and listed"; fi; \
	exit $$fail

# Spec §0's credential shapes AND its concrete-public-IPv4 check, plus the shape of the
# credential this repo actually holds (an OVH application triple, which is opaque and
# matches none of the age/PEM/OpenSSH patterns).
#
# Two independent passes, so neither can mask the other:
#   A. a DIFF pass - the index if something is staged, else the working tree vs HEAD.
#      Added lines only: deleting a credential is the fix, not the leak, and this repo's
#      own plan history had to delete a line quoting the checker's pattern.
#   B. a TREE pass - the tracked tree at HEAD plus every untracked non-ignored file,
#      ALWAYS, regardless of pass A.
# Pass B is what makes the gate re-prove the published state on every run. Making it
# conditional on a clean tree was a defect: the documented flow is `git add -A` then
# `make check`, so a tree-only pass would never have run, and a credential already in
# HEAD stayed invisible while any edit was pending.
#
# Untracked files are scanned because a key dropped next to a manifest is exactly what
# this gate exists to catch, and a diff-only gate walked straight past one.
# --exclude-standard keeps the documented apply/10-secrets/.staging.*.yaml flow from
# tripping it.
#
# The tree pass excludes docs/superpowers/ and nothing else: the spec and plan quote the
# checker's own patterns in prose (the OpenSSH prefix among them), so scanning them is
# red forever. The cost is real - a credential pasted into a spec survives pass B - and
# is accepted because pass A excludes nothing, so the commit that introduces it is caught.
#
# File lists are NUL-delimited end to end (git grep -z, git ls-files -z, sort -z, xargs
# -0). A newline-delimited list word-split on filenames with spaces and silently dropped
# the file from the scan - a key at 'my age key.txt' passed the gate.
#
# It refuses to report clean when HEAD cannot be resolved. Inferring the tier from git's
# exit status meant running outside a repo, or with a locked index, printed "clean".
#
# No `\b` in the IPv4 pattern: it is a GNU-regex convention, and two of the four sops
# recipients are MacBooks where BSD grep may treat it as a literal, which would make the
# mandated IPv4 check silently dead. The allow-list absorbs the extra matches instead.
#
# Matched content is NOT echoed - only file names - so a leak cannot be copied into a CI
# log by the gate that found it.
#
# Patterns are assembled from pieces so this Makefile cannot match itself: the literal
# text 'ssh-ed25519 AA''AA' holds no four consecutive A's, a regex written as
# '[A-Z ]*PRIVATE KEY' does not match its own source, and '{1,3}\.' contains no
# digit-followed-by-dot triple.
#
# Diff tiers scan ADDED lines only. A credential being deleted is the fix, not the leak
# - and this repo's own plan history had to delete a line quoting the checker's pattern,
# which a whole-diff grep flagged as a leak.
#
# ONE allow-listed public IPv4: 37.187.159.156, titan's own node address. This is a deliberate
# exception to the "no concrete public IPv4" rule and it is named here rather than slipped in.
# The rule exists to keep credentials and accidental addresses out of a public repo; this is
# neither. It is the address every client dials, it is published in DNS, and a Service
# `externalIPs` entry cannot be written as a placeholder and still work - the manifest needs the
# literal. The alternative considered was a sops Secret merged in via HelmRelease valuesFrom, and
# it was rejected: it buys no confidentiality for a value that is in DNS, and it puts a decryption
# on the ingress path with a silent failure mode - a mis-named key or an empty list leaves the
# HelmRelease Ready with nothing answering on 80/443. Precedent in this same regex: 213.186.33.99
# (OVH's public DNS resolver) is allow-listed by name for the same kind of reason.
# tools/traefik-exposure-check.py guards the property this address exists to provide - see there.
leak-check:
	@age='AGE-SECRET-KEY-1[A-Z2-9]{40,}'; pem='BEGIN [A-Z ]*PRIVATE KEY'; ssh='ssh-ed25519 AA''AA'; \
	ovh='OVH_(APPLICATION_KEY|APPLICATION_SECRET|CONSUMER_KEY): *[A-Za-z0-9]{16,}$$'; \
	aws='AKIA[A-Z0-9]{16}'; \
	ip='([0-9]{1,3}\.){3}[0-9]{1,3}'; \
	allow='(^|[^0-9.])(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.64\.|169\.254\.|0\.0\.0\.0|1\.1\.1\.1|8\.8\.[48]\.4|213\.186\.33\.99|37\.187\.159\.156|224\.|255\.255\.255\.255)'; \
	shapes="$$age|$$pem|$$ssh|$$ovh|$$aws"; rc=0; \
	if ! git rev-parse --verify HEAD >/dev/null 2>&1; then \
	  echo "leak-check: cannot resolve HEAD - refusing to report clean"; exit 1; fi; \
	if ! git diff --cached --quiet 2>/dev/null; then tier='staged diff'; body=$$(git diff --cached); \
	elif ! git diff --quiet 2>/dev/null; then tier='working tree vs HEAD'; body=$$(git diff HEAD); \
	else tier='clean tree'; body=''; fi; \
	if [ -n "$$body" ]; then \
	  added=$$(printf '%s\n' "$$body" | grep '^+' || true); \
	  if printf '%s\n' "$$added" | grep -qE "$$shapes"; then \
	    echo "LEAK: credential shape in $$tier (content not echoed; find it with: git diff --cached | grep -nE ...)"; rc=1; fi; \
	  if printf '%s\n' "$$added" | grep -oE "$$ip" | grep -vE "$$allow" | grep -q .; then \
	    echo "LEAK: concrete public IPv4 in $$tier - write <OVH_PUBLIC_IP>"; rc=1; fi; \
	fi; \
	shithits=$$( { git grep -lI -z -E "$$shapes" -- . ':(exclude)docs/superpowers' 2>/dev/null; \
	               git ls-files -z --others --exclude-standard 2>/dev/null; } | sort -z -u \
	             | xargs -0 -r grep -lE "$$shapes" 2>/dev/null || true); \
	if [ -n "$$shithits" ]; then echo "LEAK: credential shape in tracked tree or untracked files (names only):"; \
	  printf '%s\n' "$$shithits"; rc=1; fi; \
	iphits=$$( { git grep -lI -z -E "$$ip" -- . ':(exclude)docs/superpowers' 2>/dev/null; \
	             git ls-files -z --others --exclude-standard 2>/dev/null; } | sort -z -u \
	           | xargs -0 -r grep -oHE "$$ip" 2>/dev/null | grep -vE "$$allow" || true); \
	if [ -n "$$iphits" ]; then echo "LEAK: concrete public IPv4 in tracked tree or untracked files:"; \
	  printf '%s\n' "$$iphits" | cut -d: -f1 | sort -u; rc=1; fi; \
	if [ "$$rc" -eq 0 ]; then \
	  echo "leak-check: clean - scanned $$tier, the tracked tree at HEAD, and untracked non-ignored files"; fi; \
	exit $$rc

# ggshield exits 1 when it FINDS a secret, so the previous `command -v ... && ggshield ...
# || echo skipping` swallowed the finding: a leak printed "ggshield not installed"
# and exited 0. Worse, the command it called was `secrets scan` (plural), which ggshield
# 1.54.0 does not have - so with the real binary installed the gate was lying even with
# no leak. Spec §8 documents `secret scan path -r -y .`; that is the accepted form, and
# this target now fails when the scan fails.
scan:
	@if ! command -v ggshield >/dev/null 2>&1; then \
	   echo "scan: SKIPPED - ggshield not installed"; exit 0; \
	 fi; \
	 if [ -z "$$GITGUARDIAN_API_KEY" ]; then \
	   echo "scan: SKIPPED - GITGUARDIAN_API_KEY unset, ggshield cannot reach the API"; exit 0; \
	 fi; \
	 ggshield secret scan path -r -y .

secrets-list:
	@$(SECRET_FIND) | sort

# Every Secret a HelmRelease reaches for must exist in apply/10-secrets with a
# matching namespace. Without this gate a typo'd Secret name is a red HelmRelease
# three time zones away - the exact class of failure this repo exists to move onto
# the laptop (authentik spec S10.1).
#
# Scope is deliberately narrow: `spec.valuesFrom[].name` and
# `spec.values...envFrom[].secretRef.name`. Ingress `secretName:` is NOT scanned,
# because those Secrets are produced in-cluster by cert-manager and Reflector and
# never appear under apply/10-secrets - scanning them would fail forever. The
# third form spec S10.1 names, `spec.values...existingSecret.secretName`, has no
# arm here either: nothing in this tree uses it and the authentik spec (S8.1)
# rejects it. That is a known, deliberate gap - the first release that reaches for
# it adds the arm here rather than routing around this gate.
#
# The same narrowness is why only one of the three Secrets spec S9 adds is gated:
# `authentik-secrets` is reached for by a HelmRelease, while `s3-backup-secrets`
# is reached for by the Cluster CR's `s3Credentials` and `authentik-db-credentials`
# by a DatabaseRole's `passwordSecret`, and neither of those is a HelmRelease. A
# wrong name there surfaces as a not-Healthy Cluster or a failing DatabaseRole in
# cluster, not on the laptop - correct per spec S10.1, which scopes this gate to
# HelmReleases, but do not read a green gate as the database credentials checked.
#
# Inside `valuesFrom` only a Secret counts, because the spec scopes the gate to
# Secrets: every `- ` item starts from Flux's own default of `kind: Secret`, an
# explicit `kind: ConfigMap` is skipped, and an item marked `optional: true` is
# skipped too - a missing optional Secret is not a red release. `secretRef` is a
# core LocalObjectReference and so always names a Secret; no kind filter applies
# there.
#
# Both HelmRelease arms capture through one cap(): the text after the key with a
# leading list dash, a trailing `#` comment and surrounding double quotes stripped,
# so `- name: x`, `name: x`, `name: "x"` and `namespace: auth  # shared with
# authentik` all resolve to the plaintext value. A `#` only starts a YAML comment
# when whitespace precedes it, so the strip is anchored on that, and a quoted value
# is left alone because a `#` inside quotes is literal - leaving the comment in
# place would check every reference in that release against a namespace of
# `auth  # shared with authentik`. Single quotes are not stripped - such a name
# FAILs loudly instead of passing unseen.
#
# What the scanner cannot read is an error, never a silent miss: inside a
# HelmRelease document, a `valuesFrom:`/`secretRef:` carrying content on its own
# line FAILs wherever that content sits - the line-start form (`secretRef: {name:
# x}`) and the same key nested under another key
# (`global: {envFrom: [{secretRef: {name: x}}]}`), which the line-start arms alone
# walked straight past, printing `0 Secret reference(s)` over an unread release.
# Only HelmRelease documents can trip these guards: `secretRef` is Flux's own
# syntax elsewhere - the stage Kustomizations' `decryption.secretRef` - and none
# of this gate's business. A HelmRelease document with no `metadata.namespace`
# FAILs by name - the apiserver would default that to `default`, and checking
# references against a guessed namespace is worse than refusing to check them.
#
# The HelmRelease find matches `.yml` as well as `.yaml`, for the reason
# SECRET_FIND states above: a release authored as `p.yml` must not be able to slip
# between the two halves of this gate. Before it matched both, such a release was
# not scanned and not even counted in the HelmRelease total.
#
# Non-vacuous by the same rule as secrets-present: zero HelmReleases is a FAIL, and
# the green line prints both counts so "0 Secret reference(s)" stays visible
# instead of being dressed up as a checked tree.
#
# Its honest limit: it proves a name and namespace exist in the tree, NOT that the
# keys inside are the ones the chart wants.
#
# The scanner is awk, not a YAML parser: this gate must run in CI with no network
# and no extra packages. FNR==1 is load-bearing - without it awk carries state
# across files and a HelmRelease at the top of one file inherits the previous
# file's namespace, which silently retargets every reference it checks.
release-secrets:
	@joined=$$( \
	  find apply \( -name '*.yaml' -o -name '*.yml' \) ! -name kustomization.yaml -print0 | sort -z | xargs -0 -r awk ' \
	    FNR==1 { flushdoc() } \
	    /^---[ \t]*$$/ { flushdoc(); next } \
	    /^kind:[ \t]*HelmRelease[ \t]*$$/ { hr++; nhr++; df=FILENAME } \
	    /^metadata:[ \t]*$$/ { inm=1; next } \
	    inm { if ($$0 ~ /^[^ \t]/) { inm=0 } else if ($$1=="name:" && nm=="") { nm=cap($$0) } else if ($$1=="namespace:" && ns=="") { ns=cap($$0) } } \
	    hr && /^ *-? *valuesFrom:[ \t]*[^ \t]/ { flow(); next } \
	    /^  valuesFrom:[ \t]*$$/ { vf=1; nextitem(); next } \
	    vf && ( /^  [^ -]/ || /^[^ \t]/ ) { flushitem(); vf=0 } \
	    vf && /^ *- / { flushitem() } \
	    vf && /^ *-? *name:/ { vfn=cap($$0) } \
	    vf && /^ *-? *kind:/ { vk=cap($$0) } \
	    vf && /^ *-? *optional:[ \t]*true[ \t]*$$/ { vo=1 } \
	    sr && $$0 !~ /^[ \t]*$$/ && ind($$0) <= sri { sr=0 } \
	    hr && /^ *-? *secretRef:[ \t]*[^ \t]/ { flow(); next } \
	    hr && /(valuesFrom|secretRef):[ \t]*[{[]/ { flow(); next } \
	    /^ *-? *secretRef:[ \t]*$$/ { sr=1; sri=ind($$0); next } \
	    sr && /^ +name:/ { v=cap($$0); if (v != "") r[++n]=v; sr=0 } \
	    END { flushdoc(); print "N\t" nhr+0 } \
	    function cap(line,  v) { v=line; if (v !~ /:[ \t]*"/) sub(/[ \t]+#.*$$/,"",v); sub(/^ *-? *[^:]+:[ \t]*/,"",v); sub(/[ \t]*$$/,"",v); gsub(/^"|"$$/,"",v); return v } \
	    function ind(line) { match(line,/^ */); return RLENGTH } \
	    function flow(  l) { l=$$0; sub(/^[ \t]+/,"",l); gsub(/\t/," ",l); print "FLOW\t" FILENAME ":" FNR ": " l } \
	    function nextitem() { vk="Secret"; vo=0; vfn="" } \
	    function flushitem() { if (vfn != "" && vk=="Secret" && !vo) r[++n]=vfn; nextitem() } \
	    function flushdoc(  i) { if (hr) { if (ns=="") print "NON\t" (nm!="" ? nm : "<unnamed>") " (" df ")"; else { flushitem(); for (i=1; i<=n; i++) print "R\t" ns "\t" r[i] } }; \
	                           hr=0; ns=""; nm=""; n=0; vf=0; sr=0; sri=-1; inm=0; nextitem() } \
	  '; \
	  find apply/10-secrets \( -name '*.yaml' -o -name '*.yml' \) ! -name kustomization.yaml -print0 | sort -z | xargs -0 -r awk ' \
	    FNR==1 { flushdoc() } \
	    /^---[ \t]*$$/ { flushdoc(); next } \
	    /^kind:[ \t]*/ { kind=$$2 } \
	    /^metadata:[ \t]*$$/ { inm=1; next } \
	    inm { if ($$1=="name:" && nm=="") nm=$$2; \
	          else if ($$1=="namespace:") { ns=$$2; inm=0 } \
	          else if ($$0 ~ /^[^ \t]/) inm=0 } \
	    END { flushdoc() } \
	    function flushdoc() { if (kind=="Secret" && nm!="" && ns!="") print "H\t" ns "\t" nm; kind=""; nm=""; ns=""; inm=0 } \
	  ' \
	); \
	n=$$(printf '%s\n' "$$joined" | awk -F'\t' '$$1=="N"{c=$$2} END{print c+0}'); \
	if [ "$$n" -eq 0 ]; then \
	  echo "FAIL: no HelmRelease found under apply/ - release-secrets cannot pass vacuously"; exit 1; fi; \
	flow=$$(printf '%s\n' "$$joined" | awk -F'\t' '$$1=="FLOW"{print "  " substr($$0, index($$0,"\t")+1)}'); \
	if [ -n "$$flow" ]; then echo "FAIL: release-secrets cannot scan these valuesFrom/secretRef lines - use the plain block form:"; printf '%s\n' "$$flow"; exit 1; fi; \
	nonns=$$(printf '%s\n' "$$joined" | awk -F'\t' '$$1=="NON"{print "  " substr($$0, index($$0,"\t")+1)}'); \
	if [ -n "$$nonns" ]; then echo "FAIL: HelmRelease with no metadata.namespace - its Secret references have no namespace to check:"; printf '%s\n' "$$nonns"; exit 1; fi; \
	refs=$$(printf '%s\n' "$$joined" | awk -F'\t' '$$1=="R"{c++} END{print c+0}'); \
	missing=$$(printf '%s\n' "$$joined" | awk -F'\t' ' \
	  $$1=="H" { have[$$2 "\t" $$3]=1; next } \
	  $$1=="R" { w[++cnt]=$$2 "\t" $$3; next } \
	  END { for (i=1; i<=cnt; i++) if (!(w[i] in have)) { split(w[i], a, "\t"); print a[1] "/" a[2] } }'); \
	if [ -n "$$missing" ]; then echo "FAIL: HelmRelease references Secrets absent from apply/10-secrets:"; printf '%s\n' "$$missing" | sed 's/^/  /'; exit 1; fi; \
	echo "release-secrets: $$n HelmRelease(s), $$refs Secret reference(s) scanned; every referenced Secret present with a matching namespace"

# secret-refs: every Secret a hand-written workload names has to exist in this tree.
#
# release-secrets walks HelmRelease objects and nothing else - its own output line says so - and
# secrets-placement proves a Secret file's placement, encryption and listing but never who consumes
# it, so the Secret references of every hand-written Deployment here were checked by nobody. A typo'd
# name builds green, passes crd-check and namespace-check, and ships a pod stuck in
# CreateContainerConfigError naming a Secret that plainly does not exist. The gap was found while
# reviewing the investing-agent migration, which had to reason about exactly that failure for a
# different reason and checked the name by hand.
#
# Keyless, so it runs in check-ci too: it reads Secret NAMES off the built tree, and a name is not a
# credential - the same line release-secrets already sits on.
secret-refs:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "secret-refs: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "secret-refs: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	{ for d in $(KUSTOMIZE_DIRS); do kubectl kustomize "$$d" || exit 1; printf -- '---\n'; done; } \
	  | python3 tools/secret-refs-check.py

# ingress-auth: every public apex host is gated, and its gate resolves to something that gates.
#
# Whether a public hostname is gated at all is decided by Traefik annotations on an `Ingress`, and
# nothing here read them: crd-check walks custom resources and an Ingress is a core type, secret-refs walks workloads and never looks at an Ingress, release-secrets walks
# HelmRelease objects. So the annotation that gates investing-agent.titan.arrieta.eu behind
# authentik (PR #192) was guarded by a comment, and that file said so twice. A gate whose subject
# is prose gets deleted in a later refactor and stays green. This is secret-refs one object type
# further on.
#
# It fails when an apex Ingress carries no router.middlewares and is not allow-listed, when a
# reference names no Middleware this tree builds or a namespace other than its Ingress's own, when
# the resolved Middleware is not a forwardAuth - an annotation naming a stripPrefix satisfies
# "has a middleware" while gating nothing, and when a host named in PIN_REQUIRED loses its
# router.entrypoints: websecure pin - for those hosts the pin is the second half of why they are
# allowed to have no proxy-side gate. It refuses to pass vacuously, and a stale allow-list or pin
# entry fails rather than rotting.
#
# Keyless, so it runs in check-ci: it reads annotation strings off the built tree. Its honest
# limits are in the tool's docstring - above all, it proves a gate resolves, never that the policy
# behind it is the policy you meant, and it reads router.entrypoints only for the hosts named in
# PIN_REQUIRED, so the other apex hosts are still free to serve cleartext.
ingress-auth:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "ingress-auth: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "ingress-auth: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	{ for d in $(KUSTOMIZE_DIRS); do kubectl kustomize "$$d" || exit 1; printf -- '---\n'; done; } \
	  | python3 tools/ingress-auth-check.py apply

# tls-reflection-check: every namespace that serves TLS from a Reflector-mirrored Secret is named by
# that Secret's allow-list, and AGENTS.md's prose copy of the list matches the annotation it quotes.
#
# The failure this closes is invisible in every other sense. The Ingress applies, reports Accepted, the
# Secret simply is not in the namespace, and Traefik answers the host with its fallback certificate.
# `make dry-run` cannot see it either, because Reflector rather than this tree creates the mirrored
# Secret, so no API server is ever asked about the object that is missing. `sure-check` and
# `mealie-check` each carry a private version of this rule for one app apiece, written because the
# failure is silent; this is the rule for the whole tree. It was added when #253 had to hand-edit two
# lists to give `gatus` the wildcard - the ninth namespace added that way, with nothing comparing them.
tls-reflection-check:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "tls-reflection-check: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "tls-reflection-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	{ for d in $(KUSTOMIZE_DIRS); do kubectl kustomize "$$d" || exit 1; printf -- '---\n'; done; } \
	  | python3 tools/tls-reflection-check.py .

# blueprint-mount-check: every authentik blueprint this tree declares is mounted, and mounted where
# it will actually be read.
#
# authentik applies blueprints itself, on its own schedule, and reports nothing to Flux. So a
# blueprint can be committed, built green, applied to the cluster by Flux, and never reach the
# worker - which is not a hypothetical: docs/authentik-runbook.md §5 records a blueprint added on
# 2026-10-20 that was mounted, valid, and skipped by the startup discovery pass, and a second case
# where the beat pass took 21 minutes to notice. Every gate here was green, because no gate asked
# whether the mount existed. oidc-check and sure-check guard the *contents* of individual
# blueprints and only for the apps they were each written for; nothing guarded the mount.
#
# It fails six ways: a blueprint-bearing ConfigMap (or an `authentik-*-blueprint` Secret) anywhere in
# the tree that no authentik release lists under `blueprints.configMaps`/`secrets` - tree-wide on
# purpose, since the chart mounts by name inside the release's own namespace only and a blueprint
# committed into the wrong namespace is mounted by nothing; a listed name with no such object; a
# mounted ConfigMap the worker cannot discover, which is three cases from authentik's own pass
# (blueprints/v1/tasks.py:126-143) - no `.yaml` key at all, no `.yaml` body parsing to a mapping with
# `entries`, or a `version` that is not 1; a mounted name absent from the worker's reloader
# annotation, which is the slow-landing case and the one that reads as "my change did nothing"; that
# annotation naming an object that no longer exists; and a tree with no authentik HelmRelease or an
# unreadable `blueprints` block, so it cannot pass vacuously.
#
# Keyless, so it runs in check-ci too: it reads names, annotations, and plaintext ConfigMap bodies.
# Its honest limits are in the tool's docstring - above all, it proves a mount is wired and its body
# parses, never that the worker applied the blueprint or that the blueprint was valid.
blueprint-mount-check:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "blueprint-mount-check: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "blueprint-mount-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	{ for d in $(KUSTOMIZE_DIRS); do kubectl kustomize "$$d" || exit 1; printf -- '---\n'; done; } \
	  | python3 tools/blueprint-mount-check.py

# outpost-binding-check: the outpost's own admission set, asserted rather than described.
#
# Since #242 and #246 took the forwardAuth Middleware off both Grafanas, one host is left gated by this
# outpost for group membership: tesla.titan.arrieta.eu. Its own login is Tesla's OAuth, which proves a
# person and not a household, so the `tesla` application's three bindings are the only group gate that
# host has - and grafana-oidc-check asserts the binding set for the two Grafana applications while
# nothing at all asserted this one. blueprint-mount-check proves each binding names a group this tree
# declares (a typo denies); it never asks whether the set is the reviewed one. Drop a binding and the
# car's location history admits a wider crowd behind a healthy-looking login page.
#
# It also pins the three provider values the surrounding prose leans on - one proxy provider,
# forward_domain, cookie_domain over the apex, and skip_path_regex unchanged - because "the outpost is
# in front of this host" and "exempting a path exempts it on every host" are both claims about those
# values, and the last of them is the reason docs/teslamate-runbook.md §9 declined to exempt
# /live/websocket.
#
# Keyless: it reads one plaintext blueprint ConfigMap in the tree, so it runs in check-ci too. Its
# honest limits are in the tool's docstring - above all, committed bindings are not applied bindings.
outpost-binding-check:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "outpost-binding-check: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "outpost-binding-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	python3 tools/outpost-binding-check.py .

# opencloud-check: the OpenCloud admission set, asserted rather than described.
#
# OpenCloud's Application shipped with no policy binding, so authentik answered
# AppAccessWithoutBindings and any authenticated account could reach files.titan.arrieta.eu; the
# three bindings in the blueprint are now the entire admission gate for that host, since
# ingress-auth-check records no proxy middleware there. blueprint-mount-check only proves each bound
# group is declared somewhere, not that the set is the reviewed one. This pins the application
# slug/id, policy_engine_mode: any, the exact three-group union, and requires the two same-blueprint
# groups to use !KeyOf handles so a cold restore cannot silently lose their bindings.
#
# Keyless, so it runs in check-ci too: it reads one plaintext blueprint ConfigMap in the tree.
opencloud-check:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "opencloud-check: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "opencloud-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	python3 tools/opencloud-check.py .

# backup-coverage: every PVC that opted in to backup is reachable by a runner, and the four
# separate files that have to agree about it do agree.
#
# The backup stage discovers volumes by annotation instead of enumerating them, which is the only
# way a coder workspace volume (named by a UUID that changes when the workspace is rebuilt) can be
# covered at all. The cost is that scope now lives in an annotation, and a PVC in a namespace with
# no runner, or no Reflector mirror, or no Role, is never backed up and never complains. secret-refs
# cannot see this: the jobs that consume the mirrored Secret are created at runtime and are not in
# the tree, so it passes correctly and sees nothing.
#
# Keyless, so it runs in check-ci. Its honest limit is in its docstring: it proves the tree agrees
# with itself, not that a backup ran.
backup-coverage:
	@command -v python3 >/dev/null 2>&1 \
	  || { echo "backup-coverage: python3 is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "backup-coverage: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	{ for d in $(KUSTOMIZE_DIRS); do kubectl kustomize "$$d" || exit 1; printf -- '---\n'; done; } \
	  | python3 tools/backup-coverage-check.py

# chart-values-check: ask each chart whether this tree's values would render.
#
# PR #176 bumped cert-manager-webhook-ovh 0.6.0 -> 0.9.19 and every gate here went green on
# values the chart refuses. Chart 0.7.0 added values.schema.json, which requires
# issuers[].ovhAuthenticationMethod and rejects the old consumerKeyRef name, so helm fails
# before it applies anything and the HelmRelease sits red while the old pod keeps serving.
# No existing gate could see it: the HelmRelease object is legal, its `values` map is
# x-kubernetes-preserve-unknown-fields in the Flux CRD, and dry-run asks the API server about
# the object rather than about the chart. The only authority on a chart's value contract is
# the chart.
#
# Needs helm and network, so it is in `check` and in its own CI job, and deliberately NOT in
# check-ci. Set CHART_CHECK_CACHE=<dir> to keep pulled charts between runs; without it every
# run re-downloads all nine. Its honest limits are in the tool's docstring - above all, it
# proves the values render, not that the rendered manifest is what was meant.
# traefik-exposure-check: prove the Flux-managed Traefik is actually reachable from outside.
#
# This exists because "the HelmRelease is Ready" is not the property anyone cares about. A Service
# with an empty or mis-named externalIPs list renders fine, applies fine, and leaves the release
# Ready while nothing answers on 80/443 - the exact shape of failure this repo keeps meeting.
# chart-values-check proves the values render; this proves the rendered Service is the one the
# cutover was designed to produce: ClusterIP, carrying the node address, with the traffic policy
# that only that combination makes legal, and with the IngressClass actually claimed.
#
# Needs helm and the network, so it is in `check` and in the chart-gate CI job, not in check-ci.
traefik-exposure-check:
	@command -v helm >/dev/null 2>&1 \
	  || { echo "traefik-exposure-check: helm is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "traefik-exposure-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	python3 tools/traefik-exposure-check.py

chart-values-check:
	@command -v helm >/dev/null 2>&1 \
	  || { echo "chart-values-check: helm is missing - refusing to report clean"; exit 1; }; \
	python3 -c 'import yaml' >/dev/null 2>&1 \
	  || { echo "chart-values-check: PyYAML is missing (pip install pyyaml) - refusing to report clean"; exit 1; }; \
	python3 tools/chart-values-check.py

# py-deps: fail with an instruction instead of a traceback.
#
# Five gates - kustomize-listing, crd-field-check, oidc-check, db-url-check and the sopsload module
# behind two of them - import PyYAML, and nothing outside the CI workflow said so. The workflow has
# always installed it (`python3 -c 'import yaml' || pip install pyyaml`), so the dependency was known
# to the machine that runs the gates in CI and unknown to the person running them on a laptop. It
# surfaced as `ModuleNotFoundError: No module named 'yaml'` printed between stage lines, which reads
# like a cluster fault rather than a missing package.
#
# First prerequisite of both `check` and `check-ci`, so the instruction arrives before the tracebacks.
py-deps:
	@python3 -c 'import yaml' 2>/dev/null || { \
	  echo "py-deps: FAIL - python3 has no PyYAML."; \
	  echo "py-deps:        kustomize-listing, crd-check, oidc-check, db-url-check and sopsload all import it."; \
	  echo "py-deps:        install it:  python3 -m pip install pyyaml"; \
	  echo "py-deps:        (CI does exactly this; see .github/workflows/offline-gate.yml)"; \
	  exit 1; }
	@echo "py-deps: python3 with PyYAML present"

# dry-run: ask the real API server whether it would accept every object this tree builds.
#
# This exists because of one specific failure: a PersistentVolumeClaim LimitRange carrying `default`
# and no `max` is invalid, and it passed kustomize build, passed every offline gate, and passed
# review - then took the whole apps stage down on merge, because kustomize-controller server-dry-runs
# every object and aborts the stage on the first rejection. No vendored CRD covers core types and the
# OpenAPI schema does not encode that rule either. The API server is the only authority on it.
#
# Server dry-run needs write authorization for the objects it validates, so the read-only k8s-reader
# identity cannot run it - it answers Forbidden, which was checked rather than assumed. It is
# therefore not part of `check`: with no context it skips out loud, the way `scan` reports a missing
# ggshield instead of pretending to have scanned.
#
#   make dry-run DRYRUN_CONTEXT=<admin kube context>
#
# One case it cannot validate, and it is structural rather than a gap to close: a stage that introduces
# a Namespace AND namespaced objects in the same change. Server-side dry-run persists nothing, so the
# Namespace is accepted and then is not there for the objects after it, even inside one invocation.
# The script reports that as SKIPPED with the stage named, not REJECTED - a red gate on a correct tree
# is how you end up running the gate with the flag that ignores it - and a skipped stage is said out
# loud in the summary as not a pass. The fix is to land the Namespace as its own change first; see
# scripts/dry-run-check.sh for the three conditions that keep the skip narrow.
dry-run:
	@scripts/dry-run-check.sh "$${DRYRUN_CONTEXT}"

# kustomize-listing: every manifest under apply/ has to be named by a kustomization, or Flux never
# sees it. `kustomize build` on a directory does not care, so the failure is a manifest that is
# committed, reviewed, green, and never applied - which is how coder's Database and DatabaseRole sat
# unlisted for a whole task. secrets-placement does this job for Secrets; this does it for the rest.
# Keyless, so it runs in check-ci too.
kustomize-listing:
	@python3 tools/kustomize-listing.py apply

# db-url-check: when an app takes its database as one URL with the password inline, and
# CloudNativePG takes the same password as a separate basic-auth Secret, the password is
# committed twice and nothing but a gate ties the two copies together. Rotating one and
# forgetting the other looks like a broken database.
#
# Deliberately NOT in check-ci, unlike release-secrets: it has to read the Secret values, and
# every Secret here is sops-encrypted, so CI without the age key could only skip it. A gate
# that skips is a gate that lies, so the tool refuses to report clean when decryption fails,
# and the gate lives with validate - local, key in hand. Same rule as validate, same reason.
db-url-check:
	@python3 tools/db-url-check.py --root apply

# oidc-check: coder's OIDC client now exists in three places - the reviewed blueprint template in
# git, the rendered Secret authentik actually applies, and coder's own copy of the same two values.
# Every way those can disagree is silent: a login failure that reads like a coder bug, or a Secret
# that applied but was never mounted, which looks exactly like a blueprint that was never written.
# Same key requirement as db-url-check, so same place in the gate list: it reads Secrets, so it is
# a local gate, not a CI one.
oidc-check:
	@python3 tools/oidc-check.py apply

# grafana-oidc-check: the same class of problem, one credential further along. Grafana's OIDC client
# lives in four places — the reviewed template, the rendered blueprint authentik applies, Grafana's own
# Secret, and the redirect URI authentik will match the callback against. A hostname rename that moves
# GF_SERVER_ROOT_URL without moving the redirect URI is the specific mistake this catches, and this
# repo renamed that host once. Reads Secrets, so a local gate, not a CI one.
grafana-oidc-check:
	@python3 tools/grafana-oidc-check.py apply

# observability-oidc-check: the same four-way agreement, one Grafana further along. Same script,
# different variant — see spec §9 of the 2026-10-21 Grafana design for why a fork was declined. The
# variant is not optional: an unrecognised --variant exits non-zero rather than quietly falling back
# to tesla and reporting a clean run over the wrong Grafana.
# Both variants also assert the application's group bindings, exactly and as a union (`any`): since
# grafana.titan's forwardAuth Middleware was removed 2026-11-05 (docs/grafana-runbook.md §10) those
# bindings are the only thing admitting anyone, and blueprint-mount-check cannot see them because it
# never reads Secret content and these blueprints ship as Secrets.
observability-oidc-check:
	@python3 tools/grafana-oidc-check.py apply --variant=observability

# open-webui-oidc-check: the same class again, with two traps the coder and Grafana gates cannot
# express. open-webui's client lives in the reviewed template, the rendered blueprint, and the app's
# own Secret, and the HelmRelease must mount it — mounting is not applying, and docs/authentik-runbook.md
# §5 is what that costs. It also rejects the two app defaults that turn a working login into a silent
# 403: OAUTH_ROLES_CLAIM not being `groups`, and OAUTH_ALLOWED_ROLES left at `user,admin`, which matches
# no authentik group name. And it asserts the Application's admission bindings (`titan-family` |
# `titan-openwebui-admins`, exactly, under `policy_engine_mode: any`): with no binding authentik admits
# every authenticated account. Reads Secrets, so a local gate, not a CI one.
open-webui-oidc-check:
	@python3 tools/open-webui-oidc-check.py --root apply

# mealie-check: Mealie's OIDC client lives in the reviewed template, the rendered blueprint and the
# app's own Secret, the HelmRelease must mount it, and the redirect URI Mealie sends is derived from
# its BASE_URL rather than configured — so a host edit on one side silently breaks the other. On top of
# the OIDC half this gate also compares the database password across two namespaces, which no existing
# gate does: `db-url-check` is reference-driven and looks for DATABASE_URL / PG_CONNECTION_URL, and
# Mealie takes POSTGRES_* instead, so the generic gate never sees this app at all. It also rejects
# OIDC_REQUIRES_EMAIL_VERIFICATION's v3.21.0 default, which authentik's own email scope mapping
# contradicts (see authentik/blueprints-coder.yaml). Reads Secrets, so a local gate, not a CI one.
mealie-check:
	@python3 tools/mealie-check.py --root apply

# sure-check: Sure is a HelmRelease, and every existing gate is shape-bound in a way that misses it.
# `db-url-check` walks a HelmRelease env named *PG_CONNECTION_URL or a Deployment's DATABASE_URL — Sure
# is a HelmRelease carrying DATABASE_URL, so that gate reports zero references and passes vacuously.
# `crd-check` walks vendored CRDs and `namespace-check` walks namespaces; neither looks inside a
# HelmRelease values block, which is where all of Sure's configuration lives. So this gate reads the
# values directly: the OIDC client across blueprint/Secret/mount, DATABASE_URL against CNPG's copy and
# against the `sure` role rather than the CNPG superuser, and the chart defaults that fail silently —
# existingSecret not wiring OPENAI_ACCESS_TOKEN, /rails/storage not mounted or mounted from a volume or
# a claim that does not exist, the PVC left on the deleting storage class, a wrong ingress className, a
# Redis with no --requirepass or no probe, Reloader reading only podAnnotations, the subcharts that must
# stay off, and the reasoning-model token budget. ONBOARDING_STATE is checked with an acknowledgement
# marker rather than a bare ban, because the documented bring-up sequence needs it open for exactly one
# reconcile. Its honest limit is in its docstring: it proves ALLOWED_OIDC_DOMAINS is non-empty and cannot
# prove it names the domain of the identity that will sign in — and a non-empty list is exclusive.
# Reads Secrets, so a local gate, not a CI one.
sure-check:
	@python3 tools/sure-check.py --root apply

# vikunja-check: Vikunja's OIDC client lives in the reviewed template, the rendered blueprint and the
# app's own Secret, and the mount is a fourth place nothing else reads. It also compares the database
# password across two namespaces, which no existing gate does: `db-url-check` is reference-driven on
# DATABASE_URL / *PG_CONNECTION_URL and Vikunja takes split VIKUNJA_DATABASE_* keys, so the generic
# gate reports zero references and passes vacuously on this app. And it is the only place that knows
# the mail FROM must equal the mailbox, because SPOOF_PROTECTION on the relay makes that structural.
# Reads sops-encrypted values, so it is in `check` and not `check-ci` — same rule as `validate`.
vikunja-check:
	@python3 tools/vikunja-check.py --root apply

# portfolio-prism-check: prove Portfolio Prism's OIDC client, its mount, the app's env and the
# rendered blueprint Secret have not been edited apart.
#
# This gate exists because the app served zero requests for its first three days with every gate in
# this repo green. Two causes, both invisible offline: the blueprint identified its provider with
# `identifiers: slug:`, a field OAuth2Provider does not have, so authentik failed the whole
# BlueprintInstance and nothing in the file ever applied; and the deployment never set
# ROCKET_ADDRESS, so Rocket bound 127.0.0.1, the kubelet probes got connection refused, and the pod
# was never Ready. Neither is a schema violation, so crd-check, kustomize-check and dry-run all pass
# on both. What caught them was reading files no gate was reading - which is what this now does.
#
# Reads Secrets, so a local gate, not a CI one.
portfolio-prism-check:
	@python3 tools/portfolio-prism-check.py --root apply
