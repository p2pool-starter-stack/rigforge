import hmac
import json
import os
import sys
import time

FAIL_LIMIT = 10
FAIL_WINDOW = 60
MAX_SOURCES = 1024
_FAILS = {}
UPDATE_TOKENS = set()
RESTART_TOKENS = set()
RELEASE_TOKENS = set()
RESTART_MIN_INTERVAL = 60
RESTART_STARTED_TTL = 600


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


def authorize(header, source, tokens, update_tokens, scope=None, state_dir="", restart_tokens=(), release_tokens=()):
    if not tokens:
        return 403, "Forbidden", "control requires ACCESS_TOKEN"
    if rate_limited(source):
        return 429, "Too Many Requests", "too many failed authentication attempts; retry later"
    auth = (header or "").strip().encode()
    if not any(hmac.compare_digest(auth, ("Bearer " + t).encode()) for t in tokens):
        record_failure(source)
        print("control auth failed from %s" % source, file=sys.stderr)
        return 401, "Unauthorized", "unauthorized"
    if scope == "update" and not any(hmac.compare_digest(auth, ("Bearer " + t).encode()) for t in update_tokens):
        return 403, "Forbidden", "this token is not granted the update scope"
    if scope == "update" and update_in_flight(state_dir):
        return 409, "Conflict", "an update is already in flight"
    if scope == "release" and not any(hmac.compare_digest(auth, ("Bearer " + t).encode()) for t in release_tokens):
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


def load_scoped_tokens(cfg_path, key):
    try:
        with open(cfg_path) as f:
            cfg = json.load(f)
    except Exception:
        return set()
    named = cfg.get("ACCESS_TOKENS") if isinstance(cfg.get("ACCESS_TOKENS"), dict) else {}
    granted = cfg.get(key) if isinstance(cfg.get(key), list) else []
    out = {(cfg.get("ACCESS_TOKEN") or "").strip()}
    out.update(named[n].strip() for n in granted if isinstance(n, str) and isinstance(named.get(n), str))
    out.discard("")
    return out


def load_master_tokens(cfg_path):
    try:
        with open(cfg_path) as f:
            cfg = json.load(f)
    except Exception:
        return set()
    token = cfg.get("ACCESS_TOKEN")
    return {token.strip()} - {""} if isinstance(token, str) else set()


def load_update_tokens(cfg_path):
    return load_scoped_tokens(cfg_path, "ACCESS_TOKENS_UPDATE")


def load_restart_tokens(cfg_path):
    return load_scoped_tokens(cfg_path, "ACCESS_TOKENS_RESTART")


RESTART_BUSY = "a restart is already in flight"
RELEASE_BUSY = "a release is in flight"
UPGRADE_BUSY = "an upgrade is in flight"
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


def restart_rate_limited(state_dir, now=None):
    now = time.time() if now is None else now
    try:
        with open(os.path.join(state_dir, "restart-last")) as f:
            last = float(f.read().strip())
    except (OSError, ValueError):
        return 0
    wait = min(last + RESTART_MIN_INTERVAL - now, RESTART_MIN_INTERVAL)
    return int(wait) + 1 if wait > 0 else 0


def update_in_flight(state_dir):
    try:
        if any(n.startswith("upgrade-") and n.endswith(".json") for n in os.listdir(os.path.join(state_dir, "spool"))):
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
    wait = restart_rate_limited(state_dir)
    if wait:
        return 429, "Too Many Requests", {"error": "restart rate limited; retry in %d seconds" % wait, "retry_after": wait}
    cid = os.urandom(8).hex()
    last = os.path.join(state_dir, "restart-last")
    try:
        with open(last + ".tmp", "w") as f:
            f.write(repr(time.time()))
        os.replace(last + ".tmp", last)
        if mark:
            mark(cid)
    except OSError as e:
        print("control restart bookkeeping failed: %s" % e, file=sys.stderr)
        return 500, "Internal Server Error", {"error": "could not record the restart before staging it; nothing was staged"}
    return stage_response(state_dir, stage, "restart", b'{"restart":true}', cid)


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
