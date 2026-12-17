#!/usr/bin/env python3
"""opencloud-check: OpenCloud's admission set, asserted instead of described.

OpenCloud's Application carried no policy binding until #388, so authentik answered
AppAccessWithoutBindings (core/apps.py:16), "Applications with no policies bound can be accessed by
any user". With PROXY_ROLE_ASSIGNMENT_DRIVER=default the proxy never consulted the opencloudUser or
opencloudAdmin groups either, so every authentik account could reach files.titan.arrieta.eu. The
three policy bindings in apply/50-apps/auth/opencloud-blueprint.yaml are now the only admission gate
for that host, and this gate pins the reviewed shape so a later edit cannot drop, widen, or mispoint
one without a second review.

WHAT IT CHECKS, all of it from the plaintext blueprint ConfigMap in the tree:

  1. The blueprint has exactly one Application with slug `opencloud`, id `opencloud-application`,
     state present, and `policy_engine_mode: any` written out.
  2. opencloudUser and opencloudAdmin are declared in this same blueprint with an `id:` handle, and
     the two bindings name them with `!KeyOf`. A `!Find` against an object this same import creates
     cannot see it (tesla-outpost-blueprint.yaml:99-103); the gate refuses that silent cold-restore
     loss instead of only verifying the group name exists somewhere in the tree.
  3. Exactly three policybindings target `!KeyOf opencloud-application` with orders 0, 1, and 2,
     state present, no attrs besides `group`, and resolve to exactly the reviewed set
     {titan-family, opencloudUser, opencloudAdmin}. `titan-family` belongs to identity-blueprint.yaml,
     so it is referenced through `!Find [authentik_core.group, [name, titan-family]]` and depends on
     that blueprint having applied first on a cold restore.

HONEST LIMITS: this reads the committed tree, never authentik's database or applied bindings, and it
does not prove group membership. It reads this one plaintext blueprint; another blueprint that adds a
binding to the same application would not be visible here, though blueprint-mount-check covers mounts
and the app is plaintext in review. Keyless, so it runs in check-ci.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sopsload import load_tolerating_tags  # noqa: E402

import yaml  # noqa: E402

BLUEPRINT_PATH = "apply/50-apps/auth/opencloud-blueprint.yaml"
BLUEPRINT_KEY = "opencloud.yaml"
APP_MODEL = "authentik_core.application"
BINDING_MODEL = "authentik_policies.policybinding"
GROUP_MODEL = "authentik_core.group"
APP_SLUG = "opencloud"
APP_ID = "opencloud-application"
POLICY_ENGINE_MODE = "any"
LOCAL_GROUPS = ("opencloudUser", "opencloudAdmin")
EXPECTED_GROUPS = {"titan-family", "opencloudUser", "opencloudAdmin"}
EXPECTED_ORDERS = [0, 1, 2]


def find_value(tag, model, key):
    """Value of a rebuilt `!Find [model, [key, value]]` tag, or None if this is not that shape."""
    if not (isinstance(tag, list) and len(tag) == 3 and tag[0] == "!Find"):
        return None
    if tag[1] != model or not isinstance(tag[2], list) or len(tag[2]) != 2 or tag[2][0] != key:
        return None
    return tag[2][1]


def keyof(value):
    """The name inside a rebuilt `!KeyOf NAME`, or None."""
    if isinstance(value, str) and value.startswith("!KeyOf "):
        return value.split(None, 1)[1].strip()
    return None


def read_plaintext(path):
    """Read the blueprint ConfigMap, refusing an encrypted body rather than shelling out to sops."""
    with open(path) as fh:
        text = fh.read()
    if "ENC[" in text and "sops:" in text:
        raise SystemExit(
            f"FAIL: {path} is sops-encrypted. This gate is keyless and runs in check-ci; keep the "
            "blueprint plaintext ConfigMap or move the assertion to a gate that runs with the age key.")
    return text


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    path = os.path.join(root, BLUEPRINT_PATH)
    if not os.path.isfile(path):
        print(f"FAIL: {BLUEPRINT_PATH} is missing - OpenCloud's admission set has no source of truth "
              "to check")
        return 1
    try:
        docs = [d for d in yaml.safe_load_all(read_plaintext(path)) if d is not None]
    except yaml.YAMLError as exc:
        print(f"FAIL: {BLUEPRINT_PATH} is not valid YAML: {exc}")
        return 1
    if len(docs) != 1 or not isinstance(docs[0], dict):
        print(f"FAIL: {BLUEPRINT_PATH} holds {len(docs)} YAML document(s), expected exactly one "
              "ConfigMap")
        return 1
    cm = docs[0]
    if cm.get("kind") != "ConfigMap":
        print(f"FAIL: {BLUEPRINT_PATH} is kind {cm.get('kind')!r}, expected ConfigMap")
        return 1
    body = ((cm or {}).get("data") or {}).get(BLUEPRINT_KEY)
    if not body:
        print(f"FAIL: {BLUEPRINT_PATH} has no {BLUEPRINT_KEY!r} key - the worker only picks up keys "
              "ending in .yaml")
        return 1
    try:
        bp = load_tolerating_tags(body) or {}
    except yaml.YAMLError as exc:
        print(f"FAIL: the blueprint body is not valid YAML: {exc}")
        return 1

    entries = bp.get("entries") or []
    failures = []

    def fail(msg):
        failures.append(msg)
        print(f"FAIL: {msg}")

    def active(entry):
        return entry.get("state") in (None, "present")

    # The groups this blueprint creates, by local id and name.
    groups_by_id = {}
    local_groups = {}
    for e in entries:
        if e.get("model") != GROUP_MODEL:
            continue
        name = (e.get("identifiers") or {}).get("name") or (e.get("attrs") or {}).get("name")
        if name:
            local_groups[name] = e
        if e.get("id"):
            groups_by_id[e.get("id")] = name
    for name in LOCAL_GROUPS:
        entry = local_groups.get(name)
        if entry is None:
            fail(f"the blueprint declares no local group {name!r}")
        elif not entry.get("id"):
            fail(f"the local group {name!r} has no `id:` handle, so its binding cannot use !KeyOf")
        elif not active(entry):
            fail(f"the local group {name!r} has state {(entry.get('state'))!r}, expected present")

    apps = [e for e in entries if e.get("model") == APP_MODEL]
    if len(apps) != 1:
        fail(f"the blueprint declares {len(apps)} {APP_MODEL} entries, expected exactly one")
        app = apps[0] if apps else None
    else:
        app = apps[0]
    if app is not None:
        if app.get("id") != APP_ID:
            fail(f"the application id is {app.get('id')!r}, expected {APP_ID!r} - the bindings use "
                 "!KeyOf on this local handle")
        if (app.get("identifiers") or {}).get("slug") != APP_SLUG:
            fail(f"the application identifiers.slug is {(app.get('identifiers') or {}).get('slug')!r}, "
                 f"expected {APP_SLUG!r}")
        attrs = app.get("attrs") or {}
        if attrs.get("slug") != APP_SLUG:
            fail(f"the application attrs.slug is {attrs.get('slug')!r}, expected {APP_SLUG!r}")
        if attrs.get("policy_engine_mode") != POLICY_ENGINE_MODE:
            fail(f"the application policy_engine_mode is {attrs.get('policy_engine_mode')!r}, expected "
                 f"{POLICY_ENGINE_MODE!r} - under `all` three bindings demand membership of all three "
                 "groups at once and lock out the people they were written to admit")
        if not active(app):
            fail(f"the application entry has state {app.get('state')!r}, expected present")

    bindings = []
    for e in entries:
        if e.get("model") != BINDING_MODEL:
            continue
        target = (e.get("identifiers") or {}).get("target")
        if keyof(target) == APP_ID or find_value(target, APP_MODEL, "slug") == APP_SLUG:
            bindings.append(e)

    groups = []
    orders = []
    for binding in bindings:
        target = (binding.get("identifiers") or {}).get("target")
        if keyof(target) != APP_ID:
            fail(f"a policybinding targeting {APP_SLUG!r} does not use target: !KeyOf {APP_ID} "
                 f"(got {target!r}) - a same-blueprint target looked up with !Find can miss the row "
                 "created by this import")
        if not active(binding):
            fail(f"a policybinding targeting {APP_SLUG!r} has state {binding.get('state')!r}, "
                 "expected present")
        battrs = binding.get("attrs") or {}
        unexpected = sorted(set(battrs) - {"group"})
        if unexpected:
            fail(f"a policybinding targeting {APP_SLUG!r} sets attrs {unexpected}; only `group` is "
                 "reviewed")
        group_ref = battrs.get("group")
        group_id = keyof(group_ref)
        group_name = groups_by_id.get(group_id) if group_id is not None else None
        kind = "!KeyOf"
        if group_id is None:
            group_name = find_value(group_ref, GROUP_MODEL, "name")
            kind = "!Find"
        if group_name is None:
            fail(f"a policybinding targeting {APP_SLUG!r} has an unresolved group reference "
                 f"{group_ref!r}; it does not name a group this gate can check")
            continue
        if group_name in LOCAL_GROUPS and kind != "!KeyOf":
            fail(f"the binding for local group {group_name!r} uses {kind}, not !KeyOf - !Find cannot "
                 "see a group created by the same blueprint import and would lose the binding on a "
                 "cold restore")
        elif group_name not in LOCAL_GROUPS and kind != "!Find":
            fail(f"the binding for {group_name!r} uses {kind}, expected !Find [authentik_core.group, "
                 "[name, titan-family]] because that group belongs to identity-blueprint.yaml")
        groups.append(group_name)
        order = (binding.get("identifiers") or {}).get("order")
        if not isinstance(order, int) or isinstance(order, bool):
            fail(f"a policybinding targeting {APP_SLUG!r} has order {order!r}, expected an integer")
        else:
            orders.append(order)

    if not bindings:
        fail(f"the blueprint binds no policy to the {APP_SLUG!r} application - with no binding "
             "authentik's engine admits every authenticated account")
    else:
        if len(bindings) != len(EXPECTED_GROUPS):
            fail(f"the blueprint has {len(bindings)} policybindings targeting {APP_SLUG!r}, expected "
                 f"{len(EXPECTED_GROUPS)}")
        if sorted(groups) != sorted(EXPECTED_GROUPS):
            fail(f"the {APP_SLUG!r} application is bound to {sorted(set(groups))}, expected exactly "
                 f"{sorted(EXPECTED_GROUPS)}")
        if sorted(orders) != EXPECTED_ORDERS:
            fail(f"the binding orders are {orders}, expected {EXPECTED_ORDERS}")

    if failures:
        print(f"opencloud-check: {len(failures)} problem(s)")
        return 1
    print(f"opencloud-check: application {APP_SLUG!r} bound to exactly {sorted(set(groups))} under "
          f"policy_engine_mode {POLICY_ENGINE_MODE!r}; orders {sorted(orders)}; "
          f"{len(bindings)} binding(s) checked")
    return 0


if __name__ == "__main__":
    sys.exit(main())
