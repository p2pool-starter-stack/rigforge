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


def authorize(header, source, tokens, update_tokens, scope=None, state_dir=""):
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
    return None


def load_update_tokens(cfg_path):
    try:
        with open(cfg_path) as f:
            cfg = json.load(f)
    except Exception:
        return set()
    named = cfg.get("ACCESS_TOKENS") if isinstance(cfg.get("ACCESS_TOKENS"), dict) else {}
    granted = cfg.get("ACCESS_TOKENS_UPDATE") if isinstance(cfg.get("ACCESS_TOKENS_UPDATE"), list) else []
    out = {(cfg.get("ACCESS_TOKEN") or "").strip()}
    out.update(named[n].strip() for n in granted if isinstance(n, str) and isinstance(named.get(n), str))
    out.discard("")
    return out


def update_in_flight(state_dir):
    try:
        if any(n.startswith("upgrade-") and n.endswith(".json") for n in os.listdir(os.path.join(state_dir, "spool"))):
            return True
        with open(os.path.join(state_dir, "status.json")) as f:
            return json.load(f).get("status") == "started"
    except (OSError, ValueError, AttributeError):
        return False
