# open_webui rollback-rate alert — investigation, 2026-12-18

`PostgresRollbackRateHigh` (severity warning) has fired continuously since 2026-11-20 on
`pg_stat_database_xact_rollback{cluster="titan",instance="postgres-titan",datname="open_webui"}`,
ratio ~14.7% (oscillating 15–23%), cumulative rollbacks 84,884 at the time of the alert report.
The rule lives in `k8s-casa` at `apply/50-apps/monitoring/postgres-alerts.yaml` and is evaluated by
casa's Prometheus. **Nothing in this repo needs changing.** This file records why, so the next person
does not re-run the same investigation.

## Verdict

No user data is being lost. The rollbacks are open-webui's own background pollers closing read-only
SQLAlchemy sessions with `ROLLBACK`. Postgres counts a read-only transaction that ends in `ROLLBACK`
in `xact_rollback` exactly as it counts a failed write, and an idle app makes the ratio meaningless:
the pollers supply both the numerator and the denominator, and they alone satisfy the rule's
`>1 txn/s` floor.

## Evidence

**No Postgres-side errors.** `postgres-1` logs over 24h contain zero records with
`database_name=open_webui` — no `ERROR`, no `FATAL`, no stray-transaction warnings. The only ERRORs
on the instance are coder's own `telemetry_locks` duplicate-key (`database_name=coder`, sqlstate
23505), a different database and benign. So the rollbacks are clean client-issued `ROLLBACK`s, not
aborted statements. Postgres logs every error it raises; the absence of any for `open_webui` is the
proof, not an inference.

**No application errors either.** Loki over 30 days
(`{app="open-webui"} |= "ERROR"`, 1000-line limit) returns 19 lines total: 16×
`open_webui.utils.automations:scheduler_worker_loop` (a transient `psycopg.errors.ConnectionTimeout`
on pool checkout inside `claim_due_timers`, self-recovered) and 3×
`open_webui.utils.oauth:_refresh_token:920`. Against ~1.2M rollbacks in the same window, the
rollbacks are not accompanied by application errors. Loki note: syslog streams carry no `cluster`
label — select on `host=` or `app=`, a `{cluster="titan"}` filter returns empty and reads as "no
logs".

**The rate is metronomic, which user traffic cannot be.** `rate(...xact_rollback[10m])` sits at
0.46/s flat across the whole 24h including 03:00–05:00, and the commit rate is equally flat at
2.9/s. The app serves roughly 800 HTTP requests a day, nearly all `/ready` probes. A rate that does
not vary with the hour is a timer, not a user.

**The pollers are unconditional in v0.13.5.** `backend/open_webui/main.py:456` starts
`scheduler_worker_loop` on every instance with no feature flag. Its loop
(`backend/open_webui/utils/automations.py:90-147`) wakes every `TIMER_POLL_INTERVAL` (default 1s)
and calls `claim_due_timers`, which opens a session, runs `SELECT … FOR UPDATE SKIP LOCKED`, finds
nothing, and **commits anyway** (`backend/open_webui/utils/timers.py:199`) — an empty claim is a
committed transaction. `Automations.claim_due` (`models/automations.py:418,467`) does the same.
Alongside it: `Config.get` hits the DB on every call with no cache (`models/config.py:144-150`,
`PERSISTENT_ENABLED` defaults true at `config.py:3429`), the socket app reconciler polls every 5s
(`socket/apps.py:334`), `periodic_socket_authentication` every 30s (`socket/main.py:463-465`), and
the readiness probe does a DB ping every 10s. Sessions that close without committing issue
`ROLLBACK`. That is the 0.46/s.

## What was ruled out

- **Failed embedding calls / model-call exceptions on the write path.** No Postgres errors, no
  tracebacks in 30 days beyond the 19 lines above. The `Batches: 1/1` tqdm lines in the app log are
  successful embedding runs.
- **Auth middleware that writes then throws.** The 3 OAuth refresh failures are real but rare and
  self-recovering: the user is logged out and signs in again. They are not 1.2M rollbacks.
- **A connection leak or pool exhaustion.** `pg_stat_activity_count{datname="open_webui"}` shows 7
  idle connections and 0 idle-in-transaction. Transactions complete in sub-second bursts.
- **A version bump that introduced it.** The bumps nearest the 2026-11-20 start were v0.13.3
  (deployed 11-15, commit `8f1542b`) and v0.13.4 (deployed 11-22, `dae9aa3`). The polling design is
  current upstream behaviour and predates both; v0.13.5 (`57e219e`, deployed 12-02) still runs it.
  Upstream has no matching issue — the only rollback-titled hit is #29131, a pgvector fix closed in
  August.

## Honest limits

- Casa's Prometheus retention ends at 2026-12-01, so the 11-20 inflection cannot be pinned to a
  deploy from metrics. The ratio hovers 15–23% against a 10% threshold, so *when* it latched is
  plausible but unproven.
- Without statement logging (a mutating CNPG change, out of scope for the read-only `k8s-reader`
  identity) the 0.46/s cannot be attributed to one specific query. The loop class and the specific
  pollers are named above; the exact split among them is not measured.
- The rule's honest blind spot is unchanged: a real error storm on `open_webui` would also produce
  Postgres ERRORs, which this investigation can see. Silence here is not the same as the rule being
  decorative.

## Recommended action — deliberate silence, in k8s-casa

Not a fix (nothing user-facing is broken) and not an upgrade (this is current upstream design).
The rule must not be changed from this repo. Two options for the casa side, first preferred:

1. **Add a rollback-rate floor to the rule**, e.g. `and rate(pg_stat_database_xact_rollback[…]) > 1`.
   Background poll churn at 0.46/s cannot trip it; a real error storm, which also raises Postgres
   errors and far more than 1 rollback/s, still would. This hardens the rule for every idle app, not
   just open_webui.
2. Or exclude `datname="open_webui"` with a comment citing this file.

Option 1 is preferred because option 2 silences the database rather than the failure mode.

## Not proven

- Whether any of the 0.46/s is user-visible work that open-webui retries successfully. Nothing
  observed suggests it, but statement-level proof would need `log_statement` on the cluster.
- The 16 transient pool-checkout timeouts over 30 days are unexplained beyond "transient". If they
  ever cluster in time, that is a separate investigation (pool size, `DATABASE_POOL_TIMEOUT`,
  network).
