# Leeway local API v1

Specification: `docs/spec.md`.
Contract version: 3.0.0. All percentages are percentage points (0 to 100 for
readings, possibly above 100 for forecasts). Times are RFC 3339 UTC strings.
Unknown readings and reset times are explicit JSON nulls, never zero.

## Transport and compatibility

Bind to `127.0.0.1` only, port 8799 by default (policy `port`). Accept a Host
of `127.0.0.1:<port>` or `localhost:<port>`, reject any Origin header and
other hosts with 403. No CORS. Requests and responses use application/json.
Advice bodies have a maximum of 8192 bytes. Invalid bodies return 400,
oversized bodies 413, unknown routes 404, service failures 500. Error body:
`{"schema_version":1,"error":"safe explanation"}`. Do not expose process output,
credentials, session content, or filesystem errors in error messages.

Clients ignore additional response properties. Removing fields or changing
meaning requires a schema version change. The `provider`, `source` and `error`
values may grow without a version change when Leeway learns a new source; a
client skips an account whose provider it does not know. Status and refresh responses use
`schema_version: 5`; advice uses version 2; errors retain version 1; headroom uses version 2. The URL remains
`/v1` because this contract has not been published. Nullable response fields are present even when null.

## GET /v1/status

Returns the cached status, including current-window history. This endpoint
never runs the Claude or Codex CLI. CLI `leeway status --json` returns this same shape.
`POST /v1/refresh` explicitly refreshes and returns the same shape; the app
may instead call `UsageService.status(refresh: true)`. Polling defaults to
15 minutes and supports 5, 10, 15, or 30 minutes.

Account `id` is stable, unique across providers, and is the key in `history`
and in policy account references. `label` is the editable user name, never
an email. `config_dir` and `aliases` are local directory paths, not identity
or credential contents. Disabled accounts are excluded. Deduplication compares
provider and resolved config-directory paths, with discovery order choosing the
canonical account. Explicit alternate directories registered in policy appear in
`aliases` when they resolve to that same directory, including symlinks. Their
local histories are combined by timestamp. Distinct directories remain distinct
accounts and are polled separately even if they belong to the same signed-in
identity. Matching quota percentages never imply identity.
`as_of` is the source reading time; age is
`generated_at - as_of`. Failed refreshes retain the last reading with
`stale: true` when the failure is newer than the retained source timestamp.
A valid weekly-only probe is fresh unless an earlier, still-active five-hour
window must be retained. Expired windows do not age a fresh source timestamp.
App `recorded_at` is mapped directly from `as_of`. Events without a valid percentage and reset window are failed
readings, as are percentages outside 0 to 100. Expired windows have null percentage and reset.

`source` names how the reading shown was taken: `probe` (a minimal Claude request),
`codex-app-server` (Codex's `account/rateLimits/read` through its CLI, which covers the
account wherever its sessions run), `codex-log` (the rate-limit records Codex writes on this
machine, which miss sessions run elsewhere) or `grok-cache`. Codex readings come from the logs
only for an account the app server has never answered for, under any of its ids. A reading whose windows come from
readings of different sources, or one stored before readings kept their source, reports
`codex-log` for Codex.

`error` is a safe per-account reason for the latest refresh in this service:
`cli_missing`, `timeout`, `not_signed_in`, `invalid_output`, `probe_failed` (the Claude probe
exited with an error and printed no usage event, or Codex's app server gave no rate limits answer) or `no_rate_limit_event` (the probe ended
without printing a usage event); successful readings clear it. Cached readings and their timestamps survive a failure. Reasons never
contain stdout, email addresses or authentication details. SQLite preserves readings,
stale failure flags and the safe reason of the latest failure across restarts, so a
process that did not poll shows the same reason as the one that did.

Each `history` point is `[timestamp, percentage]`. A point estimated from the account's own
session transcripts has a third element, `true`; real readings never carry it. A new account is
backfilled once, at its first real reading, so its forecast works at once: the hourly token
counts of the current week's transcripts (Claude `<config_dir>/projects`, Codex `<config_dir>/sessions`)
are accumulated and scaled so the last estimated point equals that first reading's weekly
percentage. Only timestamps and token counts are read. From the third real reading in the
window the estimated points disappear from `history` and from the forecast.

Only one process polls at a time. The polling process holds an exclusive lock on
`~/Library/Application Support/leeway/poll.lock`; the system releases it when that
process exits. Any other process, such as the CLI next to the menu bar app, serves
the shared SQLite history and never launches a probe or reads provider logs while
a poller exists, so the same account is never read twice in one round. A process
without the lock tries to take it at each scheduled round (`pollRound()`), so another process takes
over within one round after the holder quits; a scheduled round in a process that cannot take the lock
does nothing and never leaves a request. An explicit `refresh` in a process without the
lock does not probe: it leaves a request in the store, returns the cached status, and the
polling process takes a reading at its next check (the `serve` command and the menu bar app
check every 5 seconds, and the app shows the new reading when the poller stores it). `poller` in the status document says which case applies to the
process that answered: `"self"` (this process holds the lock), `"other"` (another
process holds it) or `"none"` (nobody is polling, so readings only change on an explicit
refresh).

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "StatusV5",
  "type": "object",
  "required": ["schema_version", "generated_at", "poller", "accounts", "history"],
  "properties": {
    "schema_version": {"const": 5},
    "generated_at": {"type": "string", "format": "date-time"},
    "poller": {"enum": ["self", "other", "none"]},
    "accounts": {"type": "array", "items": {"$ref": "#/$defs/account"}},
    "history": {"type": "object", "additionalProperties": {
      "type": "array", "items": {
        "type": "array", "prefixItems": [
          {"type": "string", "format": "date-time"}, {"type": "number"}, {"const": true}
        ], "minItems": 2, "maxItems": 3
      }
    }}
  },
  "$defs": {
    "moment": {"type": ["string", "null"], "format": "date-time"},
    "number": {"type": ["number", "null"]},
    "window": {
      "type": "object", "required": ["pct", "resets_at"],
      "properties": {
        "pct": {"type": ["number", "null"], "minimum": 0, "maximum": 100},
        "resets_at": {"$ref": "#/$defs/moment"}
      }
    },
    "forecast": {
      "type": "object",
      "required": ["seven_day_pct_at_reset", "average_pct_at_reset", "recent_pct_at_reset", "range_low", "range_high", "next_round_pct", "exhausts_at", "confidence"],
      "properties": {
        "seven_day_pct_at_reset": {"$ref": "#/$defs/number"},
        "average_pct_at_reset": {"$ref": "#/$defs/number"},
        "recent_pct_at_reset": {"$ref": "#/$defs/number"},
        "range_low": {"$ref": "#/$defs/number"},
        "range_high": {"$ref": "#/$defs/number"},
        "next_round_pct": {"$ref": "#/$defs/number"},
        "exhausts_at": {"$ref": "#/$defs/moment"},
        "confidence": {"enum": ["none", "low", "medium", "high"]}
      }
    },
    "account": {
      "type": "object",
      "required": ["id", "label", "provider", "config_dir", "registered", "aliases", "plan", "five_hour", "seven_day", "forecast", "source", "stale", "error", "as_of", "target_low", "target_high", "status", "hours_early", "severity"],
      "properties": {
        "id": {"type": "string", "minLength": 1},
        "label": {"type": "string", "minLength": 1},
        "provider": {"enum": ["claude", "codex", "grok"]},
        "config_dir": {"type": "string"},
        "registered": {"type": "boolean"},
        "aliases": {"type": "array", "items": {"type": "string"}},
        "plan": {"type": ["string", "null"]},
        "five_hour": {"$ref": "#/$defs/window"},
        "seven_day": {"$ref": "#/$defs/window"},
        "forecast": {"$ref": "#/$defs/forecast"},
        "source": {"enum": ["probe", "codex-app-server", "codex-log", "grok-cache", null]},
        "stale": {"type": "boolean"},
        "error": {"enum": ["cli_missing", "timeout", "not_signed_in", "invalid_output", "probe_failed", "no_rate_limit_event", null]},
        "as_of": {"$ref": "#/$defs/moment"},
        "target_low": {"type": "number", "minimum": 0, "maximum": 100},
        "target_high": {"type": "number", "minimum": 0, "maximum": 100},
        "status": {"enum": ["under", "on_target", "over"]},
        "hours_early": {"type": ["number", "null"], "minimum": 0},
        "severity": {"enum": ["amber", "red", null]}
      }
    }
  }
}
```

`average_pct_at_reset` is the current usage divided by the fraction of the
seven-day window elapsed at `generated_at`. `recent_pct_at_reset` adds the pace
between the first reading at or after 24 hours ago and the latest reading,
carried from `generated_at` to the reset. Recent pace requires at least two
readings spanning at least six hours inside both the current weekly window and
the last 24 hours. A single point, duplicate timestamps, a shorter observed span,
or readings from before the weekly start or the last-24-hour cutoff cannot
qualify. Negative consumption is clamped to zero. Both projections are rounded to one
decimal and never below current usage. Fewer than two weekly readings gives
null projections. Without a qualifying six-hour span, the recent projection and
its deprecated alias are null, confidence is low, and both range bounds equal
the available weekly average. Short bursts cannot raise risk through an
unqualified recent projection; the weekly average still determines status.

`seven_day_pct_at_reset` aliases `recent_pct_at_reset`, including nulls.
There is no third forecast. `range_low` and `range_high` are the minimum and
maximum of available projections, or null when neither is available.
`exhausts_at` uses that same recent pace. `next_round_pct` adds the last five
hours' rise with a one-point minimum. No current reading or a missing or expired
reset gives no forecast. History contains readings since reset minus seven days
and is thinned only for presentation, after calculating forecasts.

Per-account targets default to `target_low: 75`, `target_high: 100`.
Both bounds are in 0 to 100 and `target_low < target_high`.
`status` compares the entire forecast range with this inclusive interval:
`under` when `range_high < target_low`, `over` when `range_low > target_high`,
and `on_target` when the ranges overlap, including equality. With no forecast,
status is neutral `on_target`; this does not assert that the account has a forecast.
Missing readings remain explicit nulls, with `stale: true` when no reading exists.
Measured usage at 95 no longer overrides the weekly range verdict.

For `over`, `hours_early` is `max(0, resets_at - exhausts_at)` in hours,
or null when either timestamp is unavailable. `severity` is `red` above 12
hours, `amber` at or below 12 and when no early exhaustion is predicted.
Other verdicts have null `hours_early` and `severity`. Forecast calculation is unchanged.

Policies accept only `target_low`, `target_high` and `over_target` for target settings.
Obsolete `ceiling` and `over_ceiling` keys are rejected as unknown keys, with
instructions to use the target fields. Reserve-account routing remains available.

## POST /v1/advise

Optional `account`
restricts the preferred account by id or unique label; its configured
reserve account is the next candidate. Optional `candidates` is an ordered list
of account ids or labels to try after the preferred account, in that order,
instead of its configured reserve; a repeated or empty name is refused with 400.
Optional `target` (1 to 100, percent of the week) replaces the policy target high
of every candidate for this one answer, so a caller can ask where an account lands
at its reset against its own line; 0, 101 and non-numbers are refused with 400.
Without `target` the policy applies as before. Optional `agent` restricts the
provider. Paths are matched against policy projects in order, first match
wins. Without project rules every enabled account is eligible. Builder and
reviewer prefer Codex then Claude; other roles use Claude unless `agent` is
explicit. Empty model means keep the Codex model configured by its CLI.

Request JSON Schema:

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "AdviceRequestV2", "type": "object",
  "required": ["repo", "role", "task_class"],
  "properties": {
    "repo": {"type": "string", "minLength": 1},
    "role": {"enum": ["builder", "reviewer", "explorer", "planner", "evaluator"]},
    "task_class": {"enum": ["mechanical", "integration", "design"]},
    "agent": {"enum": ["claude", "codex", null]},
    "account": {"type": ["string", "null"], "minLength": 1},
    "target": {"type": ["number", "null"], "minimum": 1, "maximum": 100},
    "candidates": {"type": ["array", "null"], "items": {"type": "string", "minLength": 1},
                   "minItems": 1, "uniqueItems": true}
  },
  "additionalProperties": false
}
```

Response JSON Schema:

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "AdviceV2", "type": "object",
  "required": ["schema_version", "verdict", "agent", "account", "model", "effort", "config_dir", "reason", "retry_at", "headroom_pct", "target_used"],
  "properties": {
    "schema_version": {"const": 2},
    "verdict": {"enum": ["go", "switch", "wait", "deny"]},
    "agent": {"enum": ["claude", "codex", ""]},
    "account": {"type": "string"},
    "model": {"type": "string"},
    "effort": {"type": "string"},
    "config_dir": {"type": "string"},
    "reason": {"type": "string"},
    "retry_at": {"type": ["string", "null"], "format": "date-time"},
    "headroom_pct": {"type": ["number", "null"], "minimum": 0},
    "target_used": {"type": ["number", "null"], "minimum": 1, "maximum": 100}
  }
}
```

Schema 2 over schema 1 only adds `target_used`: the weekly target high, in percent, the
answered account was judged against (the caller's `target`, or the account's policy
target high), null when no account is eligible. Clients that accept schema 1 must also
accept 2 and ignore the new field. For an over-target week, `wait` carries as `retry_at` the earliest moment the forecast is
under the line if nothing more is used: the weekly reset, or earlier when the average pace or
the recent pace, whichever falls to the target first, brings the forecast to it. When a five-hour block holds too,
`retry_at` is the later of the two.

A five-hour reading at 95 or more blocks the candidate independently of the
weekly verdict. Weekly steering consumes exactly the account `status`:
`under` and `on_target` allow work; `over` follows `over_target`: `switch`
(default) tries the next eligible account, `block` denies, `warn` allows with
an explicit warning. If all candidates are blocked, `wait` names the earliest
known reset, or `deny` when no reset is known. No eligible account denies.
The first usable candidate returns `go`, or `switch` after an earlier block.
Role/tier routing remains in force.

For an `under` account, advice includes `headroom_pct = target_low - range_high`:
percentage points still needed to reach the target at the current forecast pace.
For `on_target`, `over`, or unknown forecasts, `headroom_pct` is null.
This is separate from CLI headroom, which measures remaining current usage
below the target high. Forecast reasons use the actual reset forecast, never
`next_round_pct`. Unknown readings allow work with an explicit reason.

Default model routing: builder mechanical haiku, integration sonnet,
design sonnet with high effort; reviewer sonnet; explorer mechanical
haiku, otherwise sonnet; planner/evaluator opus. `[roles]` overrides with
`model[:effort]`. Codex uses `codex_model` (empty by default), carrying the
selected effort or medium when unset.

The advisor being unavailable is different from a deny verdict. Integrations
must allow and warn on transport/process failure, as required by the spec.

## Swift interface and CLI

API value types are Codable and Sendable. Swift uses camelCase with
snake_case JSON keys. Dates use Foundation Date, encoded as RFC 3339.
`UsageProvider` exposes async throwing `status(refresh: Bool)` and
`advise(_ request: AdviceRequest)`, plus `servePendingRefresh()` (a no-op unless
another process asked for a refresh through the store) and `pollRound()` (one scheduled round: it
reads quota only when this process polls or can take the poll over). `UsageService` implements it with an
injected ProcessRunner and clock, and an optional `PollLock` that makes it poll only
while it holds the lock. SQLite and source access are serialized.
`StatusDocument.accounts` contains `AccountStatus`; `history` maps account
ids to `[HistoryPoint]` encoded as `[timestamp, percentage]` pairs, or `[timestamp, percentage, true]` for an estimate.

CLI commands: `status [--json]`, `headroom --account <id-or-label> [--json]`,
`advise --repo <path> --role <role> --task-class <class> [--agent <provider>]
[--account <id-or-label>] [--target <percent>] [--candidates <id,id>]`, `refresh [--json]`, and `serve`.
Advice always prints JSON. Headroom JSON is
`{"schema_version":2,"account":"id","target_low":75,"target_high":100,"used_pct":20,"headroom_pct":80}`,
with null usage/headroom when unknown; headroom never falls below zero.
`--home <path>` and `--policy <path>` select local fixtures/configuration.
Normal cached commands never probe Claude. `serve` runs periodic refreshes;
it observes atomic policy saves and reschedules a cancellable deadline from the
last refresh when the validated interval changes, without one-second polling.
`refresh` and the app's Refresh now explicitly opt in to a probe.

`leeway version [--json]` prints the build's contract without opening the store:
`{"schema_version":1,"version":"0.3.0","status_schema":5,"accounts_schema":1,"advice_schema":2,"store_schema":3}`.
`store_schema` is the layout of `history.sqlite` this build reads and writes (SQLite
`user_version`). A build whose `store_schema` is older than the file's refuses `status`,
`refresh`, `headroom`, `advise` and `serve` before touching it, prints
`{"schema_version":1,"error":"this leeway is older than the data it would read; use the newer one"}`
on stdout and exits 3. `version` and `help` still answer, so a caller can compare builds.

### The account list

Every client reads one account book, `~/Library/Application Support/leeway/accounts.json`
(under `--home` when given): `{"schema_version":1,"accounts":[{"id","provider","label","config_dir","origin","hidden","order"}],"removed_folders":[...]}`.
`origin` is `discovered` or `added`. `label` is omitted until the user renames the account; the book is the
only authority for names, and a policy account's explicit `label` is copied into it once, when the book has no
name for that folder. Discovery reuses every saved entry whose folder exists, whichever process found it.
Quota targets and routing stay in the policy file. Changes take a lock and replace the file atomically, so the
app, the CLI and other apps can edit together. A build that finds a newer `schema_version` refuses
with the exit 3 error above and never rewrites the file; a damaged file is an error, not replaced. A book is
written at the lowest version that holds its entries: 1 while it lists only Claude and Codex accounts, 2 once it
lists another provider. A build that knows only version 1 refuses a version 2 book as newer instead of reading it
as damaged.

`leeway accounts list|rename <id> <name>|hide <id>|show <id>|remove <id>|add <folder> [--provider claude|codex|grok] [--json]`
print the updated list. With `--json` it is `{"schema_version":1,"accounts":[{"id","provider","label","origin","hidden","folder_exists","order"}]}`
in display order. Rows carry no email, no folder path and nothing read from the folder.
`hide` keeps the row but stops showing and polling the account until `show`. `remove` works for any
origin and remembers the folder, so discovery never brings it back; `add` of that folder clears the memory.
`folder_exists` is false for a row whose folder is gone, which stays listed so it can be removed.
The polling process records newly discovered accounts in the book, so a folder that later disappears stays
listed. `status` and `refresh` omit hidden and removed accounts.

### Bundling the helper

An app that ships its own `leeway` runs `version --json` on its copy and on the installed
one (`/Applications/Leeway.app/Contents/Helpers/leeway`, when present). It uses the
copy with the higher `store_schema`, then the higher `version`, and only a copy whose
`status_schema` and `advice_schema` it understands. A copy that exits 3 is older than the store: use the other one.

`leeway integrations install|uninstall` dispatches the optional Python runtime
before loading policy or opening the history database. Installation does not
require quota readings or a valid policy. See [agent integrations](../integrations/README.md).
