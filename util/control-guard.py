import hmac
import json
import math
import os
import re
import stat
import sys
import time
from datetime import datetime, timezone

FAIL_LIMIT = 10
FAIL_WINDOW = 60
MAX_SOURCES = 1024
_FAILS = {}
UPDATE_TOKENS = set()
RESTART_TOKENS = set()
RESTART_MIN_INTERVAL = 60
RESTART_STARTED_TTL = 600
REQUEST_LIMIT = 20
REQUEST_GLOBAL_LIMIT = 40
REQUEST_NAMED_LIMIT = 30
REQUEST_WINDOW = 60
UPDATE_SCOPES = ("update", "update-status")
_REQS = {}


def _key(source):
    return source if source in _FAILS or len(_FAILS) < MAX_SOURCES else "*"


def rate_limited(source, now=None):
    now = time.monotonic() if now is None else now
    for k in [k for k, v in _FAILS.items() if v[-1] <= now - FAIL_WINDOW]:
        del _FAILS[k]
    source = _key(source)
    return len([t for t in _FAILS.get(source, ()) if t > now - FAIL_WINDOW]) >= FAIL_LIMIT


def record_failure(source, now=None):
    now = time.monotonic() if now is None else now
    source = _key(source)
    _FAILS.setdefault(source, []).append(now)
    del _FAILS[source][:-FAIL_LIMIT]


def request_wait(source, master=False, now=None):
    now = time.monotonic() if now is None else now
    for k in list(_REQS):
        _REQS[k] = [t for t in _REQS[k] if t > now - REQUEST_WINDOW]
        if not _REQS[k]:
            del _REQS[k]
    keys = [("s:" + source, REQUEST_LIMIT), ("g", REQUEST_GLOBAL_LIMIT)] + ([] if master else [("n", REQUEST_NAMED_LIMIT)])
    waits = [_REQS[k][-limit] + REQUEST_WINDOW - now for k, limit in keys if len(_REQS.get(k, ())) >= limit]
    if waits:
        return int(max(waits)) + 1
    for k, _ in keys:
        _REQS.setdefault(k, []).append(now)
    return 0


def authorize(header, source, tokens, update_tokens, scope=None, state_dir="", restart_tokens=(), master=""):
    if not tokens:
        return 403, "Forbidden", "control requires ACCESS_TOKEN"
    if rate_limited(source):
        return 429, "Too Many Requests", "too many failed authentication attempts; retry later"
    auth = (header or "").strip().encode()
    if not any(hmac.compare_digest(auth, ("Bearer " + t).encode()) for t in tokens):
        record_failure(source)
        print("control auth failed from %s" % source, file=sys.stderr)
        return 401, "Unauthorized", "unauthorized"
    if scope in UPDATE_SCOPES and not any(hmac.compare_digest(auth, ("Bearer " + t).encode()) for t in update_tokens):
        return 403, "Forbidden", "this token is not granted the update scope"
    if scope == "update" and update_in_flight(state_dir):
        return 409, "Conflict", "an update is already in flight"
    if scope in UPDATE_SCOPES:
        wait = request_wait(source, bool(master) and hmac.compare_digest(auth, ("Bearer " + master).encode()))
        if wait:
            return 429, "Too Many Requests", "update requests are rate limited; retry in %d seconds" % wait
    if scope == "release" and not (master and hmac.compare_digest(auth, ("Bearer " + master).encode())):
        return 403, "Forbidden", "release requires the control token (ACCESS_TOKEN)"
    if scope == "release" and release_in_flight(state_dir):
        return 409, "Conflict", RELEASE_BUSY
    if scope == "restart":
        if not any(hmac.compare_digest(auth, ("Bearer " + t).encode()) for t in restart_tokens):
            return 403, "Forbidden", "this token is not granted the restart scope"
        reason = restart_blocker(state_dir)
        if reason:
            return 409, "Conflict", reason
    return None


def _token_config(cfg_path):
    try:
        with open(cfg_path) as f:
            cfg = json.load(f)
    except Exception:
        return None, "", {}
    cfg = cfg if isinstance(cfg, dict) else {}
    named = cfg.get("ACCESS_TOKENS") if isinstance(cfg.get("ACCESS_TOKENS"), dict) else {}
    master = cfg.get("ACCESS_TOKEN") if isinstance(cfg.get("ACCESS_TOKEN"), str) else ""
    return cfg, master.strip(), {n: t.strip() for n, t in named.items() if isinstance(t, str) and t.strip()}


def load_master_token(cfg_path):
    return _token_config(cfg_path)[1]


def load_scoped_tokens(cfg_path, key):
    cfg, master, named = _token_config(cfg_path)
    if cfg is None:
        return set()
    values = [master] + list(named.values())
    shared = {t for t in values if t and values.count(t) > 1}
    if shared:
        print("control: ACCESS_TOKEN and ACCESS_TOKENS entries %s share a value; it holds no %s grant" % (", ".join(sorted(n for n, t in named.items() if t in shared)), key), file=sys.stderr)
    granted = cfg.get(key) if isinstance(cfg.get(key), list) and all(isinstance(n, str) for n in cfg[key]) else []
    out = {master} | {named[n] for n in granted if n in named}
    return out - shared - {""}


def load_update_tokens(cfg_path):
    return load_scoped_tokens(cfg_path, "ACCESS_TOKENS_UPDATE")


def load_restart_tokens(cfg_path):
    return load_scoped_tokens(cfg_path, "ACCESS_TOKENS_RESTART")


RESTART_BUSY = "a restart is already in flight"
RELEASE_BUSY = "a release is in flight"
UPGRADE_BUSY = "an upgrade is in flight"
UPDATE_CHECK_BUSY = "an update check is already in flight"
APPLY_BUSY = "an apply is in flight"
ACTIVE_TTL = 600


def release_in_flight(state_dir):
    try:
        if any(n.startswith("release-") and n.endswith(".json") for n in os.listdir(os.path.join(state_dir, "spool"))):
            return True
    except OSError:
        pass
    try:
        return time.time() - os.stat(os.path.join(state_dir, "active-release")).st_mtime < ACTIVE_TTL
    except OSError:
        return False


def restart_blocker(state_dir):
    try:
        names = os.listdir(os.path.join(state_dir, "spool"))
    except OSError:
        names = []
    for prefix, reason in (("release-", RELEASE_BUSY), ("restart-", RESTART_BUSY), ("upgrade-", UPGRADE_BUSY), ("pending-", APPLY_BUSY)):
        if any(n.startswith(prefix) and n.endswith(".json") for n in names):
            return reason
    for verb, reason in (("release", RELEASE_BUSY), ("restart", RESTART_BUSY), ("upgrade", UPGRADE_BUSY), ("apply", APPLY_BUSY)):
        try:
            if time.time() - os.stat(os.path.join(state_dir, "active-" + verb)).st_mtime < ACTIVE_TTL:
                return reason
        except OSError:
            pass
    if update_in_flight(state_dir):
        try:
            with open(os.path.join(state_dir, "status.json")) as f:
                if json.load(f).get("verb") == "restart":
                    return RESTART_BUSY
        except (OSError, ValueError, AttributeError):
            pass
        return UPGRADE_BUSY
    return None


def restart_rate_limited(state_dir, now=None, prefix="restart"):
    now = time.time() if now is None else now
    try:
        with open(os.path.join(state_dir, prefix + "-last")) as f:
            last = float(f.read().strip())
    except (OSError, ValueError):
        return 0
    wait = min(last + RESTART_MIN_INTERVAL - now, RESTART_MIN_INTERVAL)
    return int(wait) + 1 if wait > 0 else 0


def update_in_flight(state_dir):
    try:
        if any(n.startswith(("upgrade-", "update-")) and not n.startswith("update-check-") and n.endswith(".json") for n in os.listdir(os.path.join(state_dir, "spool"))):
            return True
        path = os.path.join(state_dir, "status.json")
        with open(path) as f:
            st = json.load(f)
        if st.get("verb") == "restart" and time.time() - os.stat(path).st_mtime >= RESTART_STARTED_TTL:
            return False
        return st.get("status") == "started"
    except (OSError, ValueError, AttributeError):
        return False


def restart_response(state_dir, stage, mark=None):
    return staged_response("restart", "restart", b'{"restart":true}', state_dir, stage, mark)


def update_check_response(state_dir, stage, mark=None):
    return staged_response("update check", "update-check", b'{"update_check":true}', state_dir, stage, mark)


def update_check_blocker(state_dir):
    try:
        if any(n.startswith("update-check-") and n.endswith(".json") for n in os.listdir(os.path.join(state_dir, "spool"))):
            return UPDATE_CHECK_BUSY
        if time.time() - os.stat(os.path.join(state_dir, "active-update-check")).st_mtime < ACTIVE_TTL:
            return UPDATE_CHECK_BUSY
    except OSError:
        pass
    return None


def update_check_handle(handler, state_dir, stage, mark):
    if handler.headers.get("Content-Length", "0") != "0":
        body = handler._read_json_body()
        if body is None:
            return
        if body != {}:
            return handler._send(400, "Bad Request", {"error": "body must be empty or {}"})
    busy = update_check_blocker(state_dir)
    if busy:
        return handler._send(409, "Conflict", {"error": busy})
    code, reason, out = update_check_response(state_dir, stage, mark)
    handler._send(code, reason, out)


def staged_response(label, prefix, payload, state_dir, stage, mark=None):
    wait = restart_rate_limited(state_dir, prefix=prefix)
    if wait:
        return 429, "Too Many Requests", {"error": "%s rate limited; retry in %d seconds" % (label, wait), "retry_after": wait}
    cid = os.urandom(8).hex()
    last = os.path.join(state_dir, prefix + "-last")
    try:
        with open(last + ".tmp", "w") as f:
            f.write(repr(time.time()))
        os.replace(last + ".tmp", last)
        if mark:
            mark(cid)
    except OSError as e:
        print("control %s bookkeeping failed: %s" % (label, e), file=sys.stderr)
        return 500, "Internal Server Error", {"error": "could not record the %s before staging it; nothing was staged" % label}
    return stage_response(state_dir, stage, prefix, payload, cid)


def stage_response(state_dir, stage, verb, body, cid):
    warning = None
    try:
        stage(os.path.join(state_dir, "spool"), body, prefix=verb, cid=cid)
    except OSError as e:
        warning = str(e)
        if getattr(e, "cid", None) != cid:
            try:
                os.unlink(os.path.join(state_dir, "pending", cid + ".json"))
            except OSError:
                pass
            if str(e) == "control queue is full":
                return 503, "Service Unavailable", {"error": "control queue is full; retry after pending work is processed"}
            return 500, "Internal Server Error", {"error": "could not stage %s: %s" % (verb, e)}
    out = {"status": "accepted", "change_id": cid, "note": "queued; poll GET /status?change_id=%s" % cid}
    if warning:
        out.update(warning=warning, note="request is staged; do not retry now; poll GET /status?change_id=%s; if it remains unknown or pending, inspect the rig before resubmitting" % cid)
    return 202, "Accepted", out


def release_response(state_dir, stage, mark):
    cid = os.urandom(8).hex()
    try:
        mark(cid)
    except OSError as e:
        print("control release bookkeeping failed: %s" % e, file=sys.stderr)
        return 500, "Internal Server Error", {"error": "could not record the release before staging it; nothing was staged"}
    return stage_response(state_dir, stage, "release", b'{"release":true}', cid)


def _semver(value):
    m = re.fullmatch(r"v?([0-9]{1,6})\.([0-9]{1,6})\.([0-9]{1,6})", value) if isinstance(value, str) else None
    return tuple(int(x) for x in m.groups()) if m else None


def _tor_effective(cfg_path):
    try:
        with open(cfg_path) as f:
            tor = json.load(f).get("tor_socks5", "appliance-default" if os.environ.get("RIGFORGE_APPLIANCE") == "1" else None)
    except (OSError, ValueError):
        return False
    return isinstance(tor, str) and tor != ""


def update_request(state_dir, stage, body, cfg_path, running):
    if not isinstance(body, dict) or not set(body) <= {"tag", "coordinator_version"}:
        return 400, "Bad Request", {"error": 'body must be a JSON object carrying only the optional "tag" and "coordinator_version" fields'}
    tag = body.get("tag")
    if "tag" in body and (not isinstance(tag, str) or not tag.startswith("v") or _semver(tag) is None):
        return 400, "Bad Request", {"error": "tag must be a release tag of the form vX.Y.Z"}
    coord = _semver(body.get("coordinator_version")) if "coordinator_version" in body else None
    if "coordinator_version" in body and coord is None:
        return 400, "Bad Request", {"error": "coordinator_version must be a version of the form X.Y.Z"}
    if not _tor_effective(cfg_path):
        return 403, "Forbidden", {"error": "update is refused on a DIY rig without tor_socks5 set; use the git /upgrade path (\"control_upgrade\": \"enabled\") instead"}
    if tag:
        target = _semver(tag)
        current = _semver(running)
        if current is None:
            return 503, "Service Unavailable", {"error": "running version unknown; refusing to judge the target until the control unit is re-rendered"}
        if target <= current:
            return 400, "Bad Request", {"error": "refused: target %s is not newer than the running version v%s" % (tag, ".".join(str(x) for x in current))}
        if coord is not None and target > coord:
            return 400, "Bad Request", {"error": "refused: target %s is above the coordinator version v%s" % (tag, ".".join(str(x) for x in coord))}
    staged = {}
    if tag:
        staged["tag"] = tag
    if coord is not None:
        staged["coordinator_version"] = ".".join(str(x) for x in coord)
    return stage_response(state_dir, stage, "update", json.dumps(staged).encode(), os.urandom(8).hex())


UPDATE_STATUS_FILE = "update-check-status.json"
_VERSION = re.compile(r"[0-9]{1,6}(\.[0-9]{1,6}){0,3}")
_STAMP = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
_HEX16 = re.compile(r"[0-9a-f]{16}")
_REASONS = re.compile("|".join([
    re.escape("this appliance image carries no pithead updater; nothing was checked"),
    re.escape("the image updater refused the check (exit ") + "[0-9]{1,3}" + re.escape("); its reason is in this rig's journal (journalctl -u rigforge-control-update-check); nothing was changed"),
    re.escape("the image updater did not finish within ") + "[0-9]{1,5}" + re.escape(" seconds; nothing was changed"),
    re.escape("the image updater's answer could not be read; nothing was changed"),
    re.escape("the RigForge release listing could not be read") + "(" + re.escape(" through tor_socks5 (no direct fallback)") + ")?" + re.escape("; nothing was changed"),
    re.escape("refused: the update check request expired after waiting more than 600 seconds; nothing was requested"),
    re.escape("throttled: ") + "(" + re.escape("too soon since the last update check") + "|" + re.escape("the update check cooldown state is unavailable") + ")" + re.escape("; nothing was requested"),
    re.escape("the update check ended before recording an outcome (aborted or killed); nothing was changed"),
    re.escape("could not secure staged update check (processing directory, move, or symlink)"),
]))
_NOTES = ("the release channel may have replayed an older listing", "the release channel may be stale or frozen", "standalone install: update with the git upgrade path")
_RIGFORGE_NOTES = ("RigForge ships inside the OS bundle on an appliance",)


def _known(value, allowed):
    return value if isinstance(value, str) and value in allowed else None


def _reason(value):
    return value if isinstance(value, str) and _REASONS.fullmatch(value) else None


def _scrub(value, secrets):
    if isinstance(value, dict):
        return {k: _scrub(v, secrets) for k, v in value.items()}
    if isinstance(value, str) and any(t and t.lower() in value.lower() for t in secrets):
        return None
    return value


def _version(value):
    return value if isinstance(value, str) and _VERSION.fullmatch(value) else None


def _stamp(value):
    if not isinstance(value, str) or not _STAMP.fullmatch(value):
        return None
    try:
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return None
    return value


def _release(rec):
    rec = rec if isinstance(rec, dict) else {}
    return {"running": _version(rec.get("running")), "available": _version(rec.get("available")), "newer": rec.get("newer") if isinstance(rec.get("newer"), bool) else None}


def update_status_view(rec, secrets=(), now=None):
    out = {"status": rec.get("status") if rec.get("status") in ("started", "applied", "failed", "rejected", "throttled") else None,
           "change_id": rec.get("change_id") if isinstance(rec.get("change_id"), str) and _HEX16.fullmatch(rec["change_id"]) else None,
           "applied_at": _stamp(rec.get("applied_at")), "reason": _reason(rec.get("reason"))}
    when = out["applied_at"]
    if when:
        then = datetime.strptime(when, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
        out["age_seconds"] = max(0, int(((now or datetime.now(timezone.utc)) - then).total_seconds()))
    check = rec.get("update_check")
    if isinstance(check, dict):
        os_rec = check.get("os")
        rf = _release(check.get("rigforge"))
        if isinstance(check.get("rigforge"), dict):
            rf["note"] = _known(check["rigforge"].get("note"), _RIGFORGE_NOTES)
        out["update_check"] = {"kind": check.get("kind") if check.get("kind") in ("appliance", "standalone") else None,
                               "listing_seen_at": _stamp(check.get("listing_seen_at")),
                               "os": _release(os_rec) if isinstance(os_rec, dict) else None,
                               "rigforge": rf, "note": _known(check.get("note"), _NOTES)}
    return _scrub(out, secrets)


def _refuse(text):
    raise ValueError("non-finite number %s" % text)


def update_status_response(state_dir, secrets=()):
    try:
        fd = os.open(os.path.join(state_dir, UPDATE_STATUS_FILE), os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return 503, "Service Unavailable", {"status": "no update check recorded yet"}
    except OSError:
        return 500, "Internal Server Error", {"error": "the update check record could not be read"}
    try:
        raw = os.read(fd, 65537) if stat.S_ISREG(os.fstat(fd).st_mode) else b""
    except OSError:
        raw = b""
    finally:
        os.close(fd)
    try:
        rec = json.loads(raw, parse_constant=_refuse, parse_float=lambda t: float(t) if math.isfinite(float(t)) else _refuse(t)) if len(raw) <= 65536 else None
    except (ValueError, RecursionError):
        rec = None
    if not isinstance(rec, dict):
        return 500, "Internal Server Error", {"error": "the update check record is unreadable"}
    return 200, "OK", update_status_view(rec, secrets)
