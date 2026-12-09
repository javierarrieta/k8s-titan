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
  echo "is what you want. A changed Secret does not restart a pod that reads it via env (spec"
  echo "§2 D11 comment; llm.yaml records the trap), so the pod has to be restarted one way or the"
  echo "other: the Deployment carries reloader.stakater.com/auto (apply/50-apps/jev/jev.yaml) and"
  echo 'does it for you, and `kubectl -n apps rollout restart deploy/jev` is the manual fallback.'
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
