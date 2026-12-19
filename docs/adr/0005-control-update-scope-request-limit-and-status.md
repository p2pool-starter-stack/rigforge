# ADR 0005: Update scope, request limit and status route on the control receiver

- **Status:** Accepted (owner ruling on #955, 2026-12-19). Extends [ADR 0001](0001-writable-worker-config-control-path.md) and [ADR 0002](0002-remote-worker-upgrade.md); the staged check route is #700.
- **Date:** 2026-12-19
- **Deciders:** RigForge maintainer.

## Context

The control receiver (`util/control-server.py`, `:8082`) authenticates every named `ACCESS_TOKENS` entry like the master `ACCESS_TOKEN`. Remote update routes need a narrower grant, a bound on how often they can be called, and a way to read the outcome of an update check. The receiver is unprivileged and must never reach the network itself, so a check is staged for a root oneshot, as `/apply`, `/upgrade` and `/restart` are.

## Decision

### D1. The update scope is a list of token names

A named token holds the update scope only when its name is listed in `ACCESS_TOKENS_UPDATE`, a JSON array of strings validated by `rigforge.sh` and read once at receiver start. The master `ACCESS_TOKEN` always holds it. There is no second key and no per-route key. The receiver matches raw tokens only, so the derived read bearer is never accepted on `:8082`.

### D2. The status code matrix

For an update-scoped route: no, wrong or derived read token is `401`; a valid token without the scope is `403`; a request that would start an update while one is staged or running is `409`; a request over a limit is `429`. After the failed-authentication limit (D3), which answers `429` first, the checks run in that order. `GET /update/status` starts nothing, so it has no `409`.

### D3. Request limits, in memory, per source and per token

Update-scoped requests that pass the checks above are limited to 20 per source address for each token and 40 per token across all source addresses, over a sliding 60 seconds (`REQUEST_LIMIT`, `REQUEST_GLOBAL_LIMIT`, `REQUEST_WINDOW` in `util/control-guard.py`). The per-token cap exists so that a spread of source addresses cannot bypass the per-source one. It is keyed on the token, not shared by all callers, and the per-source count is kept per token as well, so one granted named token cannot lock the master token out from any address; the state stays bounded by 80 timestamps per configured token. A refused request, including one refused with `409`, is not counted. The state is process memory and starts empty on every receiver start. This sits beside the failed-authentication limit (10 per 60 seconds per source) and the per-verb cooldowns, and replaces neither.

### D4. `GET /update/status` serves a projection of a state file

The root oneshot that performs a check (#700) writes `update-check-status.json` in the receiver's state directory. The route reads it on every call, so the answer survives a reboot and costs the rig no network request and no timer. It never forwards the file: it opens it without following a symlink or blocking on a pipe, refuses anything that is not a regular file, rebuilds a fixed set of fields, nulls any value that is not in the expected shape, and passes the two free-text fields only when they are plain text of at most 240 characters with no path, dotted name other than a `v`-prefixed version, `:` followed directly by a hexadecimal digit (addresses and ports), long hexadecimal string or configured token. No file, or no record yet, is `503`; an unreadable record is `500`.

### D5. No second check route

`POST /update-check` is the staged route of #700, not an in-process one, so the receiver never makes the request. This ADR adds no route that mutates anything.

## Consequences

- A fleet dashboard polling `GET /update/status` more than 20 times a minute from one address, or 40 with one token, is refused with `429`; 5 to 10 seconds between polls fits.
- A receiver restart clears the limiter, so a flapping receiver can be called more often than the limits say. The per-verb cooldowns for `restart` and the check are on disk and unaffected.
- A control unit rendered before `control-guard.py` shipped refuses update-scoped routes with `403` until `rigforge.sh apply` re-renders it.
