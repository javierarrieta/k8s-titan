# TeslaMate runbook

TeslaMate on titan, on the official Tesla Fleet API with self-hosted Fleet Telemetry. The design and
its rejected alternatives live in
[`docs/superpowers/specs/2026-10-16-titan-teslamate-fleet-telemetry-design.md`](superpowers/specs/2026-10-16-titan-teslamate-fleet-telemetry-design.md);
the build order and the reasoning per step live in
[`docs/superpowers/plans/2026-10-16-titan-teslamate-fleet-telemetry.md`](superpowers/plans/2026-10-16-titan-teslamate-fleet-telemetry.md).
This file is what you read at 23:00 when it has stopped working, or when you are about to rotate
something and are not sure what breaks.

**Read this before touching anything: this pipeline has carried real frames from real cars, and §10
carries the proof** (2345 `data:update` frames pushed to TeslaMate's websocket; a drive started from a
stream frame on 2026-11-25). It used to say the opposite here, and the counters that misled whoever
wrote it are the same ones that have misled checks since — §5 names them before you spend an
evening on a healthy system.

What is still true: do not treat a green `make check` here as evidence that the car is streaming, and
nothing downstream of the car is evidence until `synced: true` (§5) — and `synced: true` is Tesla
accepting a config, not the car confirming it. §10 still lists what remains unproven.

## 1. Components

```
vehicle ──TLS, SNI passthrough :443──> fleet-telemetry :8443     telemetry.titan.arrieta.eu
              └─ redis PUBLISH tesla_telemetry_V_{VIN} ──> redis (ClusterIP, ephemeral)
                        └─ forwarder PSUBSCRIBE ──HTTP POST──> streaming.titan.arrieta.eu
                                  └──wss /streaming/──> TeslaMate            tesla.titan.arrieta.eu
TeslaMate ──Fleet API (eu) + tuned polling──────────────────────────────> Tesla
          └─> CNPG Database/DatabaseRole `teslamate`  (migrated data)
Grafana ──────────────────────────────────────────────────────────> tesla-boards.titan.arrieta.eu
tesla.titan.arrieta.eu/.well-known/appspecific/ ──> nginx (the app's public key; Tesla fetches it forever)
```

Everything is in namespace `apps` except the database, which is in `databases`. All manifests are in
`apply/60-tesla/`.

| component | image | port | exposed as |
|---|---|---|---|
| `teslamate` | `teslamate/teslamate:4.3.0` | 4000 | `tesla.titan.arrieta.eu` |
| `tesla-grafana` | `teslamate/grafana:4.3.0` | 3000 | `tesla-boards.titan.arrieta.eu` |
| `tesla-fleet-telemetry` | `tesla/fleet-telemetry:v0.9.5` | 8443 telemetry, 8080 status | `telemetry.titan.arrieta.eu` (TLS passthrough) |
| `tesla-redis` | `library/redis:8.8.3-alpine` | 6379 | cluster-internal |
| `tesla-forwarder` | `library/node:22-alpine` + ConfigMap script | 8080 | cluster-internal |
| `tesla-streaming` | `ghcr.io/myteslamate/websocket:0.1.2` | 8081 | `streaming.titan.arrieta.eu` |
| `tesla-wellknown` | `nginxinc/nginx-unprivileged:1.31.7-alpine` | 8080 | `tesla.titan.arrieta.eu/.well-known/…` |

Every image is pinned by digest, including `node:22-alpine`, which is a floating tag upstream and the
only way to make it reproducible is to pin the digest. Refresh digests with the registry API, e.g.:

```bash
curl -s -H "Authorization: Bearer $(curl -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/node:pull" | jq -r .token)" \
  -H "Accept: application/vnd.docker.distribution.manifest.list.v2+json" \
  https://registry-1.docker.io/v2/library/node/manifests/22-alpine -o /dev/null -w '%{header_json}\n' | jq -r '.docker-content-digest[0]'
```

Two components are deliberately single-replica with `strategy: Recreate`:

- **`tesla-streaming`** keeps per-VIN websocket state in memory, so a telemetry POST and the car's
  websocket must land on the same pod. Two replicas means frames land on the pod with no socket.
- **`tesla-grafana`** holds an RWO PVC; a RollingUpdate would strand the new pod on a volume conflict.

## 2. Secrets

Five files in `apply/10-secrets/`, all written by `scripts/setup-tesla-secrets.sh`:

| file | name | namespace | what it is |
|---|---|---|---|
| `teslamate-secrets.yaml` | `teslamate-secrets` | `apps` | `ENCRYPTION_KEY` + the four `DATABASE_*` TeslaMate connects with |
| `teslamate-db-credentials.yaml` | `teslamate-db-credentials` | `databases` | the same password, in the `kubernetes.io/basic-auth` shape CNPG's `DatabaseRole` wants |
| `tesla-grafana-admin.yaml` | `tesla-grafana-admin` | `apps` | overrides the `admin`/`admin` the upstream Grafana image bakes into its ENV |
| `tesla-wellknown.yaml` | `tesla-wellknown` | `apps` | the Tesla application's **public** key, served at `/.well-known/appspecific/` |
| `tesla-oauth.yaml` | `tesla-oauth` | `apps` | `TESLA_AUTH_CLIENT_ID` |

The last two do not exist until the Tesla application has been registered, and are not listed in
`apply/10-secrets/kustomization.yaml` until they do. The script is idempotent **per file** for that
reason: re-running it to add the public key must not regenerate `ENCRYPTION_KEY`, which is what would
happen with a blunt `FORCE=1` and would silently make every vehicle token in the database
undecryptable.

`TESLA_AUTH_CLIENT_ID` is not a secret and would be a ConfigMap if a ConfigMap could fail loudly. A
committed placeholder builds green, reviews green, and breaks sign-in quietly; a missing Secret leaves
the pod `Pending` with an event that names it.

### The Tesla application private key is not in this cluster, and never will be

Nothing running here uses it. It signs `fleet_telemetry_config` and every future vehicle command, and
the only thing that needs it is `tesla-http-proxy`, run once from the operator's laptop
(`scripts/tesla-push-telemetry-config.sh proxy`). There is no container image for it to leak into
even if someone wanted one — verified: no Docker Hub repo for `teslamotors/vehicle-command`, and
release v0.4.1 ships no assets. Keep the private key in a password manager. If it is lost, the
application's keypair must be replaced at Tesla and every paired vehicle re-paired.

### Rotating things

| rotate | command | what else you must do |
|---|---|---|
| DB password | edit both Secret files (or `FORCE=1` the script and re-sync), then `kubectl -n databases apply -f` the `DatabaseRole` | CNPG `ALTER ROLE`s on the Secret change; TeslaMate keeps its old password in its env until restarted |
| `ENCRYPTION_KEY` | regenerate, restart TeslaMate | **every stored vehicle token becomes undecryptable** — sign in again in the UI afterwards. This is not a routine operation |
| Grafana admin password | edit `tesla-grafana-admin.yaml`, restart Grafana | — |
| `teslamate-secrets`, anything | TeslaMate is restarted by Reloader; **Grafana is not** — `kubectl --context titan -n apps rollout restart deploy/tesla-grafana` | see below |

**Reloader watches this namespace, but only rolls what is annotated.** An earlier version of this
section said Reloader "does not watch this namespace" and was "scoped to `coder`". That was wrong:
Reloader's own release lives in `apps`, the chart adds its release namespace to the watched set, the
live RBAC is a namespaced `Role` in `apps` with no ClusterRole anywhere, and `investing-agent` and
`portfolio-prism` already carry `reloader.stakater.com/last-reloaded-from`. What was actually true is
that **no workload here was annotated**, so nothing pointed at `teslamate-secrets` — which is why the
manual restart was, and for Grafana remains, the step rather than a convenience.

As of 2026-11-24 the TeslaMate Deployment carries
`secret.reloader.stakater.com/reload: teslamate-secrets`, so editing that Secret rolls TeslaMate by
itself. `tesla-grafana` carries no annotation, so it keeps running with whatever it read at start and
still needs the explicit rollout above. The general rule: Reloader acts on annotated workloads, not on
namespaces, so "nothing restarted" means check for the annotation before concluding anything about
scope.

## 3. Polling budget

**Measured 2026-11-30** from the developer dashboard (TeslaMate's own application; Home Assistant's
integration has been disabled since 2026-11-24 and contributes nothing): **EUR 8.21 over the
2026-11-23 → 11-30 window, about EUR 35/month, and every euro of it sits in the Data bucket.** The daily
figures, because this is the only place they are recorded: 11-23 €0.91, 11-24 €2.80, 11-25 €1.55,
11-26 €1.55, 11-27 €0.00, 11-28 €0.30, 11-29 €0.98, 11-30 €0.12 (partial). 11-27 is a metrics gap and
not a quiet day — both cars were demonstrably being polled — so EUR 35/month is a floor: drop that day
and the window extrapolates to EUR 41/month. Either way that is roughly **3.5× the $10/month
individual-developer discount**, and this repo already records what happens when the discount is
exceeded: the application is disabled and every Fleet Telemetry configuration is removed and **not
restored** — `superpowers/specs/2026-11-23-titan-teslamate-mqtt-home-assistant-design.md` §1, §11 here,
and Tesla's own `docs/fleet-api/billing-and-limits`.

**What is unresolved is the unit, not the money, and this section asserted the unit as fact.** Two
readings fit the same EUR 8.21:

- **A unit is a request.** Tesla: "Each request or signal in the pricing categories will be charged at
  the rate indicated", and their worked example reproduces exactly at **$0.002 per Device Data request**
  (384 requests + 4 commands at $0.001 + 4 wakes at $0.02 = $0.852). The measured rate — every day in
  that window divides out to EUR 1.98–2.00 per 1,000 units — is that same number. On this reading the
  window is ~4,105 `vehicle_data` calls, ~586 a day across two cars.
- **A unit is an endpoint group, nine per poll.** One TeslaMate poll asks for nine groups in one call:
  `elixir/lib/tesla_api/vehicle.ex:64` at tag v4.5.0 holds the literal
  `charge_state;climate_state;closures_state;drive_state;gui_settings;location_data;vehicle_config;vehicle_state;vehicle_data_combo`,
  with no env var behind it — upstream PR teslamate-org/teslamate#3373 "Add endpoints parameter" was
  closed unmerged and discussion #3493 says the endpoints are hard-coded. So there is **no
  endpoint-trimming lever** under either reading. On this reading the window is ~456 polls, ~65 a day,
  and the effective price is about EUR 18 per 1,000 polls.

**The money is identical under both readings, and that is the point: the unit decides only how many
polls produced that bill, and therefore which env var is the lever.** The endpoint-group reading is the
one this section stated as fact on 2026-11-30 and it is **withdrawn**. It has no primary source; Tesla's
published model is per request; and the measured EUR 2.00 per 1,000 is evidence *for* per-request
metering, not against it. The state machine argues against it too. On the group reading, 778 units on
2026-11-26 — a day both cars sat still — is 86 polls across two cars, one paid poll per car every 33
minutes, which is slower than any paid loop v4.5.0 produces for a parked, reachable car (see what the
variables control, below). On the request reading the same day is ~389 polls per car, one every ~3.7
minutes, which sits exactly between the 60 s loop and the `default_interval() * 2` loop. 150 units on
2026-11-28 is 17 polls under the group reading or 150 requests under the request reading; neither is
refuted by that day alone. The old "$1.50 per 1,000 calls" was a separate and smaller error: Tesla's
published rate is $2.00 per 1,000 requests, so the documented-rate correction is 1.33×, and the
remaining 9× was never more than an inference.

**The two dashboard readings in this repo disagree, and one of them is wrong.**
`superpowers/specs/2026-11-23-titan-teslamate-mqtt-home-assistant-design.md` §1 records TeslaMate at
**$8.20 for November 2026** (Home Assistant $1.83, total $10.03, and that $0.03 over the discount is
what suspended the account). Seven days later this section reads **EUR 8.21 for seven days**. Same
application, same dashboard, near-identical magnitude, periods four times apart. The authoritative
reading is the **7-day one**: it is the reading with daily figures attached, and both candidate causes
for a step change land inside it — the Model Y was paired for streaming on 11-24, and the intervals were
raised on 11-24, which moved a parked reachable car off the asleep path and onto the online path. The
November figure is a partial-month total from before the second car was paired. "$8.20/month" is
retired; re-measure with the procedure below.

**What the five variables actually control, at v4.5.0.** Read the state machine rather than the env var
names (`elixir/lib/teslamate/vehicles/vehicle.ex`, tag v4.5.0; these line numbers shift on `main`):

- `POLLING_ONLINE_INTERVAL` is read at exactly two places, `:575` and `:579`, both inside the
  `{:error, :vehicle_in_service}` branch. A parked online car never reaches either.
- With `use_streaming_api: true`, `fetch/2` (`:1835-1889`) sets `allow_vehicle_data? = false` for
  `:start`, `{:suspended, _}` and `{:asleep, _}`/`{:offline, _}` (unless `pre_online_check ==
  :confirmed_real`). Those checks are `GET /api/1/vehicles/{vin}`, which is not a paid category: Tesla's
  OpenAPI `pricing_category` metadata marks only `vehicle_data` and `nearby_charging_sites` as paid Data.
  That last point is third-party corroboration — the fleetwire crate's reading of Tesla's OpenAPI — not a
  Tesla page.
- The paid parked-car loop is `try_to_suspend` (`:2066-2158`). With streaming it runs
  `{suspend_after_idle_min, suspend_min, i} = {3, 10, 2}`: sentry mode, preconditioning or dog mode
  re-checks at `30 * i` = **60 s, hardcoded**, and those checks *are* `vehicle_data`; `:user_present`
  uses `default_interval()`; update / doors / trunk / power-usage / unlocked use `default_interval() * 2`;
  a car that can fall asleep and has been idle 3 min goes to `{:suspended, _}` and is re-checked every 10
  minutes on the free endpoint.
- `schedule_fetch/2` (`:2501`) applies `n |> max(minimum_interval())`, so **`POLLING_MINIMUM_INTERVAL`
  is the only env var that can bound that hardcoded 60 s loop.** It is deliberately unset here.
- `POLLING_CHARGING_INTERVAL` is a floor, not the charging interval: `determince_interval/1` (`:2434`,
  used at `:1330`) is `round(250 / charger_power) |> min(20) |> max(charging_interval())`, so at 600 s a
  car on the cable is polled **6 times an hour**, not 9.

The values in `apply/60-tesla/teslamate.yaml`, set 2026-11-30:

| env | value | why |
|---|---|---|
| `POLLING_DRIVING_INTERVAL` | 120 s | Applies only when the stream is **not** connected (`:1237`, `:1522`), so it is the least important number here |
| `POLLING_CHARGING_INTERVAL` | 600 s | A floor, and it gives 6 polls/hour on the cable. Untouched: it was not part of the measured decision, and an overnight charge is a steady term rather than a surprise |
| `POLLING_ONLINE_INTERVAL` | 3600 s | Near-inert — two call sites, both the vehicle-in-service path. Raised anyway, because raising cannot increase spend |
| `POLLING_ASLEEP_INTERVAL` | 7200 s | An asleep car should not be woken by the poller. It saves nothing: with the stream up these checks use the free endpoint |
| `POLLING_DEFAULT_INTERVAL` | 1200 s | **The only one of the four that cuts a paid loop:** `try_to_suspend` uses it **doubled**, and it is the driving interval while streaming (`:1237`, `:1522`) |

**Withdrawn: the "~22 polls/day, ~EUR 11/month" prediction.** Two problems with it. It was 86 ÷ 4, which
divides the charging term even though `POLLING_CHARGING_INTERVAL` was left alone — with one term
untouched the transform is `P_charge + (P_old − P_charge)/4`, not `P_old/4`. And it was derived from
`POLLING_ONLINE_INTERVAL`, which the list above shows is not the loop that polls a parked car at all. The
target is stated unit-independently instead: **the whole account's Data bucket must stay under the
$10/month discount, which at the published $0.002 per request is 5,000 requests a month, about 167 a
day.** Whether this set achieves that is a dashboard reading, not an inference.

What these values cost is **latency on a parked car**. The `:asleep`/`:offline` backoff now doubles up to
two hours instead of thirty minutes, and the `try_to_suspend` cases that use `default_interval() * 2` went
from a 600 s re-check to a 2400 s one. The hardcoded 60 s sentry / dog-mode / preconditioning loop is
untouched, so a car that refuses to fall asleep is still noticed inside a minute. Driving detail comes
from the stream, not from polling — which is the right trade only while the stream is up, so the check that
says whether it is up is load-bearing for this table, not cosmetic. That check is §9's forwarder row: the
forwarder counts instead of logging, so a `forwarded` counter that is not advancing while a car is awake
means the stream is down, and driving detail is being bought with `POLLING_DEFAULT_INTERVAL` polls
instead of received for free.

Two things about this that are counterintuitive and were both got wrong here once:

- **Pairing a car for streaming makes polling spend worse, not better.** A car TeslaMate can reach is a
  car it treats as `online`, and `online` is the state that runs the paid `try_to_suspend` loops instead
  of the free asleep path — but only while the car *stays* there. One that can fall asleep leaves `:online`
  for the free 10-minute suspended path, so what bills is online **and unable to fall asleep**: sentry
  mode, dog mode, preconditioning, doors open, unlocked. Measured occupancy 2026-11-23 → 11-30: the Model
  Y reads online 58% of the time (97.4 h of 168 h), the Model 3 38%. Online-and-awake time is the bill —
  but not through `POLLING_ONLINE_INTERVAL`, for the reason in the list above.
- **Streaming itself is essentially free.** Two days of real streaming measured **EUR 0.03 total**, in
  the Streaming Signals bucket. Poll less, not stream less.

All of these are **floored** at TeslaMate's own defaults by `interval/2` (`:116`,
`String.to_integer(interval) |> max(default)`) — defaults are driving 2.5 s, charging 5 s, online 60 s,
asleep 30 s, default 15 s, and a sixth, `POLLING_MINIMUM_INTERVAL`, defaults to 0 — so a value below the
default is silently ignored. Raising is free; lowering is not possible.

**How to re-measure this**, because everything above is a prediction again until it is checked:
developer.tesla.com → the TeslaMate application → **Metrics**, *Cost (EUR)*, *Last 7 days*. Read the Data
bucket and take **both** readings, because the unit is unresolved: divide the cost by the published
$0.002 to read it as requests, or divide it by 9 to read it as polls. The rate card is USD and that chart
is EUR, so the division is parity arithmetic and not an invoice — it is close enough to pick a lever and
not close enough to reconcile a bill. They answer different questions. The request reading is the
one that decides whether the account stays live, because the $10 discount is measured in money; the poll
reading is the only one that can be checked against the state machine above. Two traps in that chart:
**2026-11-27 reads a hard zero** while both cars were demonstrably being polled, so a missing bar is a
metrics gap and not a quiet day; and the *Number of Requests/Signals* axis is not the same series as
cost — the stream delivered 4,668 frames on 2026-11-29 while the bar read 495, so streaming signals are
not in that count.

**Rate limits, corrected.** This section reasoned for weeks from a "200 device-data calls per vehicle per
day" Discovery cap. That figure is not in Tesla's current English documentation — the EN
subscription-plans page 404s, and only developer.tesla.com's CN page still shows 200 requests per vehicle
per day. What Tesla publishes now is per minute, per device, per account, shared across applications:
Realtime Data 60 req/min, Cached Data 60 req/min, Wakes 3/min, Device Commands 30/min. The two
`:too_many_request` responses seen on 2026-11-30 are consistent with a per-minute burst and are **not**
evidence for either metering reading; nothing in the tree proves what tripped them. TeslaMate waits out
`Retry-After` (`:604`) and starts nothing meanwhile.

**Levers, in the order the code says they matter.** 1. `POLLING_MINIMUM_INTERVAL` — the only bound on the
hardcoded 60 s sentry / dog-mode / preconditioning loop, which is the dominant paid loop for a parked car
with the stream up. Unset here deliberately: it raises every state at once, including the ones that need
to stay quick. 2. `POLLING_DEFAULT_INTERVAL` — used doubled by `try_to_suspend`, and it is the driving
interval while streaming. 3. `POLLING_CHARGING_INTERVAL` — 6 polls/hour on the cable, and the only term
that scales with hours plugged in. 4. `POLLING_ASLEEP_INTERVAL` — nearly free to change in either
direction, because those checks use the free endpoint. 5. `POLLING_ONLINE_INTERVAL` last, and know that it
is nearly inert. Do not add a payment method to cover a mistake.

**What those numbers cost is detection latency, and it compounds.** The state machine doubles the wait
every time a check still finds the car `:asleep` or `:offline` —
`{:next_state, {state, min(interval * 2, asleep_interval())}, data, schedule_fetch(interval, data)}` in
`lib/teslamate/vehicles/vehicle.ex` — so a parked car is polled at the interval, then twice that, then
twice again, up to the `POLLING_ASLEEP_INTERVAL` cap, now 7200 s. (The sentence here used to read "30 s,
then 60, 120, 240"; 30 s was the upstream asleep default and is no longer any configured value.)
**Nothing pushes to TeslaMate**, so waking the car by hand does not shorten the wait. Measured 2026-10-18:
both cars entered `:offline` at 18:06:53 and no check came due for the following half hour, which made a
woken car look dead. To see state now, use the wake-up control on the car page, or force a fetch with
`kubectl -n apps rollout restart deploy/teslamate` — the state machine starts at `:start` and fetches
immediately, which is why a restart always appears to "fix" it. At 7200 s an all-day-asleep car is 12
checks a day, and with the stream up those checks are the free `GET /api/1/vehicles/{vin}`, so the asleep
interval is the cheapest term to change in **both** directions. The money is not there.

Related, and a reason not to over-react to flapping: current TeslaMate `main` carries a `pre_online_check`
field because MCU2-upgraded cars wake for 2–3 minutes each hour for subsystem checks, and treating that
as a real wakeup forces a ~15-minute full wake. Brief hourly `:online` blips are the car, not the gate.

## 4. Telemetry path

`tesla-fleet-telemetry` is configured by `apply/60-tesla/fleet-telemetry.yaml`. Three settings
there are load-bearing and easy to "clean up" by accident:

- **`transmit_decoded_records: true`.** With it off, fleet-telemetry publishes raw flatbuffers and
  the bridge logs `Bad POST body`, returns 200, and TeslaMate never sees a frame. A 200 from the
  bridge is not proof of anything.
- **`records.V: ["redis"]`** with `redis.publish_vin_topics: true`, which publishes one JSON record
  per message on `tesla_telemetry_V_{VIN}`. The MQTT dispatcher was rejected because it publishes one
  message *per field* and drops `vin`, `createdAt` and `tx_type`, which is not enough to rebuild a
  record.
- **`IngressRouteTCP` passthrough at `spec.tls.passthrough`**, not route-level `tls`. On Traefik 3.7.8
  a route has no `tls` field at all; v2-era examples on the internet are wrong. Passthrough is required
  because fleet-telemetry terminates Tesla's mTLS itself — Traefik must not decrypt this connection.

The forwarder (`apply/60-tesla/forwarder.yaml`) is a dependency-free Node script in a ConfigMap —
there is no image-build pipeline in these repos, so reviewable-in-git beat a custom image. It
`PSUBSCRIBE`s `tesla_telemetry_V_*` and POSTs each payload to `http://tesla-streaming.apps.svc.cluster.local/`.
It forwards **bytes, not text**: RESP bulk strings must stay `Buffer`, or a non-UTF-8 payload gets
mangled the day decoded records are ever turned off.

### Verifying it

```bash
make tesla-forwarder-test          # the RESP parser and the end-to-end fake, run from the shipped ConfigMap
```

The synthetic end-to-end check, once everything is deployed — it proves redis→forwarder→bridge→TeslaMate
without a car:

```bash
kubectl --context titan -n apps exec deploy/tesla-redis -- \
  redis-cli PUBLISH tesla_telemetry_V_TESTVIN '{"vin":"TESTVIN","created_at":"2026-01-01T00:00:00Z","trace_id":"0","tick_frequency":"RealTime","data":{"vehicle_speed":{"value":0,"c":0}}}'
kubectl --context titan -n apps logs deploy/tesla-forwarder --tail=5
```

Expected: the forwarder logs a forward for `TESTVIN`. If redis reports `0` receivers, the forwarder is
not subscribed — check its logs for a `PONG` handshake failure before looking anywhere else.

## 5. Pointing the car at it

**Rewritten 2026-10-19 after the first successful bring-up.** Everything below was executed and is
proven; `docs/tesla-telemetry-bringup-2026-10-19.md` is the post-mortem and has the evidence, including
ten ways this went wrong before it went right. Read that file before editing the script.

```fish
./scripts/tesla-push-telemetry-config.sh preflight   # deps, keys, proxy, ca, VINs
./scripts/tesla-push-telemetry-config.sh tls         # once: throwaway loopback TLS pair
./scripts/tesla-push-telemetry-config.sh proxy       # terminal 1 — watch it during push
./scripts/tesla-push-telemetry-config.sh ca          # once per issuer change
./scripts/tesla-push-telemetry-config.sh vehicles    # confirms the token, lists VINs
./scripts/tesla-push-telemetry-config.sh push <VIN>
./scripts/tesla-push-telemetry-config.sh status      # until synced: true
```

Three things this replaced, each of which cost hours the first time:

- **`go install` of the proxy does not work.** The module carries a `replace` directive, so
  `@v0.4.1` cannot resolve. Build from a clone; **`proxy` prints the commands, not `preflight`.**
  This file used to say `preflight`, and that is a dead end: re-measured 2026-11-23, `preflight` on a
  laptop with no proxy prints `MISS nothing at https://127.0.0.1:4443 and no tesla-http-proxy to
  start one` and stops. The clone-and-build lines are in `cmd_proxy` (`scripts/tesla-push-telemetry-config.sh`),
  so run `proxy` to be told how to install the thing `proxy` needs.
- **The signing key is not the TLS key.** `-tls-key` and `-key-file` must be different files; the
  proxy refuses otherwise, and rightly so — `-key-file` is the credential that can drive the car.
- **The proxy wants an envelope, `{"vins":[...], "config":{...}}`.** A bare config makes it sign a
  nil map and panic, which surfaces as `curl (92)` or `(52) Empty reply` with no HTTP status. A
  transport-shaped error from a local proxy means read its stderr, not your network.

The token must be a **Fleet API** access token for the owner, minted by your own application — not
the old Owner-API bearer this migration replaces. TeslaMate stores its copy encrypted in the
database; doing the authorization-code flow again (§5a) is less work than decrypting it.

**A token lives 8 hours, not the two this file claimed.** Measured 2026-11-23 by decoding a freshly
minted one: `iat` 1795460634, `exp` 1795489434 — 28,800 s. Long enough that a whole pairing session
fits inside one token, so re-mint only when something actually 401s rather than on a timer. The
script never puts the token on a command line and never prints it.

**The interactive token prompt can fail on macOS, and the failure looks like a frozen terminal.**
`read_token`'s tty path is `read -r -s -p … </dev/tty`, and macOS still ships bash 3.2, which does
not understand bracketed paste: the terminal wraps the paste in `ESC[200~ … ESC[201~`, those bytes
arrive as literal input, and the prompt appears to swallow both the paste and the newline. That
explanation is inferred from the symptom, not reproduced — the workarounds below are what was
verified. The script already reads stdin when it is not a tty, so skip the prompt entirely:

```fish
pbpaste | tr -d '[:space:]' | ./scripts/tesla-push-telemetry-config.sh vehicles
```

`tr -d '[:space:]'` is safe because a JWT has no internal whitespace, and it removes the trailing
newline that would otherwise trip the script's own whitespace check. `set -x TESLA_ACCESS_TOKEN
(read -s)` on its own line also works — fish handles bracketed paste — but leaves the token in the
child's environment, which is why it is the second choice and not the first.

**`ca` is mandatory.** Tesla answers `{"error":"ca is not a valid PEM"}` without it. The earlier text
here claimed omitting it made the vehicle fall back to the public CA chain; that was never true and is
the single most expensive sentence in this file. The consequence is an obligation, not just a fact:
**the car pins the chain you send it**, so after any change of issuer — not merely a renewal — the
config must be re-pushed:

```fish
./scripts/tesla-push-telemetry-config.sh ca && ./scripts/tesla-push-telemetry-config.sh push <VIN>
```

**Pairing is per vehicle, happens on the phone, and produces no file.** Open
`https://tesla.com/_ak/tesla.titan.arrieta.eu` (optionally `?vin=<VIN>`) **on the phone** so it deep
links into the Tesla app; in a desktop browser it just renders a page and nothing reaches the app.
An unpaired car is reported honestly as `skipped_vehicles.missing_key`, and no amount of re-pushing
changes that until it is paired. Revocation is on the car's Locks screen.

Nothing below `synced: true` is evidence. Before the car has been told, the cluster logs are quiet
because the car has not been asked, not because anything is broken.

**`synced: true` is Tesla accepting, not the car confirming.** Measured 2026-11-23 while pairing a
second vehicle: two pushes, and `status` reported `synced: true` within seconds of the POST on both.
Including the first one, on a car that had never streamed and still had not connected an hour later.
A flag that flips true in the same second as the write is not waiting for a car. Read it as *"Tesla
holds this config for this VIN"* — which is what `updated_vehicles: 1` already said — and treat the
only proof that the vehicle acted on it as a `socket_connected` carrying that VIN. The corollary is
the expensive part: **config accepted and car connecting are two separate events, and nothing in
`status` spans the gap between them.** A push can be completely successful and the cluster still
correctly silent, for hours.

After `synced: true`, the proof is a client connection, not a config echo:

```fish
kubectl --context titan -n apps logs deploy/tesla-fleet-telemetry --tail=20
kubectl --context titan -n apps exec deploy/tesla-redis -- redis-cli info commandstats
kubectl --context titan -n apps exec deploy/tesla-forwarder -- wget -qO- http://127.0.0.1:8080/metrics
```

**`cmd_ca` writes a fleet-telemetry log line that looks exactly like a car being rejected.** `cmd_ca`
reads the served chain with `openssl s_client -showcerts -connect telemetry.titan.arrieta.eu:443`,
and that connection presents no client certificate — so fleet-telemetry, which requires one, logs:

```
http: TLS handshake error from <traefik pod ip>:<port>: tls: client didn't provide a certificate
```

That is the same sentence a vehicle would produce if its key grant had not landed, from the same
path, with the Traefik pod as the source address. It is not a vehicle. Timestamp it against your own
commands before reading anything into it: this produced a wrong conclusion on 2026-11-23, where a
`ca` artifact was read as a car failing mTLS, and the correction only came from reading `cmd_ca`.

`socket_connected` with `user_agent=Hermes/*` is the car. `cmdstat_publish` and `forwarded` rising
together is the pipeline. Two traps in those numbers: the per-type counts in `socket_disconnected`
(`V`, `errors`, `total`) are **bytes**, not records — a parked car sends a few hundred of them — and
`forwarded` lags `publish` during a burst because the forwarder serialises frames through a promise
chain, so compare them once traffic has settled. The forwarder logs nothing on success; its metrics
endpoint is the only honest readout.

**`records.V` goes to redis and not to the logger, so a vehicle record never appears as a
`record_payload` line.** `config.json` routes `alerts` and `errors` to `["logger"]` and `V` to
`["redis"]`. Counting `txtype:"errors"` in fleet-telemetry's log and concluding "no data arrived" is
reading the one channel that was deliberately sent somewhere else; the `V` byte counter on the
`socket_disconnected` line is the only place the vehicle data shows up in the log at all.

**`subscribe_oauth: token not validated ("Invalid API key: go to app.myteslamate.com/fleet")` is the
designed path, not a fault, and there is no fleet API key here to rotate.** The bridge's
`validateToken()` calls the third-party `api.myteslamate.com` proxy — the service this migration exists
to get away from — and `ENFORCE_TOKEN` is `false` precisely so that proxy cannot stop a car from
streaming. The failure logs a warning and the subscribe is allowed anyway (`— allowing during
migration`), which is the behaviour the `ENFORCE_TOKEN` comment in
`apply/60-tesla/streaming.yaml` asks for. Nothing in `apply/10-secrets/` holds such a key.

**An idle stream is not a broken one.** TeslaMate opens the websocket in short probe windows
(`Vehicle online, connect stream to check for real online` → 30 s → `Stream connected, but nothing
received, allow real online`), while a parked car's fleet-telemetry sessions run 1–3 min roughly
hourly. When the two do not overlap the bridge has no socket for that tag: the forwarder's POST is
still accepted (`rejected: 0`, `lastPost: ok`) and the frame goes nowhere. That last half is inferred
from the bridge's in-memory `tags[tag] = ws` map, not measured — but the consequence is measurable,
and it is the reason a healthy install can show no frame for days: drive-start detection needs the
overlap, and a car that has not moved gives it nothing to overlap.

## 5a. Signing TeslaMate in — the token pair, and why it is not `TESLA_AUTH_CLIENT_ID` alone

**TeslaMate v4.3.0 cannot start itself from a Fleet API client id.** Read in its source at v4.3.0,
not inferred from the docs:

- `teslamate/api.ex` `sign_in/2` accepts only a `%Tokens{access, refresh}` pair, or an
  email-and-password pair for the retired Owner API. There is no OAuth flow in the application.
- The sign-in page is two text boxes, "Access Token" and "Refresh Token", typed by hand.
- `tesla_api/auth/refresh.ex` refreshes with `scope: "openid email offline_access"` hardcoded and
  `client_id: TESLA_AUTH_CLIENT_ID`.
- `tesla_api/middleware/fleet_auth.ex` sends `Authorization: Bearer <TOKEN>` **only when `TOKEN` is
  set** — so the `TOKEN` third-party mode is the only path where TeslaMate does not carry a
  per-account token itself.

Two consequences, both cheap to hit and expensive to diagnose:

1. **The pair has to be minted by *your* application**, because refresh sends `client_id` and Tesla
   rejects a mismatch with `invalid_client` (TeslaMate issue #4091). A pair minted by any other
   client dies at the first refresh, which is at most an hour after sign-in.
2. **The grant must include `vehicle_device_data`.** Tesla requires `scope` on `/authorize`; a token
   granted only `openid email offline_access` authorizes fine and then refreshes fine, and every
   call returns 401 — TeslaMate issue #4081 is exactly that shape.

### The flow

The redirect endpoint is `https://authorize.titan.arrieta.eu/callback` — a Deployment that logs
the request line and does nothing else (`apply/60-tesla/auth-callback.yaml`, `replicas: 0`
between uses). It exists because Tesla only returns the code to a URI the application registered,
and exchanging the code in the cluster would drag `client_secret` into it.

```bash
# 0. one-time, at https://developer.tesla.com: register the application with
#    Allowed Redirect URI(s)  = https://authorize.titan.arrieta.eu/callback
#    Allowed Origin URL(s)    = https://tesla.titan.arrieta.eu
#    Scopes: Vehicle Information, Vehicle Location  (Vehicle Commands NOT needed in v1)

kubectl --context titan -n apps scale deploy/tesla-auth-callback --replicas=1
TESLA_CLIENT_ID=<client id> ./scripts/tesla-auth.sh url      # open the URL it prints
# approve; the browser lands on authorize.titan.arrieta.eu/callback?code=...&state=...
kubectl --context titan -n apps logs deploy/tesla-auth-callback --tail=5
TESLA_CLIENT_ID=<client id> ./scripts/tesla-auth.sh exchange '<the code from that log>'
kubectl --context titan -n apps scale deploy/tesla-auth-callback --replicas=0
```

The script refuses a code with whitespace in it, compares nothing but reports the claimed audience,
and prints the pair with an explicit warning that the refresh token is single use. Check the `state`
in the log against the one the `url` command printed — a mismatched state means the code is not from
your own authorization, and redeeming someone else's code is how an attacker gets your car.

The **client secret** never leaves the operator's machine: `exchange` prompts for it, or reads stdin,
and the token endpoint answers on `fleet-auth.prd.vn.cloud.tesla.com` — not `auth.tesla.com`, which
is where the `/authorize` half lives. Exchanging against `auth.tesla.com` fails in a way that looks
like a bad code.

Paste both values into TeslaMate's sign-in page at `https://tesla.titan.arrieta.eu/sign_in`. After
that, TeslaMate owns the refresh cycle and rotates the refresh token itself; the callback endpoint
plays no further part and stays at `replicas: 0`.

**If sign-in succeeds and every call 401s**, the grant was scoped-down: re-run the flow with the
`vehicle_device_data` scope granted. **If refresh fails with `invalid_client`**, `TESLA_AUTH_CLIENT_ID`
in `tesla-oauth` is not the client id that minted the pair.

## 5b. Pairing a vehicle — including one owned by a different account

Written 2026-10-19, when the first car paired in one attempt and the second refused with *"only the
vehicle owner can grant"*. Both outcomes are correct behaviour; neither is documented by Tesla where
you would look for it.

Three rules, all learned by being surprised:

1. **Pairing is per vehicle.** Pairing one car says nothing about any other. Each needs its own
   approval, and an unpaired car reports `skipped_vehicles.missing_key` on push — which no amount of
   re-pushing fixes.
2. **The deep link must be opened on the phone.**
   `https://tesla.com/_ak/tesla.titan.arrieta.eu` in a desktop browser renders a page that asks you to
   install the Tesla app and never reaches the app. Send the link to the phone, or add
   `?vin=<VIN>` to pin the vehicle.
3. **Only the vehicle's owner can grant the key**, and the owner's account must already have
   authorized the application with `vehicle_device_data` (or `vehicle_cmds` / `vehicle_location`).
   A shared driver who can *see* the vehicle in the app still cannot pair it — `GET /api/1/vehicles`
   listing the VIN is not the same as being allowed to add keys to it.

Your own account satisfies rule 3 for free: TeslaMate's sign-in created the grant. A second person's
car does not, so their account has to authorize the app once:

```fish
kubectl --context titan -n apps scale deploy/tesla-auth-callback --replicas=1
set -x TESLA_CLIENT_ID <client id>
./scripts/tesla-auth.sh url          # the OWNER of the vehicle opens this and approves
kubectl --context titan -n apps scale deploy/tesla-auth-callback --replicas=0
```

**Stop there — do not run `exchange`.** The pairing page checks that an authorization exists, and
approval creates it; exchanging would mint a second token pair that is needed for nothing and is a
credential with no owner. This is the fallback only if pairing still reports the app unauthorized
after the owner has approved.

Then the owner opens the deep link on their own phone, and the push goes out from your token, which
can already reach the VIN:

```fish
./scripts/tesla-push-telemetry-config.sh push <VIN>
./scripts/tesla-push-telemetry-config.sh status <VIN>
```

**The invariant that makes "do not exchange" more than tidiness:** TeslaMate's `private.tokens` holds
exactly one row, and TeslaMate refuses to start with two (§5a, §7). A second token pair is not merely
unnecessary here, it is actively corrosive to something the migration proved.

Before any of this, confirm the public key is being served — a 404 there produces a misleading
"application has not registered" that looks like an account problem:

```fish
curl -sS -o /dev/null -w '%{http_code} %{size_download}\n' \
  https://tesla.titan.arrieta.eu/.well-known/appspecific/com.tesla.3p.public-key.pem
```

## 6. Certificates

`titan-tls` reaches fleet-telemetry as a **Reflector copy**. When the wildcard renews, the copy in
`apps` updates, but the file mounted in a running pod does not change. Check, don't discover:

```bash
kubectl --context titan -n apps exec deploy/tesla-fleet-telemetry -- \
  openssl x509 -in /etc/certs/tls.crt -noout -enddate
kubectl --context titan -n apps get secret titan-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -enddate
```

The two dates must match. **If they differ, restart the pod** — the car will keep presenting a
handshake the old chain signed and connections will fail in a way that looks like a Tesla problem:

```bash
kubectl --context titan -n apps rollout restart deploy/tesla-fleet-telemetry
```

That hazard is about pods that **mount** `titan-tls`. `tesla-streaming` does not — Traefik terminates
TLS for it — so it has a different certificate problem, below.

### The streaming host must not serve a wildcard

`tesla.titan.arrieta.eu` and `streaming.titan.arrieta.eu` were both served `titan-tls`, and that was
enough to keep TeslaMate from ever recording a drive.

TeslaMate's stream client is Erlang (`TeslaApi.Stream`, `lib/tesla_api/stream.ex` at v4.3.0). It
passes only `cacerts` and `insecure` to `WebSockex.start_link` and never sets
`{customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}`, and
Erlang's **default** hostname matcher does not honour `*.` wildcards — erlang/otp#4321 (ERL-1260),
and TeslaMate #4601 is the same failure against a wildcard Let's Encrypt cert. The certificate can be
perfect and still be refused:

```text
CLIENT ALERT: Fatal - Bad Certificate
 - {:bad_cert, {:hostname_check_failed, {:requested, ~c"streaming.titan.arrieta.eu"},
     {:received, [dNSName: ~c"*.titan.arrieta.eu", dNSName: ~c"titan.arrieta.eu"]}}}
```

Measured 2026-10-18, not theorised: the `Vehicle` process dies on that error, its supervisor restarts
it immediately, and the restart intensity takes the whole application down — 14 restarts, exit 1,
about 14 s per cycle, one `Stream connecting ...` every ~90 ms. **The steady state it produces is
exactly "TeslaMate is not getting any update"**: parked car → quiet; car wakes → crash loop → nothing
recorded → restart → car reads `:offline` again. The wildcard itself is fine for every other consumer;
Python and OpenSSL both validate it, and its chain is publicly trusted.

The fix is `apply/40-certificates/tesla-streaming.yaml`: a single-name `Certificate` for
`streaming.titan.arrieta.eu`, reflected into `apps` as `tesla-streaming-tls`, which the streaming
Ingress now points at. An exact `dNSName` matches under Erlang's default matcher, so nothing needs
patching in the pinned image. The rejected alternative was `TESLA_WSS_TLS_ACCEPT_INVALID_CERTS=true`,
which turns verification off on a connection carrying the vehicle access token.

Check, don't discover:

```bash
# 1. the single-name cert is issued and has no wildcard
kubectl --context titan -n certificates get certificate tesla-streaming -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
# 2. what Traefik actually serves for the host TeslaMate dials
python3 -c "import ssl,socket;c=ssl.create_default_context();s=c.wrap_socket(socket.socket(),server_hostname='streaming.titan.arrieta.eu');s.connect(('streaming.titan.arrieta.eu',443));print(s.getpeercert()['subjectAltName']);s.close()"
```

If (2) prints `*.titan.arrieta.eu`, Traefik is falling back to its default certificate because the
Reflector copy has not landed in `apps` yet. That is a real window, not a hypothetical: `stage-apps`
`dependsOn` `certificates` but has no `wait: true`, so the Ingress can be applied seconds before ACME
finishes. It self-heals in under a minute; if it does not, the missing thing is the Secret in `apps`,
not the certificate.

### Verified on 2026-10-19, after it landed

Traefik serves the right thing, and the wildcard is untouched for everything else:

```text
streaming.titan.arrieta.eu     SAN=(DNS: streaming.titan.arrieta.eu)                    to 2027-01-17
randomnothere.titan.arrieta.eu SAN=(DNS: *.titan.arrieta.eu, DNS: titan.arrieta.eu)     to 2027-01-01
```

The claim was then tested **directly** instead of inferred. Both certificates were pulled as DER from
the live endpoint and run through Erlang's own verifier with `dns_id = "streaming.titan.arrieta.eu"`
— `public_key:pkix_verify_hostname/2,3`, OTP 28 from `nix-shell -p erlang`:

| certificate | default match fun — what `TeslaApi.Stream` uses | `https` match fun — the opt-in it never sets |
|---|---|---|
| old `*.titan.arrieta.eu` | **`false`** | `true` |
| new `streaming.titan.arrieta.eu` | **`true`** | `true` |

That reproduces the failure and proves the fix at the mechanism level, on the real certificates: the
default matcher genuinely rejects the wildcard and genuinely accepts the single name. It also rules
out any trust-store explanation, because the `https` match fun accepts the wildcard — exactly what
the upstream advice predicts.

Tested on OTP 28; the image runs OTP 29. The `false` on 28 reproduces the production symptom, so the
two agree on the case that matters, and an exact SAN match is the trivial first clause of the match
fun.

**Observed on 2026-11-25: a real `Stream connected` from a car, and real frames through it.** The Model
Y subscribed at 12:38:32Z, TeslaMate started a drive from a stream frame at 12:45:09Z, and the socket
closed at 13:06:27Z with no crash-loop anywhere in between. §10 carries the frame counts and the
TeslaMate line. The certificate decision was already proven at the mechanism level; it is now also
proven in production, which is what this paragraph was waiting for.

### The DNS trap, because it will happen again

**Issuing this certificate took the host out of DNS.** The DNS-01 challenge creates the in-zone node
`streaming.titan`, and a wildcard cannot match a name that already exists (RFC 4592 closest
encloser), so `streaming.titan.arrieta.eu` started answering NODATA while every other `*.titan` name
kept resolving. The `Certificate` went `Ready` and looked completely healthy throughout, which is why
nothing in this cluster reported it.

The proof, and the shape of the check: `streaming.titan.arrieta.eu` returns NOERROR/no-data for every
record type — no-data, not NXDOMAIN, which is what says the name *exists* — while
`randomnothere.titan.arrieta.eu` still returns the wildcard A. The tell is the leftover
`_acme-challenge.streaming.titan` TXT.

Fixed by declaring an explicit A record in `public-dns-tf` (`64123d4`), the same durable half of the
fix that repo already documents on its `coder.titan` entry. The stale challenge TXT is still in the
zone and is now harmless — **the record is what makes it harmless, so never delete the record because
the TXT came back.**

**Any future single-name `Certificate` under `titan.arrieta.eu` needs its A record declared in
`public-dns-tf` in the same change.** One repo going green while the other goes dark is exactly what
happened here, and no gate in either repo could see it.

## 7. Migration

**Done on 2026-10-17.** The trip history moved from techdelivery into CNPG and was verified by row
count: `cars 2`, `drives 3251`, `charges 520368`, `addresses 1025`, `positions 9453030`,
`geofences 19` — identical on both sides, `private.tokens` holding exactly one row, and TeslaMate
starting clean. What follows is how it has to be done, because three plausible approaches failed.

`scripts/restore-now.sh <dump>` is the one that worked. It needs an **admin kube context**: the
read-only `k8s-reader` identity is Forbidden on `pods/exec` in `databases`, which was checked rather
than assumed.

```bash
./scripts/restore-now.sh ./teslamate.dump
```

`scripts/import-teslamate.sh` is the same procedure with a dump-from-source mode (`dump`, `restore`,
`all`) for when the archive has to be taken as well.

Three things about this that are not obvious and cost real time:

- **`pg_restore` has no stdin.** `-` is taken as a literal filename. The archive must be staged as a
  real file inside the pod; `/dev/shm` is used because the CNPG container's root filesystem is
  read-only (`readOnlyRootFilesystem`) and `/tmp` cannot be written. The staged byte count is
  compared with the local one before anything is dropped — a truncated transfer otherwise restores
  partially and looks like success.
- **`--clean` cannot drop TeslaMate's schema.** It emits `DROP TABLE IF EXISTS` without `CASCADE`,
  and the tables hold foreign keys into each other, so the first drop fails, the matching `CREATE`
  then fails `already exists`, and the restore aborts mid-archive. The schema is dropped wholesale
  instead — which is only safe because the target is empty, and the script prints the BEFORE counts
  to prove that before it drops anything.
- **Schema `private` must be dropped too.** TeslaMate keeps its token pairs in `private.tokens`, not
  in `public`. Leaving a previous attempt's rows behind makes the `COPY` append a second pair, the
  primary key then fails on duplicate keys, and TeslaMate refuses to start with
  `Found 2 token pairs!`. This was observed live, not theorised.

`pg_restore` exits 1 for warnings as well as errors, so its exit status proves nothing; the row
counts are the proof. A count mismatch is a failed migration, not a warning.

The old `scripts/migrate-teslamate-db.sh` still exists but counts tables that TeslaMate 4.3.0 does
not have (`trips`, `locations`); its counts were corrected to the real table set, but prefer the two
scripts above, which stage the archive rather than piping it.

After a migration with a **new** `ENCRYPTION_KEY`, the migrated vehicles' stored tokens cannot be
decrypted. Sign out of the vehicle in TeslaMate's Settings, then sign in again through the Fleet API
with `TESLA_AUTH_CLIENT_ID` set. Skipping that leaves a vehicle row that errors on every poll.

## 8. Operator prerequisites, in order

Each of these is outside the cluster and outside git. The manifests do not work without them, and none
of them can be done by the agent.

1. Register a third-party app at developer.tesla.com — **EU region**, Authorization Code + M2M.
2. `scripts/setup-tesla-secrets.sh --genkey` → put the private key in a password manager, paste the
   public key into the application's Public Key field, set the application domain to
   `tesla.titan.arrieta.eu`.
3. `TESLA_CLIENT_ID=<id> scripts/setup-tesla-secrets.sh <public-key.pem>` → commit both new Secret
   files **and list them** in `apply/10-secrets/kustomization.yaml`.
4. Wait for Flux, then prove the key is actually served — pairing fails with a misleading "application
   has not registered" when this 404s:
   `curl -s https://tesla.titan.arrieta.eu/.well-known/appspecific/com.tesla.3p.public-key.pem`
5. Register the EU partner account, then pair each vehicle — **on the phone, by that vehicle's owner**,
   per §5b. Pairing one vehicle does not cover any other, and a shared account cannot pair a car it
   does not own.
6. Add a payment method and a billing limit. The expected bill is **not** $0: §3 measures what this
   deployment actually spends, and it is several times the $10/month discount. The limit is what stands
   between a misconfigured poll interval and a suspension that removes every Fleet Telemetry
   configuration permanently.
7. Sign in to TeslaMate, then §5.

## 9. Troubleshooting

| symptom | first suspect |
|---|---|
| TeslaMate sign-in fails | `tesla-oauth` missing or wrong client id; region mismatch between the app and `TESLA_API_HOST` |
| signed in, but "vehicle not responding" | the migrated token is undecryptable — sign out and in again (§7) |
| car is awake but the dashboard stays stale for up to two hours | the `:asleep`/`:offline` backoff, doubling up to `POLLING_ASLEEP_INTERVAL` (7200 s) — by design since 2026-11-30, see §3. Note that a parked **reachable** car is not polled at `POLLING_ONLINE_INTERVAL` at all (§3), so if the car reads online and is still stale, look at the stream and at `try_to_suspend`, not at that env var. Force a fetch with the wake-up control or a pod restart |
| pod restarts repeatedly; log shows `Stream connecting ...` then `hostname_check_failed` | the streaming host is serving a **wildcard** again. TeslaMate's Erlang client refuses wildcard SANs and crash-loops when a car comes online — §6, and `apply/40-certificates/tesla-streaming.yaml` |
| `streaming.titan.arrieta.eu` does not resolve, yet the `Certificate` says `Ready` | the DNS-01 challenge node is shadowing the `*.titan` wildcard (RFC 4592 closest encloser). Ask with a name that should not exist: if `randomnothere.titan.arrieta.eu` resolves and `streaming` answers NODATA, that is it. Fix is an explicit A record in `public-dns-tf`, not anything in this repo — §6 |
| no live data at all and you cannot tell whether anything ever arrived | ask the forwarder, not the logs: it counts instead of logging. `kubectl -n apps get pod -l app=tesla-forwarder -o wide` then curl its pod IP on `:8080` → `{"connected":true,"forwarded":0,"lastPost":"never"}` means the car has never sent a frame, which is §5 not having taken effect, not a broken pipeline |
| API logs `Account <client_id> must be registered in the current region` | **not** a region mismatch. It means the partner account registration was never done — spec §7 step 3, `POST /api/1/partner_accounts` with `{"domain":"<app domain>"}` (field is `domain`, not `domain_code`) and a partner token whose `audience` is the EU Fleet API base URL. Prove it with `GET /api/1/partner_accounts/public_key?domain=…`, which must return the key served at `/.well-known`. A successful token exchange does **not** prove registration is complete, which is what made this look like a region problem. |
| no live speed/elevation, but positions appear | that is expected: the bridge reports live power as 0 and there is no elevation enrichment (§10) |
| `synced: false` forever | car asleep or offline; the config only applies on a sync |
| no `data:update` in the bridge log for days, and TeslaMate keeps logging `Stream connected, but nothing received, allow real online` | **usually a parked car.** Ask the counters before believing it: `redis-cli info commandstats` (`cmdstat_publish`) and the forwarder's `:8080/metrics` (`forwarded`). If both are climbing, the intake is fine and only the window overlap is missing — TeslaMate's probes are 30 s against sessions of 1–3 min, roughly hourly (§5). If `publish` climbs and `forwarded` does not, the break is the forwarder |
| car connects, fleet-telemetry rejects | the public-CA assumption (§5), or the cert hazard (§6) |
| fleet-telemetry logs frames, TeslaMate sees nothing | the forwarder, then the bridge: `make tesla-forwarder-test`, then §4's synthetic publish |
| bridge logs `Bad POST body` | `transmit_decoded_records` got turned off (§4) |
| two bridge pods, frames missing at random | someone set `replicas: 2` (§1) |
| Grafana asks for a login and `admin`/`admin` works | `tesla-grafana-admin` is missing or not mounted (§2) |
| a Tesla manifest builds and nothing changes | it is not listed in a `kustomization.yaml` — `make kustomize-listing` |
| whole host 404s on every path, Traefik log clean | forward-auth is live and authentik is the one answering 404 — see below. Applies to `tesla.titan` only since 2026-11-05: `tesla-boards` carries no middleware, so it has no router for a dangling reference to disable |
| Traefik logs `middleware "..." does not exist` | wrong provider suffix; `@kubernetescrd` is correct on traefik 3.x, `@kubernetes` is the Ingress provider |

**The 404 that looks like Traefik but is not.** A forward-auth subrequest that authentik answers with 404 is
forwarded verbatim, so the browser sees a 404 from the app's own host and Traefik's log says nothing wrong.
Distinguish it by asking Traefik what it thinks: if the router is serving at all, the 404 came from upstream.
Then test the outpost directly, in-cluster, because Traefik rewrites `X-Forwarded-Host` inbound and an
external curl cannot address a specific provider:

```bash
kubectl -n auth exec deploy/authentik-server -- python -c "
import urllib.request as u, urllib.error as e
for h in ['tesla.titan.arrieta.eu', 'nope.example.com']:
    try:
        r = u.urlopen(u.Request('http://127.0.0.1:9000/outpost.goauthentik.io/auth/traefik',
                                headers={'X-Forwarded-Host': h}))
        print(h, r.status, r.headers.get('Location'))
    except e.HTTPError as x:
        print(h, x.code, x.headers.get('Location'))
"
```

`401` + a `Location` toward a flow is healthy. `404` on both hosts means the outpost has no apps, and the
usual reason is that the proxy provider has no `Application`: the endpoint outposts use to enumerate their
providers is `ProxyProvider.objects.filter(application__isnull=False)`
(`authentik/providers/proxy/api.py:184-188`), and the embedded outpost **suppresses its own empty-provider
warning** (`src/outpost/proxy/mod.rs:129`), so the failure is silent in both processes. This cost hours;
the fix is the `authentik_core.application` entry in `apply/50-apps/auth/tesla-outpost-blueprint.yaml`.

### Grafana hostname and the missing auth

Renamed to `tesla-boards.titan.arrieta.eu` on 2026-10-19 (a second Grafana is planned and `grafana.`
would be ambiguous). Three places move together — `GF_SERVER_ROOT_URL`, the Ingress `host`, the `tls`
`hosts` entry — plus **an A record in `public-dns-tf` in the same change**, for the wildcard-shadowing
reason in §6.

Four things that were true at the time of the rename and are worth knowing before you touch this host:

- **This host has been proxy-gated, and is not any more.** Three states, in order, because the manifest
  has now argued both directions and only the last one is live:
  1. **Until 2026-10-19: no gate at all.** The `tesla-grafana` Ingress carried no `router.middlewares`
     annotation while `teslamate` carried `apps-teslamate-auth@kubernetescrd`, so the host was reachable
     by anyone who knew it, gated only by Grafana's own login — even though the outpost spec listed it
     as gated.
  2. **2026-10-19 to 2026-11-05: gated by the outpost.** Forward-auth decided whether the host could be
     reached at all and never told the upstream who you are, which is why Grafana asked for a second
     login on top of it.
  3. **Since 2026-11-05: no proxy-side gate, deliberately.** The middleware was removed because the
     outpost cookie refreshes only on a top-level navigation, so once it aged out Traefik 302'd every
     XHR panel poll and the boards went "No data" on a timer. This is the same Grafana with the same
     defect as `grafana.titan.arrieta.eu`; the evidence is `docs/grafana-runbook.md` §10 and the
     reasoning is in the Ingress header of `apply/60-tesla/grafana.yaml`. What admits anyone now is
     Grafana's own OIDC plus the two bindings on the `tesla-boards` application — see the next bullet.

     So the verify command reads the opposite way from how it used to:
     `kubectl -n apps get ingress tesla-grafana -o jsonpath='{.metadata.annotations}'` should show
     `router.entrypoints: websecure` and **no** `router.middlewares`. A `router.middlewares` value
     there is a regression, not a fix — it re-breaks the boards. An annotation set with neither is the
     pre-2026-10-19 state and means the host is serving in the clear.

     There is **no iframe anywhere in TeslaMate 4.3** — its Dashboards menu links out with
     `target="_blank"` — so authentik's `X-Frame-Options: DENY` and any SameSite question do not apply
     to this host, in any of the three states. An earlier version of this bullet claimed the opposite,
     inherited from a stale comment in the outpost blueprint rather than checked against the app.
- **The Grafana URL TeslaMate links to is a database row, not a manifest.** It is `grafana_url` in
  `GlobalSettings` (`teslamate/lib/teslamate/settings/global_settings.ex:13`, column added by the 2019
  migration `20191117143038_add_grafana_url.exs`), edited in the UI under **Settings → Dashboards**. A
  migrated database carries the old cluster's value across and no `kubectl` change will move it. Note
  the self-pollution too: if the field is empty, opening a dashboard from the geofence form writes
  whatever origin you arrived from back into it (`geofence_live/form.ex:170`).
- **Grafana's login is authentik's login since 2026-10-20.** Grafana delegates identity to an OIDC
  client declared in `authentik/blueprints-grafana.yaml`, rendered by `scripts/setup-grafana-oidc.sh`
  into `authentik-grafana-blueprint` (what authentik applies) and `tesla-grafana-oidc` (what Grafana
  reads); `make grafana-oidc-check` proves those two, the HelmRelease mount, and the redirect host all
  agree. Merging is not the same as authentik knowing about the client: the worker discovers blueprints
  hourly and its startup pass can skip a newly mounted one — check with the discovery document probe.
  The skip leaves a trace (a `blueprints_discovery` enqueue with no matching start) and the next beat
  pass applies it unattended, measured 21 min, so waiting is a legitimate answer and forcing is for
  when the gap has a price (`docs/authentik-runbook.md` §5, which is where all of that is written down).
  Two things about it are easy to get wrong and hard to notice:
  - **The `profile` scope is load-bearing.** The `groups` claim comes only from authentik's default
    profile scope mapping (`blueprints/system/providers-oauth2.yaml:44` at the pinned 2026.8.5), so dropping it makes
    `role_attribute_path` evaluate against a missing claim and every login silently becomes Viewer.
    Members of `titan-tesla-grafana-admins` get Org Admin; everyone else Viewer. Who may reach this
    Grafana at all is decided earlier, at the IdP: the application is bound to `titan-family` or
    `titan-tesla-grafana-admins` in authentik/blueprints-grafana.yaml.
  - **The endpoint paths are asymmetric.** `authorize`, `token` and `userinfo` are global
    (`/application/o/authorize/`), while issuer and JWKS carry the slug
    (`/application/o/<slug>/jwks/`). Composing `.../o/tesla-boards/authorize/` looks obvious and 404s.
    Read them from `/.well-known/openid-configuration` rather than from prose — including this prose.

  `GF_AUTH_BASIC_ENABLED` stays `true` on purpose: it is the only way in when the OIDC config is the
  thing that is broken. Rollback is one line — `GF_AUTH_GENERIC_OAUTH_ENABLED: "false"` — and since
  2026-11-05 it lands on the local admin login on a **public host with nothing in front of it**, because
  the forward-auth middleware is gone. That is a real exposure now rather than a fallback behind a gate,
  so treat it as an emergency measure with a revert time written down, not as a safe default.
- **Stale absolute links live in stored state, not in git.** `grafana.v.arrieta.eu` appears nowhere in
  this repository and nowhere in TeslaMate 4.3.0's source, and TeslaMate has no `GRAFANA_URL` in the
  Deployment or in `teslamate-secrets`. Any link still pointing at an old hostname is in Grafana's
  sqlite on the PVC (dashboard or panel links) or in the TeslaMate database — editing manifests will
  not move it.

### The LiveView socket 302-loop — measured, and deliberately accepted

Symptom: the TeslaMate UI stops updating and shows **Disconnected**, while the page itself is fine and a
reload fixes it. Nothing is wrong with TeslaMate, and nothing is wrong with authentik. It is the same root
cause that took `grafana.titan.arrieta.eu`'s panels down in `docs/grafana-runbook.md` §10, arriving here
through a different mechanism.

**Mechanism.** authentik refreshes its outpost cookie only on a **top-level navigation**. TeslaMate's UI is
Phoenix LiveView, which holds a websocket and reconnects to `/live/websocket` when the socket drops. A
websocket cannot follow a cross-origin redirect, so once the cookie has aged out every reconnect is
answered with a 302 to `auth.titan.arrieta.eu`, Phoenix cannot consume it, and the UI sits disconnected
until something performs a real navigation — which a reload does.

**Measured, not inferred.** Traefik access log for router
`websecure-apps-teslamate-tesla-titan-arrieta-eu`, 7 days, queried from Loki (kubectl's own buffer only
reaches back ~3 h to container rotation):

```bash
NOW=$(date +%s)000000000; START=$(date -d '-7 days' +%s)000000000
curl -sS --get "https://loki.local.arrieta.eu/loki/api/v1/query_range" \
  --data-urlencode 'query={app_kubernetes_io_name="traefik"} |= "/live/websocket"' \
  --data-urlencode "start=$START" --data-urlencode "end=$NOW" --data-urlencode 'limit=500'
```

36 attempts: **10 upgraded** (logged as status `0`, because Traefik writes the line when a hijacked
connection closes — one lived 37 541 ms) and **26 answered 302**. The 302s are not spread evenly; they
come in three bursts on 2026-11-04 — `10:06:53`–`10:07:09`, `12:02:12`–`12:02:14`, `16:28:25`–`16:28:26`
— and the gaps inside the first burst are `1s,1s,1s,1s,2s,5s,5s`, which is Phoenix's own reconnect
backoff. So the socket works on a fresh cookie and loops on an aged one.

**The decision: the gate stays.** Issue #243 offered the same fix #242 applied to Grafana — drop the
`forwardAuth` Middleware and let the app's own login be the gate — and it was **declined for this host**.
Grafana could afford that because authentik OIDC inside Grafana does admission: the application's group
bindings refuse outsiders at the IdP before a token exists. TeslaMate has no authentik integration. Its
login is Tesla's OAuth (`TESLA_AUTH_HOST=https://auth.tesla.com`), which proves *a* person signed in and
proves nothing about whether that person belongs to this household. The Middleware is therefore the only
thing enforcing group membership here, and dropping it would swap "a member of titan-family /
`titan-grafana-admins` / `titan-tesla-grafana-admins`" for "anyone who can produce a Tesla account". This
host is car location history. Operator decision, 2026-11-05.

**What the kept gate is now asserted by.** Once both Grafanas stopped passing through here, this became
the only group gate in the tree that nothing proved: `make grafana-oidc-check` asserts the two Grafana
applications' bindings, and nothing at all asserted the `tesla` application's — `blueprint-mount-check`
only asks whether each binding names a group this tree declares. Drop one of these three bindings and
the host admits a wider crowd behind a healthy-looking login page. `make outpost-binding-check` now
fails if that set changes, if `policy_engine_mode` stops being `any`, if a second proxy provider
appears, if `cookie_domain` moves off the apex, or if `skip_path_regex` grows — the last of which is
the very field the rejected alternative below turns on.

**And the gate now keeps cleartext away too.** This Ingress used to pin no entrypoint, so the
`forwardAuth` attached to the `:80` router as well and `http://tesla.titan.arrieta.eu/` answered `302` to
authentik over an unencrypted connection — measured. The outpost cookie and the TeslaMate session both
travelled in the clear on that router. Pinned to `websecure` on 2026-11-05 in the review of #246, the
same line the other public hosts carry, and `make ingress-auth` now fails if the pin is dropped. The two
protocol hosts on this domain stay unpinned on purpose: `/.well-known` has to answer for Tesla's key
fetch and `streaming.` is a TLS-SNI intake, so neither has a cleartext session to protect.

**Checked after the pin, on the same day.** The pin removes a router, so the thing to fear was the socket
losing its route. Traefik's access log at 19:50:57 on 2026-11-05, from the operator's own browser:

```
GET /live/websocket?_csrf_token=…&baseUrl=https%3A%2F%2Ftesla.titan.arrieta.eu&…&vsn=2.0.0   status 0
```

`status 0` is Traefik's marker for a hijacked connection — the upgrade happened, the request was not
answered at all. That is the healthy shape and it is emphatically not the `302` this path answered on 26
of 36 attempts before the gate decision. The page around it served normally too: `/` `200`, `app.js`
and `app.css` and the icon font `200`. What this does **not** prove is that a driving car streams
through that socket — it proves the socket is reachable over the pinned router.

**So the remedy is the reload.** Click it, or press the browser's reload. It is a top-level navigation, so
it refreshes the outpost cookie and the socket reconnects. If it comes back the moment you open a tab, that
is a different fault — check the outpost is alive (§9, the 404 that is not Traefik) rather than assuming
this one.

**Two alternatives were considered and rejected**, recorded so nobody re-derives them during an incident:

- **`skip_path_regex` on the outpost provider for `^/live/websocket`.** Rejected on blast radius: the
  provider is `forward_domain` over `titan.arrieta.eu` and serves every host under the apex, so a
  `skip_paths` entry exempts that path on **all** of them — including `investing-agent`, which has no
  LiveView and no business being exempt. The existing `^/\.well-known` value is narrow enough to be safe
  precisely because that path means something on every host; `/live/websocket` does not.
- **Split the websocket onto its own `IngressRoute` with no middleware.** Rejected on two counts. It makes
  the socket reachable without authentik, which is only safe if TeslaMate's LiveView mount requires its
  own Phoenix session — unverified, and this repo does not widen a gate on an assumption. And
  `vendor/traefik-crds/` ships `middlewares.yaml` and `ingressroutetcps.yaml` but **not**
  `ingressroutes.yaml`, so `make crd-check` could not validate the object it would be trusting.

**Not proven.** That a reload is the whole recovery — nobody has watched a disconnected LiveView come back
on reload and confirmed it in the access log. The 19:50:57 socket above is a *fresh* connect, which is the
same shape a reload produces but was not observed as a recovery from a drop. And whether a stranger's
Tesla account, once past Tesla's OAuth, can see anything of this car's: that was not established, which
is exactly why the gate was kept rather than reasoned about.

## 10. Not yet proven, and what would prove it

Written at implementation time, before the car has ever talked to this. Each line is a claim the rest of
this file depends on and the command that retires it.

| claim | command that proves it |
|---|---|
| the vehicle accepts a publicly trusted CA for `telemetry.titan.arrieta.eu` | `scripts/tesla-push-telemetry-config.sh status` → `synced: true`, then a frame in fleet-telemetry's log |
| the decoded Redis payload shape matches what the forwarder and bridge expect | §4's synthetic publish, then a frame reaching TeslaMate |
| the Tesla app accepts `https://authorize.titan.arrieta.eu/callback` as a redirect URI | §5a's flow reaching the callback; Tesla rejects an unregistered URI before the login form appears |
| Tesla honours a scoped-down refresh, so a `vehicle_device_data` grant survives `refresh.ex`'s hardcoded `openid email offline_access` | sign in via §5a, then wait past the first token refresh (≤1 h) and confirm `GET /api/1/vehicles` is not 401 — this is the single most likely silent failure in the whole pipeline |
| the polling budget holds | §3, 2026-11-30: EUR 8.21 over the 11-23 → 11-30 window at the old values, all of it in the Data bucket, ≈EUR 35/month and at least EUR 41/month once the 11-27 metrics gap is excluded. What is unmeasured is the set that replaced them: a week after it lands, read *Cost (EUR)* / *Last 7 days* and take **both** readings per §3. The target is unit-independent — the whole account's Data bucket under the $10/month discount, which is under 5,000 requests/month at the published $0.002 per request |
| the metering **unit** is unproven | §3 carries two readings because nothing has proved which is right, and they differ by 9×. Two things would settle it: a Tesla invoice line itemising the Data category, or a count of `vehicle_data` requests over a fixed window compared with the Data bucket for that same window — equal means a unit is a request, one ninth of it means nine units per poll. There is no instrument for the second in this tree: TeslaMate logs state transitions, not requests, so the count has to come from something that sees the requests themselves. Until one exists, do not "simplify" §3 down to a single reading |
| `nginx-unprivileged`'s UID 101 can read the mounted key | `kubectl -n apps logs deploy/tesla-wellknown` and the curl in §8 step 4 |
| `tesla-boards` is reachable only through its own OIDC now that nothing stands in front of it | `curl -sSIL https://tesla-boards.titan.arrieta.eu/` and read the **last** hop before authentik: it must be `auth.titan.arrieta.eu/application/o/authorize/` with `redirect_uri=…%2Flogin%2Fgeneric_oauth` (Grafana issuing it) and **not** `…%2Foutpost.goauthentik.io%2Fcallback` (an outpost still in front). Measured on the already-ungated `grafana.titan`, the chain is `/` → `302 /login` → `307 /login/generic_oauth?redirectTo=` → `302` to that authorize URL, so a single `curl -sSI` on `/` shows only `Location: /login` and proves nothing either way — follow the redirects or the check reads as a failure on a correct deploy. Then `curl -sS -o /dev/null -w '%{http_code}\n' http://tesla-boards.titan.arrieta.eu/` → 404, i.e. the cleartext router really is gone. Committed bindings are not applied bindings — `make grafana-oidc-check` proves the tree, not authentik's database (§9). |
| the boards keep polling past the outpost cookie's lifetime — the entire reason the gate came off | leave one dashboard open past ~10 min and confirm `/api/ds/query` keeps answering `200` with no 302 burst on that router. This is the §9 mechanism arriving through Grafana's XHR path; `docs/grafana-runbook.md` §10 carries the same open test for `grafana.titan`, and neither host has been watched end to end. |
| the local Grafana admin is not an internet-facing password guess | `GF_AUTH_DISABLE_LOGIN_FORM` is `true` on both Grafanas since 2026-11-05, so `/login` offers only the authentik button and `?disableAutoLogin=true` no longer surfaces a password field — `make grafana-oidc-check` asserts the pairing (basic auth on, form hidden) on both. What is **not** proven: that the API escape hatch still works when it is needed. Confirm once, deliberately, with `curl -c- -XPOST -d '{"user":"admin","password":"…"}' https://tesla-boards.titan.arrieta.eu/login` — Grafana's own docs say the setting hides the form and does not gate `POST /login`, and a break-glass path you have never used is not a break-glass path. |

Retired by the migration of 2026-10-17: **the migrated database is intact**. §7 records the counts
that proved it, and `private.tokens` holding exactly one row is part of that proof — TeslaMate will
start with zero token pairs and refuse to start with two.

Retired by measurement on 2026-10-19, and retired **negative**:

| claim | what was actually found |
|---|---|
| the decoded Redis payload shape matches what the forwarder and bridge expect | **cannot be tested yet.** The forwarder reports `{"connected":true,"forwarded":0,"rejected":0,"lastPost":"never"}` over two days, `fleet-telemetry` has logged nothing since its own startup on 2026-10-17T16:34:05 with `log_level: info`, and the bridge has never had a websocket attached. Nothing has ever been published, so §4's synthetic publish is the only way to exercise this path until the car is pointed at it. |
| TeslaMate's own polling survives a car coming online | **it did not.** With a wildcard on `streaming.titan.arrieta.eu` it crash-looped instead — §6. Replaced by the single-name certificate, and **the certificate decision is now proven**: Erlang's default matcher returns `false` for the old wildcard and `true` for the live single-name cert, tested directly against both DER files. A real `Stream connected` from a car was observed on 2026-11-25 — §6 and the retirement below. |

Retired by measurement on 2026-10-19, and retired **positive** — see
`docs/tesla-telemetry-bringup-2026-10-19.md` for the evidence behind each line:

| claim | what was actually found |
|---|---|
| the vehicle accepts a publicly trusted CA for `telemetry.titan.arrieta.eu` | **moot as posed.** The vehicle does not choose a chain: Tesla requires a `ca` field and the car pins whatever PEM you send. `ca` omitted is not a fallback to the public store, it is a rejected config (`ca is not a valid PEM`). §5 rewritten. |
| the vehicle can be told to stream at all | **yes.** `updated_vehicles: 1`, then `socket_connected user_agent=Hermes/1.16.9 (vehicle_device)`. |
| the decoded Redis payload shape matches what the forwarder and bridge expect | **yes, at small volume.** `cmdstat_publish:calls=4` and `forwarded:4, rejected:0, lastPost:ok`. Not yet exercised at driving volume. |
| the forwarder's `PATTERN` matches the producer's channel | **yes.** Upstream `vinChannel` is `tesla_telemetry_V_{VIN}` (`datastore/redis/redis.go` at v0.9.5) and `tesla_telemetry_V_*` matches it under PSUBSCRIBE; `pubsub numpat` = 1. |

Retired by measurement on 2026-11-27, and retired **positive**. Three independent readouts agree that
the path from the car to TeslaMate carries vehicle data:

| claim | what was actually found |
|---|---|
| a frame reaching TeslaMate (§4's synthetic publish, but better: a real one) | **yes.** `tesla-streaming` has logged **2345 `data:update` frames** pushed to a TeslaMate websocket — 2089 for `LRWYHCEK6PC004910`, 256 for `5YJ3F7EBXKF523805` — spanning 2026-11-19 09:16:16Z to 2026-11-25 12:51:30Z, carrying GPS, odometer, SoC and shift state (`…,23603.97,70,,,42.461907,-2.430161,0,P,,,`). TeslaMate did not merely receive them, it acted on one: `2026-11-25 12:45:09.398 [info] Online / Start of drive initiated by: %TeslaApi.Stream.Data{time: ~U[2026-11-25 12:45:09.273Z], odometer: 23601.889840905482, soc: 71, est_lat: 42.474581, est_lng: -2.401617, power: 0, shift_state: "R"}`. A drive **started by a stream frame**, not by polling. |
| sustained volume, and `forwarded` compared against `publish` | **they match.** `cmdstat_publish:calls=3671` against `{"connected":true,"forwarded":3671,"rejected":0,"lastPost":"ok"}` — publish equals forwarded, nothing rejected, over the forwarder's whole uptime. In the same window the car's `socket_disconnected` counters read `V` = 656, 452, 808, 1142 and 640 **bytes** across five sessions, which is a parked car's worth of data, not a stall. |

Re-proven on 2026-11-29 after a full day of driving, so this is not a one-session accident: **4668
frames** delivered to TeslaMate across 05:00–16:00Z, and **3 of that day's 7 drive starts were
stream-initiated** (`%TeslaApi.Stream.Data` at 05:27:20Z, 13:12:14Z, 13:14:40Z) while the other 4 came
from polling (`%TeslaApi.Vehicle.State.Drive`). Read that ratio correctly: **a polling-initiated drive
is not evidence of a broken stream.** Whichever path notices the shift change first wins the race, and
polling at 30 s while driving often does. What the stream buys is the density between polls, not the
switch itself.

Still open after that: **a long high-rate trip.** The frames above came from two cars in ordinary use,
one of them a drive with real shift changes; the promise-chain serialisation §5 warns about has not
been watched under a sustained burst, and `rejected` has never been non-zero for any reason at all.

One warning attached to that first row of the table above, learned the hard way on 2026-10-19: if you
switch `telemetry.titan.arrieta.eu` to a single-name certificate, **declare its A record in
`public-dns-tf` in the same change.** The DNS-01 challenge node shadows the `*.titan` wildcard and
silently takes the host out of DNS while the `Certificate` reports `Ready`. §6 has the mechanism and
the check.

## 11. Deliberately not done

Remote vehicle commands (no standing vehicle-command proxy — §5 runs one on a laptop, once), elevation
enrichment (`OPENTOPODATA_URL` empty), and live instantaneous power, which the bridge reports as 0.
TeslaMate's settings — vehicles, geofences, charge costs — live in the database and not in git, so they
are backed up by the CNPG stream and not by this repo. Each omission is a separate change with its own
spec if it is ever wanted.

**Home Assistant MQTT came off this list on 2026-11-24.** Home Assistant now subscribes to TeslaMate
rather than holding its own Tesla developer application, because two consumers of one Tesla account
share one `$10/month` discount and one per-vehicle rate limit, and the second one had never been inside
the budget in §3 — its `$1.83` in November was the difference between inside the discount and
suspended. The design, including why the transport is cleartext and what would reopen that, is
[`superpowers/specs/2026-11-23-titan-teslamate-mqtt-home-assistant-design.md`](superpowers/specs/2026-11-23-titan-teslamate-mqtt-home-assistant-design.md).

**The broker has no topic ACL, and that is a measured fact rather than an omission.** An `acl_file`
scoped to `teslamate` was written, loaded, and then never consulted: the add-on's `go-auth` plugin also
registers for `acl-check` and answers first, on Home Assistant's behalf, with allow. The config was
removed rather than left in place looking like a control. So a captured MQTT credential reads
everything the broker holds. The exposure is bounded by the path — WireGuard mesh and home LAN — and
by nothing else. §5 of the spec is the full record, including the enumeration of who is on that broker.

**Home Assistant's own Tesla integration was disabled on 2026-11-24**, which was the whole point of the
switch. One step remains and it is deliberately last: after a full billing cycle showing $0.00 on the
developer application that integration used, retire *that* application on developer.tesla.com. Not the
one TeslaMate uses — TeslaMate's application holds the Fleet Telemetry configuration both cars stream
through, so retiring the wrong one takes the stream down and the pairing must be redone by hand. Two
applications on one account look interchangeable in that dashboard and are not.

Two behaviours that read as breakage and are not, both documented TeslaMate behaviour rather than
local findings:

- Every TeslaMate restart logs one `conflicting MQTT discovery message` warning per legacy topic per
  car — 62 of them. TeslaMate clears its former per-entity discovery format on startup and Home
  Assistant sees each zero-byte retained publish. No entity changes and none is removed.
- With discovery **disabled** the same zero-byte cleanup still runs on every start, so turning it off
  is not silent either: the car's entities are removed from Home Assistant at the next restart.

What the switch costs Home Assistant: live instantaneous power, which arrives as `0`, and elevation,
which is not enriched at all — both §10, both properties of the telemetry path rather than of MQTT,
and neither fixed by this change. Remote commands were never in use, which is the only reason this was
a swap rather than a redesign.
