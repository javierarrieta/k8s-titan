#!/usr/bin/env python3
"""Fail if open-webui's OIDC wiring has drifted apart.

Four things have to agree and nothing else ties them together:

  1. authentik/blueprints-open-webui.yaml  - the reviewed template, with ${...} placeholders
  2. apply/10-secrets/authentik-open-webui-blueprint.yaml - the rendered artifact authentik applies
  3. apply/50-apps/open-webui/open-webui.yaml - the app's own copy of the client id/secret
  4. the HelmRelease actually mounting the blueprint

Item 4 is the one that burned this cluster before: docs/authentik-runbook.md §5 records a blueprint
that was committed, reviewed and green, and never mounted - indistinguishable from one never written.
Item 3 is the same class of failure with a different symptom: coder's client id drifted from the
blueprint's and nothing noticed (docs/coder-oidc-federation-runbook.md §4).

It also checks the two settings that turn a working login into a silent 403, because both defaults
are traps: OAUTH_ROLES_CLAIM must be `groups` for OAUTH_ADMIN_ROLES to mean anything, and
OAUTH_ALLOWED_ROLES left at its default `user,admin` matches no authentik group name and denies
every non-admin.

It also asserts the admission decision itself, which #386 and #388 found unguarded for Sure and
OpenCloud: the rendered blueprint must bind the `open-webui` Application to exactly `titan-family`
and `titan-openwebui-admins` (`policy_engine_mode: any`, so either group admits), and every matching
binding row must be present, target the right Application, and name a group through the reviewed
`!Find` form. With no binding, authentik's engine admits every authenticated account — and
open-webui's OAUTH_ALLOWED_ROLES=* would make each of them a user. A binding naming a group that does
not exist denies rather than allows, so the exact set is asserted by equality, not "at least one".

Fixtures may be plaintext; real secrets are sops-encrypted. A file that looks encrypted but does not
decrypt is reported, never silently skipped.
"""
import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sopsload import declared_groups, find, load_docs, load_tolerating_tags, secret_key  # noqa: E402

# The group that decides who is an open-webui admin. Switched off authentik's own `authentik Admins`
# on 2026-10-29 so narrowing this app's admin no longer touches every other consumer of that group.
ADMIN_GROUP = "titan-openwebui-admins"
# The object policy bindings attach to, and the exact set that may reach open-webui at all. `titan-family`
# answers "may this person reach the app"; `titan-openwebui-admins` is needed so an app bound only to the
# family still has an admin when family membership changes. Under `any` a member of either group gets in;
# anyone outside both is refused by authentik before a token exists.
APP_MODEL = "authentik_core.application"
APP_SLUG = "open-webui"
BINDING_MODEL = "authentik_policies.policybinding"
GROUP_MODEL = "authentik_core.group"
POLICY_ENGINE_MODE = "any"
ADMISSION_GROUPS = {"titan-family", ADMIN_GROUP}

HOST = "open-webui.titan.arrieta.eu"
# Both candidate callback paths, each strict. Open WebUI computes its own redirect URI with
# request.url_for('oauth_login_callback', provider='oidc') (utils/oauth.py:1919 at v0.12.3), and
# main.py:2932-2933 binds TWO routes to that handler name: /oauth/{provider}/login/callback (the
# current path) and /oauth/{provider}/callback (the legacy one). Starlette's url_for returns the
# FIRST matching route and decorator order applies bottom-up, so the legacy path is the one the app
# actually sends - but that is an inference from source, not a measurement, so both are registered
# and the first real login narrows this list. A prefix match would be a redirect bypass, hence strict.
REDIRECTS = [f"https://{HOST}/oauth/oidc/callback",
             f"https://{HOST}/oauth/oidc/login/callback"]
PLACEHOLDERS = ("${OPEN_WEBUI_OIDC_CLIENT_ID}", "${OPEN_WEBUI_OIDC_CLIENT_SECRET}")


def provider_of(entries, name="open-webui"):
    for e in entries:
        if e.get("model", "").endswith("oauth2provider") and e.get("identifiers", {}).get("name") == name:
            return e.get("attrs", {})
    return None


def find_value(tag, model, key):
    """Value of a rebuilt `!Find [model, [key, value]]` tag, or None if this is not that shape.

    `load_tolerating_tags` turns an authentik tag into a plain list - `["!Find", model, [key, val]]` -
    because PyYAML's safe loader rejects the tag outright. Matching the rebuilt structure rather than
    the raw text is what stops this passing when someone writes the same lookup with the arguments
    swapped or the inner pair flattened.
    """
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


def bindings_for(entries, app_id, slug):
    """The policybinding entries that target the application, in either reference form.

    A binding names its target as `!KeyOf <local id>` when the target is declared in the same blueprint
    with an `id`, or as `!Find [authentik_core.application, [slug, ...]]` when it is looked up. Matching
    only one form means rewriting the other silently detaches the binding from the application it was
    gating - and a detached binding still looks like a binding in the file.

    `app_id` is guarded rather than compared bare: a missing `id` yields None, and `keyof()` returning
    None for a target that is not a recognised shape would otherwise match it and pull in every binding
    in the blueprint.

    Rows with `state: absent` are returned deliberately so the caller can reject them; filtering them
    here would turn a deletion into an unreviewed pass.
    """
    out = []
    for e in entries or []:
        if e.get("model") != BINDING_MODEL:
            continue
        target = (e.get("identifiers") or {}).get("target")
        if find_value(target, APP_MODEL, "slug") == slug:
            out.append(e)
        elif app_id is not None and keyof(target) == app_id:
            out.append(e)
    return out


def check_admission(entries, fail):
    """Assert the Application row and its exact reviewed policy-binding set."""
    rapp = next((e for e in entries
                 if e.get("model") == APP_MODEL
                 and (e.get("identifiers") or {}).get("slug") == APP_SLUG), None)
    if rapp is None:
        fail(f"the rendered blueprint declares no {APP_MODEL} with slug {APP_SLUG!r}. Under "
             "issuer_mode: per_provider the application's slug IS the issuer path, and it is what a "
             "policy binding attaches to, so with none in the blueprint neither the issuer nor the "
             "admission set can be checked")
        return
    rapp_attrs = rapp.get("attrs") or {}
    rapp_state = rapp.get("state")
    if rapp_state not in (None, "present"):
        fail(f"the {APP_SLUG} application entry has state {rapp_state!r}, expected present. An absent "
             "entry deletes the row it identifies while still carrying the attrs below, so the binding "
             "checks would be reading an object authentik no longer has")
    if rapp_attrs.get("slug") != APP_SLUG:
        fail(f"the blueprint's application attrs.slug is not {APP_SLUG!r} while its identifier slug is. "
             "The identifier decides which row is updated and the attrs decide what is written to it, so "
             "the issuer authentik publishes stops matching the one open-webui is configured with and "
             "every login fails on a token from an issuer it never configured")
    mode = rapp_attrs.get("policy_engine_mode")
    if mode != POLICY_ENGINE_MODE:
        fail(f"the {APP_SLUG} application's policy_engine_mode is {mode!r}, expected "
             f"{POLICY_ENGINE_MODE!r}. The two bindings are a union only under `any`; under `all` they "
             "demand membership of both groups at once and lock out everyone the set was written to admit")
    bindings = bindings_for(entries, rapp.get("id"), APP_SLUG)
    groups = []
    for binding in bindings:
        b_state = binding.get("state")
        if b_state not in (None, "present"):
            fail(f"a policy binding targeting the {APP_SLUG} application has state {b_state!r}, expected "
                 "present. An absent entry deletes the matching binding on apply while still looking "
                 "bound in the file")
        b_attrs = binding.get("attrs") or {}
        unexpected = sorted(set(b_attrs) - {"group"})
        if unexpected:
            fail(f"a policy binding targeting the {APP_SLUG} application sets attrs {unexpected}. Only "
                 "`group` is reviewed; a user/policy binding admits a subject outside the reviewed group "
                 "set, and under policy_engine_mode: any any binding grants access")
        group = find_value(b_attrs.get("group"), GROUP_MODEL, "name")
        if group is None:
            fail(f"a policy binding targeting the {APP_SLUG} application has attrs.group "
                 f"{b_attrs.get('group')!r}, which does not resolve as !Find [{GROUP_MODEL}, "
                 "[name, <group>]]. Only that reviewed reference is followed; !KeyOf or a pk lookup is "
                 "another admission subject and must not be silently dropped from the exact-set check")
        else:
            groups.append(group)
    groups = sorted(set(groups))
    if not bindings:
        fail(f"the blueprint binds no policy to the {APP_SLUG} application. With no binding authentik's "
             "policy engine admits every authenticated account, and open-webui's OAUTH_ALLOWED_ROLES=* "
             "would make each of them a user. This binding set is the entire admission decision for the "
             "instance")
    elif groups != sorted(ADMISSION_GROUPS):
        fail(f"the blueprint binds the {APP_SLUG} application to {groups}, expected exactly "
             f"{sorted(ADMISSION_GROUPS)} - missing {sorted(ADMISSION_GROUPS - set(groups))}, extra "
             f"{sorted(set(groups) - ADMISSION_GROUPS)}. Either direction changes who may sign in. If the "
             "change was deliberate, change ADMISSION_GROUPS in this script in the same commit so the "
             "decision is reviewed twice")


def env_of(deploy, name):
    for c in (((deploy.get("spec") or {}).get("template") or {}).get("spec") or {}).get("containers", []):
        for env in c.get("env") or []:
            if env.get("name") == name:
                return env.get("value")
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default="apply", help="tree to scan (a fixture root for tests)")
    args = ap.parse_args()

    docs = load_docs(args.root)
    failures = []

    def fail(msg):
        failures.append(msg)
        print("FAIL:", msg)

    # --- the blueprint: template, rendered artifact, and the mount ---------------------------
    tpl_path = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                            "authentik", "blueprints-open-webui.yaml")
    if not os.path.exists(tpl_path):
        fail(f"no reviewed template at {tpl_path}")
        tpl = None
    else:
        tpl = load_tolerating_tags(open(tpl_path).read())

    prov = provider_of(tpl["entries"]) if tpl else None
    if prov is None:
        fail("blueprints-open-webui.yaml declares no oauth2provider named open-webui")

    bp = find(docs, "Secret", "authentik-open-webui-blueprint", "auth")
    if bp is None:
        fail("no Secret authentik-open-webui-blueprint in namespace auth - the blueprint is not in the tree")
        rendered = None
    else:
        rendered, _ = secret_key(docs, "authentik-open-webui-blueprint", "auth", "open-webui.yaml")
        if rendered is None:
            fail("Secret authentik-open-webui-blueprint has no key open-webui.yaml - the worker only "
                 "picks up keys ending in .yaml")

    if rendered is not None:
        rdoc = load_tolerating_tags(rendered) or {}
        rentries = rdoc.get("entries") or []
        if not rentries:
            fail("the rendered blueprint has no `entries:` list - authentik imports nothing, and a "
                 "Secret whose key ends in .yaml but carries no entries is indistinguishable from one "
                 "that was never written")
        rprov = provider_of(rentries)
        if rprov is None:
            fail("the rendered blueprint has no oauth2provider named open-webui")
        else:
            for ph in PLACEHOLDERS:
                if ph in rendered:
                    fail(f"the rendered blueprint still carries {ph} - it was committed before "
                         "scripts/setup-open-webui-secrets.sh substituted it")
            if tpl is not None:
                # The rendered artifact must be the template with ONLY the two placeholders filled.
                expect = tpl_path
                want = open(expect).read()
                for ph in PLACEHOLDERS:
                    want = want.replace(ph, rprov.get("client_id" if "CLIENT_ID" in ph else "client_secret") or "")
                if want != rendered:
                    fail("the rendered blueprint is not the reviewed template plus the credentials - "
                         "someone edited one file and not the other")
            uris = sorted(u.get("url") for u in (rprov.get("redirect_uris") or []))
            if uris != sorted(REDIRECTS):
                fail(f"redirect_uris are {uris}, expected {sorted(REDIRECTS)}")
            if any((u.get("matching_mode") or "strict") != "strict" for u in (rprov.get("redirect_uris") or [])):
                fail("a redirect_uri is not matching_mode: strict - a prefix match is a redirect bypass")
            if "profile" not in " ".join(str(m) for m in (rprov.get("property_mappings") or [])):
                fail("the provider's property_mappings do not include the profile scope, so the "
                     "`groups` claim open-webui's role mapping reads will not be in the token")

        if rentries:
            check_admission(rentries, fail)

    hr = find(docs, "HelmRelease", "authentik", "auth")
    if hr is None:
        fail("no HelmRelease authentik/auth")
    else:
        mounted = ((hr["spec"].get("values").get("blueprints") or {}).get("secrets") or [])
        if "authentik-open-webui-blueprint" not in mounted:
            fail("the HelmRelease does not mount authentik-open-webui-blueprint, so authentik never "
                 "reads it - mounting is not applying, but not mounting is definitely not applying")

    # --- open-webui's own copy ---------------------------------------------------------------
    dep = find(docs, "Deployment", "open-webui", "open-webui")
    if dep is None:
        fail("no Deployment open-webui/open-webui")
    else:
        if env_of(dep, "OAUTH_PROVIDER_NAME") != "authentik":
            fail("OAUTH_PROVIDER_NAME is not authentik")
        if env_of(dep, "ENABLE_LOGIN_FORM") != "false":
            fail("ENABLE_LOGIN_FORM is not false - a local password form next to SSO is a second, "
                 "unbacked door")
        if env_of(dep, "ENABLE_OAUTH_SIGNUP") != "true":
            fail("ENABLE_OAUTH_SIGNUP is not true - authentik users would land on a disabled signup page")
        want_prov = f"https://auth.titan.arrieta.eu/application/o/open-webui/.well-known/openid-configuration"
        if env_of(dep, "OPENID_PROVIDER_URL") != want_prov:
            fail(f"OPENID_PROVIDER_URL is not {want_prov}")
        if "auth.titan.arrieta.eu/application/o/open-webui/" not in (env_of(dep, "OPENID_PROVIDER_URL") or ""):
            fail("OPENID_PROVIDER_URL does not name the per-provider issuer")
        if env_of(dep, "OAUTH_ROLES_CLAIM") != "groups":
            fail("OAUTH_ROLES_CLAIM is not groups - OAUTH_ADMIN_ROLES would then read a claim "
                 "authentik does not send")
        admin_roles = env_of(dep, "OAUTH_ADMIN_ROLES")
        if admin_roles != ADMIN_GROUP:
            fail(f"OAUTH_ADMIN_ROLES is {admin_roles!r}; this app's admin comes from {ADMIN_GROUP!r}, "
                 "the per-app group seeded from `authentik Admins` (switched 2026-10-29). With "
                 "ENABLE_OAUTH_ROLE_MANAGEMENT on, a group that matches nothing is a 403 rather than a "
                 "fallback role, so a wrong name locks every admin out behind a healthy-looking login.")
        groups = declared_groups(docs)
        if not groups:
            fail("no authentik_core.group declared by any blueprint in this tree - the admin-group "
                 "check below would pass vacuously")
        for required_group in sorted(ADMISSION_GROUPS):
            if required_group not in groups:
                fail(f"{required_group!r} is not declared by any blueprint in this tree. open-webui "
                     "reads the `groups` claim flat, so a role or binding naming a group that does not "
                     "exist denies or leaves the user a plain user silently - declare the group or fix "
                     "the name.")
        allowed = env_of(dep, "OAUTH_ALLOWED_ROLES")
        if allowed in (None, "user,admin"):
            fail(f"OAUTH_ALLOWED_ROLES is {allowed!r}; with OAUTH_ROLES_CLAIM=groups the default "
                 "matches no authentik group and 403s every non-admin")
        if env_of(dep, "WEBUI_URL") != f"https://{HOST}":
            fail(f"WEBUI_URL is not https://{HOST} - open-webui builds its own redirect URI from it")

        # The app's client id/secret must equal authentik's, and they arrive through envFrom, so the
        # Secret is the thing to read.
        names = [s.get("secretRef", {}).get("name")
                 for s in (dep["spec"]["template"]["spec"]["containers"][0].get("envFrom") or [])]
        sec = None
        for n in names:
            cand = find(docs, "Secret", n, "open-webui")
            if cand is not None:
                for k in ("OAUTH_CLIENT_ID", "OAUTH_CLIENT_SECRET"):
                    if (cand.get("stringData") or {}).get(k) is not None or (cand.get("data") or {}).get(k) is not None:
                        sec = cand
        if sec is None:
            fail(f"no Secret mounted into open-webui by envFrom carries OAUTH_CLIENT_ID/OAUTH_CLIENT_SECRET "
                 f"(envFrom names: {names})")
        else:
            for key, bp_key in (("OAUTH_CLIENT_ID", "client_id"), ("OAUTH_CLIENT_SECRET", "client_secret")):
                app_val, _ = secret_key(docs, sec["metadata"]["name"], "open-webui", key)
                if app_val is None:
                    fail(f"{sec['metadata']['name']} has no {key}")
                elif rendered is not None and rprov and app_val != rprov.get(bp_key):
                    fail(f"open-webui's {key} does not match the blueprint's {bp_key} - the login will "
                         "fail with invalid_client, and the two files are edited apart")

    if failures:
        print(f"open-webui-oidc-check: {len(failures)} problem(s)")
        return 1
    print("open-webui-oidc-check: blueprint, mount, app config and client all agree")
    return 0


if __name__ == "__main__":
    sys.exit(main())
