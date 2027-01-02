# ADR 0005: Update scope, request limit and status route on the control receiver

- **Status:** Accepted (owner ruling on #955, 2026-12-19). Extends [ADR 0001](0001-writable-worker-config-control-path.md) and [ADR 0002](0002-remote-worker-upgrade.md); the staged check route is #700.
- **Date:** 2026-12-19
- **Deciders:** RigForge maintainer.

## Context

The control receiver (`util/control-server.py`, `:8082`) authenticates every named `ACCESS_TOKENS` entry like the master `ACCESS_TOKEN`. Remote update routes need a narrower grant, a bound on how often they can be called, and a way to read the outcome of an update check. The receiver is unprivileged and must never reach the network itself, so a check is staged for a root oneshot, as `/apply`, `/upgrade` and `/restart` are.

## Decision

### D1. The update scope is a list of token names

A named token holds the update scope only when its name is listed in `ACCESS_TOKENS_UPDATE`, a JSON array of strings (or `null`, the same as absent) read once at receiver start; `setup` and `apply` refuse any other shape, and every other command only warns, so a deployed rig keeps mining, while the receiver grants no named token from a list of any other shape, a list holding one non-string included. The master `ACCESS_TOKEN` always holds it. There is no second key and no per-route key. The receiver matches raw tokens only, so the derived read bearer is never accepted on `:8082`. Because it sees only the bearer, a value shared by the master and an entry, or by two entries, holds no update or restart grant at all, and the receiver logs the entry names at start.

### D2. The status code matrix

For an update-scoped route: no, wrong or derived read token is `401`; a valid token without the scope is `403`; a `POST /update` or `POST /update-check` while an update is staged or running is `409`; a request over a limit is `429`. After the failed-authentication limit (D3), which answers `429` first, the checks run in that order. `GET /update/status` starts nothing, so it has no `409`.

### D3. Request limits, in memory, per source and receiver-wide

Update-scoped requests that pass the checks above are limited to 20 per source address, whatever token they carry, and 40 across the receiver, over a sliding 60 seconds (`REQUEST_LIMIT`, `REQUEST_GLOBAL_LIMIT`, `REQUEST_WINDOW` in `util/control-guard.py`). The receiver-wide cap exists so that a spread of source addresses cannot bypass the per-source one. Named tokens together may take at most 30 of the 40 (`REQUEST_NAMED_LIMIT`), which reserves 10 a minute inside the same total for the master token, so a granted named token cannot lock the master out; the total never exceeds 40. A request is counted before the route does its work, so answers `200`, `500` and `503` count, and so does a refusal by the route itself, such as the `409` for an update check in flight (#700); requests answered `401`, `403`, `409` or `429` by the checks of D2 do not. The state is process memory, at most 110 timestamps, and starts empty on every receiver start. This sits beside the failed-authentication limit (10 per 60 seconds per source) and the per-verb cooldowns, and replaces neither.

### D4. `GET /update/status` serves a projection of a state file

The root oneshot that performs a check (#700) writes `update-check-status.json` in the receiver's state directory. The route reads it on every call, so the answer survives a reboot and costs the rig no network request and no timer. It never forwards the file: it opens it without following a symlink or blocking on a pipe, refuses anything that is not a regular file, larger than 64 KiB or not strict JSON, and rebuilds a fixed set of fields. Values not in the expected shape are `null`. The `reason` and `note` fields are served only when they are one of the fixed sentences the #700 oneshot writes (its exit code and timeout seconds may vary); other text is `null`, because a host name cannot be told apart from an ordinary word. Any string in the answer that contains a configured token, in any letter case, is `null`. No file, or no record yet, is `503`; an unreadable record is `500`. When #700 changes a sentence it changes this list in the same PR.

### D4a. The update record joins the status route (#957)

The root oneshot that hands an update to the image updater (#957) writes `update-status.json` beside `update-check-status.json`, and `GET /update/status` serves both: the top-level `status`, `change_id`, `applied_at`, `age_seconds` and `reason` come from the newer record, and the `update_check` and `update` objects from the record that carries them, so a later check never erases an update verdict. The `update` object holds the image updater's own state (`pending`, `refused`, `updated` or `rolled_back`) and its `from` and `to` versions, nothing else: the updater's free-text reason is never copied, because it can name a path or a host, and the sentences the oneshot writes join the fixed list of D4. `rolled_back` joins the `status` values. The view code lives in `util/control-update-status.py`, loaded by `util/control-guard.py` from the same credential directory; a unit rendered before it shipped answers `503` until `apply` re-renders it. A `started` update record under three hours old also counts as an update in flight for the `409` of `POST /update` and `POST /update-check` (D2), and for no other route.

### D5. No second check route

`POST /update-check` is the staged route of #700, not an in-process one, so the receiver never makes the request. This ADR adds no route that mutates anything.

## Consequences

- A fleet dashboard polling `GET /update/status` more than 20 times a minute from one address, or by more than 30 named-token requests a minute across the receiver, is refused with `429`; 5 to 10 seconds between polls fits.
- A receiver restart clears the limiter, so a flapping receiver can be called more often than the limits say. The per-verb cooldowns for `restart` and the check are on disk and unaffected.
- A control unit rendered before `control-guard.py` shipped refuses update-scoped routes with `403` until `rigforge.sh apply` re-renders it.
