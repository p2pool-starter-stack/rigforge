import hmac
import json
import os
import re
import runpy
import sys
import time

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
    if scope == "update" and (update_in_flight(state_dir) or update_apply_started(state_dir)):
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
UPDATE_STARTED_TTL = 10800
UPDATE_APPLY_FILE = "update-status.json"


def _active(state_dir, verb):
    try:
        return time.time() - os.stat(os.path.join(state_dir, "active-" + verb)).st_mtime < ACTIVE_TTL
    except OSError:
        return False


def release_in_flight(state_dir):
    try:
        if any(n.startswith("release-") and n.endswith(".json") for n in os.listdir(os.path.join(state_dir, "spool"))):
            return True
    except OSError:
        pass
    return _active(state_dir, "release")


def restart_blocker(state_dir):
    try:
        names = os.listdir(os.path.join(state_dir, "spool"))
    except OSError:
        names = []
    for prefix, reason in (("release-", RELEASE_BUSY), ("restart-", RESTART_BUSY), ("upgrade-", UPGRADE_BUSY), ("pending-", APPLY_BUSY)):
        if any(n.startswith(prefix) and n.endswith(".json") for n in names):
            return reason
    for verb, reason in (("release", RELEASE_BUSY), ("restart", RESTART_BUSY), ("upgrade", UPGRADE_BUSY), ("update", UPGRADE_BUSY), ("apply", APPLY_BUSY)):
        if _active(state_dir, verb):
            return reason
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


def update_apply_started(state_dir):
    path = os.path.join(state_dir, UPDATE_APPLY_FILE)
    try:
        with open(path) as f:
            return json.load(f).get("status") == "started" and time.time() - os.stat(path).st_mtime < UPDATE_STARTED_TTL
    except (OSError, ValueError, AttributeError):
        return False


def update_in_flight(state_dir):
    try:
        if any(n.startswith(("upgrade-", "update-")) and not n.startswith("update-check-") and n.endswith(".json") for n in os.listdir(os.path.join(state_dir, "spool"))):
            return True
    except OSError:
        pass
    if _active(state_dir, "upgrade") or _active(state_dir, "update"):
        return True
    path = os.path.join(state_dir, "status.json")
    try:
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
    except OSError:
        pass
    return UPDATE_CHECK_BUSY if _active(state_dir, "update-check") else None


def update_check_handle(handler, state_dir, stage, mark):
    if handler.headers.get("Content-Length", "0") != "0" or "Transfer-Encoding" in handler.headers:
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
    busy = update_check_blocker(state_dir)
    if busy:
        return 409, "Conflict", {"error": busy}
    return stage_response(state_dir, stage, "update", json.dumps(staged).encode(), os.urandom(8).hex())

try:
    globals().update({k: v for k, v in runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), "control-update-status.py"), init_globals={"UPDATE_APPLY_FILE": UPDATE_APPLY_FILE}).items() if not k.startswith("__")})
except OSError:
    update_status_response = lambda state_dir, secrets=(): (503, "Service Unavailable", {"error": "update status is unavailable until rigforge.sh apply re-renders the control unit"})
