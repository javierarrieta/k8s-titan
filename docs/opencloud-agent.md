# OpenCloud agent credential — `techdelivery_agent`

An OpenCloud account for AI agents (hermes / pi) that must read and write files over WebDAV/OCS.
This doc is the record of what the credential is, why it is shaped this way, and how to mint and
rotate it. There is deliberately **nothing else in the tree**: no blueprint entry, no Secret, no
kustomization line — the token lives out of tree, wherever the agent runs.

## Why an app token and not something else

OpenCloud authenticates humans through authentik only — `OC_EXCLUDE_RUN_SERVICES=idp` in
`apply/50-apps/opencloud/opencloud.yaml`, so there is no password login page and an agent cannot do
an OIDC authorization-code flow. Two machine-ish alternatives were considered and rejected:

- **OpenCloud service accounts** (`OC_SERVICE_ACCOUNT_ID` / `OC_SERVICE_ACCOUNT_SECRET`, already set
  in the manifest because `Validate()` requires them). Upstream's `services/auth-service/README.md`:
  service accounts "are user accounts that are only used for **inter service communication**", have
  "**no personal space**", "do not show up in user lists", "cannot login via the UI", and only the
  `admin` service user exists "for now". They are the deployment's own internal identity, not an
  external agent credential, and there is no supported way to hand one to WebDAV.
- **The machine auth API key** (`OC_MACHINE_AUTH_API_KEY`). Cluster-wide privileged: it mints tokens
  impersonating **any** user. The opposite of a bounded blast radius.

App tokens via `auth-app` are the supported bridge for clients that cannot speak OIDC, and the
mechanism is already proven on this deployment: the nightly drive-sync job authenticates with one
(`docs/drive-sync.md` §3). The difference here is only that the token belongs to a **dedicated
user**, so the blast radius is that user's files and revocation is one click, instead of being a
second token on an operator's own account.

## Why the user is not in a blueprint

`identity-blueprint.yaml` has precedent for `authentik_core.user` entries — but those use
`type: service_account`, authentik's own API-token-only user type, which **cannot log in
interactively**. This user needs exactly one interactive login (step 2 below) to trigger
autoprovisioning and mint the app token, so it is a regular internal user, created once in the
authentik UI. One identity, created by hand, recorded here — not configuration that needs to be in
git.

**The username is `techdelivery_agent`, underscores included, and that is verified, not assumed.**
authentik's `User` extends Django's `AbstractUser` and does not override the `username` field's
validators (`authentik/core/models.py` on `main`, checked 2026-12-17), so Django's
`UnicodeUsernameValidator` applies: `^[\w.@+-]+$`, where `\w` includes `_`.

## Minting (once, all in UIs)

1. **authentik** → create user `techdelivery_agent` (regular internal user), set a temporary
   password, and add it to `opencloudUser`. No roles. The OpenCloud Application's admission
   bindings require membership of `titan-family`, `opencloudUser`, or `opencloudAdmin` before the
   interactive OIDC login in step 2 is authorized, independent of the role driver.
2. **Log in at `files.titan.arrieta.eu` as `techdelivery_agent`.** Autoprovisioning
   (`PROXY_AUTOPROVISION_ACCOUNTS=true`) creates its Personal space. Note the account UUID on the
   **Preferences** page — see the username note below.
3. Account menu → **Manage account → App Tokens → New**, choose an expiry, copy immediately — it is
   shown once. Store the token out of tree, wherever the agent runs.
4. **Delete the temporary password** in authentik. From here the user cannot log in interactively at
   all; the app token is its only credential.

`AUTH_APP_ENABLE_IMPERSONATION` is deliberately unset in `opencloud.yaml` ("Do NOT use in productive
deployments"), so an admin cannot mint a token *for* this user — minting and rotation require a
login as it, i.e. the temporary-password dance again. That is the point of leaving it unset.

## What the agent uses

Basic auth against WebDAV (`/remote.php/dav/…`) or the OCS/Graph APIs:

- **username:** `techdelivery_agent` — the login name **is** the valid WebDAV username, verified
  for this account itself: PROPFIND on the Personal space root returned `207` on 2026-12-17 (and
  for `javier` in `docs/drive-sync.md` §3), against OpenCloud's own warning that under
  autoprovisioning "only the UUID can be used". **If an account ever 401s on the login name, the
  UUID from the Preferences page is the fallback** — that is the first thing to try.
- **password:** the app token.

Shared spaces need no git change: share a space or folder to `techdelivery_agent` in the OpenCloud
UI, same as sharing to any user.

## Rotation

Log in as `techdelivery_agent` (temporary password again — see the impersonation note), revoke the
token under Manage account → App Tokens, mint a new one, update wherever the agent reads it, delete
the password.

## Caveats worth knowing before trusting this

- **No backup.** Anything the agent writes into its OpenCloud space has no backup of any kind:
  `files/opencloud-data` is the documented restic exclusion (`AGENTS.md`), and its blob bucket is
  not mirrored either. Treat agent-side files as copy-only-elsewhere data.
- **Bearer token.** With no expiry chosen at mint time, revocation is the only lever; a leaked token
  is a leaked credential for that user's files. Same risk class as the drive-sync token, isolated to
  one user.
- **Do not rename the user in authentik.** OpenCloud keys accounts on `preferred_username` (the
  trade recorded in the header of `apply/50-apps/auth/opencloud-blueprint.yaml`): a rename makes
  OpenCloud see a brand-new account and the old one keeps its files.
- **Interactive login requires group admission.** The OpenCloud Application's policy bindings
  (`apply/50-apps/auth/opencloud-blueprint.yaml`) admit only `titan-family`, `opencloudUser`, and
  `opencloudAdmin`, so `techdelivery_agent` must be in `opencloudUser` before any minting or rotation
  login. `PROXY_ROLE_ASSIGNMENT_DRIVER` is `default` today (`opencloud.yaml:418`); the parked flip to
  `oidc` changes role assignment as well, and whether app-token auth is affected the same way has not
  been measured. Re-check `docs/opencloud-admin.md` before that flip, not after.
