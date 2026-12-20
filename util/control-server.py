#!/usr/bin/env python3
import fcntl
import hmac
import json
import math
import os
import re
import runpy
import socket
import sys
import threading
import urllib.parse
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
try:
    globals().update({k: v for k, v in runpy.run_path(os.path.join(os.environ.get("CREDENTIALS_DIRECTORY") or os.path.dirname(os.path.abspath(__file__)), "control-guard.py")).items() if not k.startswith("__")})
except OSError:
    print("control-server: control-guard.py was not supplied by this unit; no update scope or failed-auth limit until rigforge.sh apply re-renders it", file=sys.stderr)
    load_update_tokens = load_restart_tokens = lambda _: set()
    load_master_token = lambda _: ""
    authorize = lambda h, s, t, u, sc=None, sd="", rt=(), m="": (403, "Forbidden", "control requires ACCESS_TOKEN") if not t else (401, "Unauthorized", "unauthorized") if not any(hmac.compare_digest((h or "").strip().encode(), ("Bearer " + x).encode()) for x in t) else (403, "Forbidden", "update scope unavailable") if sc in ("update", "update-status", "restart", "release") else None
WRITABLE = {"pools", "DONATION", "autotune", "watchdog", "watchdog_interval_min", "max_temp_c"}

# #257: the control path is a TUNING channel, not a safety-removal one. The REMOTE path may not strip
# a rig's thermal protection — disable the watchdog, or unset / out-of-band max_temp_c. A local
# `rigforge.sh apply` on the box keeps full control (the operator is physically present). Mirrored in
# rigforge.sh's _control_commit (a behavioural drift test pins the two together), so a spool-staged
# change is caught applier-side too.
WATCHDOG_OFF = {"disabled", "false", "off", "none", ""}
TEMP_MIN, TEMP_MAX = 40, 110

CFG_PATH = MASTER_TOKEN = ""


def tor_effective(cfg_path):
    with open(cfg_path) as f:
        tor = json.load(f).get("tor_socks5", "appliance-default" if os.environ.get("RIGFORGE_APPLIANCE") == "1" else None)
    return isinstance(tor, str) and tor != ""


def _ascii_uint(s):
    return isinstance(s, str) and s.isascii() and s.isdigit()


def parse_json_strict(raw):
    def refuse(text):
        raise ValueError("non-finite number %s" % text)
    return json.loads(raw, parse_constant=refuse, parse_float=lambda t: float(t) if math.isfinite(float(t)) else refuse(t))


def donation_tor_reasons(change):
    if "DONATION" not in change or not CFG_PATH:
        return []
    try:
        tor = tor_effective(CFG_PATH)
    except (OSError, ValueError):
        return ["config.json is unreadable, so the rig cannot confirm tor_socks5 posture before a DONATION write — refused"]
    if not tor:
        return []
    d = change["DONATION"]
    if d is None:
        return []
    if isinstance(d, bool) or not (isinstance(d, int) or (isinstance(d, str) and _ascii_uint(d.strip()) and len(d.strip()) <= 3)):
        return ["DONATION must be a whole number 0-100"]
    if int(str(d).strip()) != 0:
        return ["DONATION above 0 is refused while Tor is in effect (tor_socks5 is set, or unset on an appliance rig; a donation pool would dial direct; set DONATION to 0 or set tor_socks5 to null)"]
    return []


def unsafe_reasons(change):
    out = []
    if "watchdog" in change and str(change["watchdog"]).strip().lower() in WATCHDOG_OFF:
        out.append("the watchdog cannot be disabled")
    if "max_temp_c" in change:
        mt = change["max_temp_c"]
        if mt is None or (isinstance(mt, str) and not mt.strip()):
            out.append("max_temp_c cannot be unset (that removes the thermal cutoff)")
        else:
            v = mt if isinstance(mt, int) and not isinstance(mt, bool) else int(mt) if _ascii_uint(mt) and len(mt) <= len(str(TEMP_MAX)) else None
            if v is None or v < TEMP_MIN or v > TEMP_MAX:
                out.append("max_temp_c must be a whole number %d-%d degC" % (TEMP_MIN, TEMP_MAX))
    return out

MAX_BODY = 65536  # a config change is small; cap the body so a large POST can't exhaust memory
MAX_PENDING = 20  # shared apply+upgrade queue cap; bounds durable bytes while the applier is stalled


class SpoolFull(OSError):
    pass
class DurabilityUncertain(OSError):
    def __init__(self, cid, error):
        super().__init__("staged but directory sync failed: %s" % error)
        self.cid = cid
def load_tokens(cfg_path):
    """The master ACCESS_TOKEN plus every named ACCESS_TOKENS entry (#516): one token per consuming
    Pithead stack, so no stack needs another stack's credential. Every entry authenticates the
    writable control path identically (raw match only — no derived read-only bearer here)."""
    if not os.path.exists(cfg_path):
        return set()
    try:
        with open(cfg_path) as f:
            cfg = json.load(f)
    except Exception:
        sys.exit("control-server: %s is unreadable — refusing to start without a known token posture" % cfg_path)
    tokens = {(cfg.get("ACCESS_TOKEN") or "").strip()}
    tokens.update(t.strip() for t in (cfg.get("ACCESS_TOKENS") or {}).values() if isinstance(t, str))
    tokens.discard("")
    return tokens


def load_upgrade_enabled(cfg_path):
    """#308: is the remote-upgrade endpoint on? A SECOND opt-in (control_upgrade) layered on control.
    Fail CLOSED — any doubt (missing/unreadable/unset) means /upgrade stays 403."""
    try:
        with open(cfg_path) as f:
            v = json.load(f).get("control_upgrade")
    except Exception:
        return False
    return str(v).strip().lower() in ("enabled", "true", "on")


def stage_change(spool, body_bytes, prefix="pending", cid=None):
    cid = cid or os.urandom(8).hex()
    os.makedirs(spool, exist_ok=True)
    with open(os.path.join(spool, ".queue.lock"), "a+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        names = os.listdir(spool)
        if sum(n.startswith(".tmp-") or (n.endswith(".json") and n.startswith(("pending-", "upgrade-", "update-", "restart-", "release-"))) for n in names) >= MAX_PENDING:
            raise SpoolFull("control queue is full")
        tmp = os.path.join(spool, ".tmp-" + cid)
        final = os.path.join(spool, prefix + "-" + cid + ".json")
        try:
            with open(tmp, "wb") as f:
                f.write(body_bytes)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, final)
        finally:
            if os.path.exists(tmp):
                try:
                    os.unlink(tmp)
                except OSError as e:
                    print("control spool temporary cleanup failed: %s" % e, file=sys.stderr)
        try:
            dfd = os.open(spool, os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except OSError as e:
            raise DurabilityUncertain(cid, e)
    return cid


def _utcnow():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


PENDING_KEEP = 20  # matches _control_status's cap on kept per-change records in rigforge.sh


def stage_pending(state_dir, cid, extra=None):
    """Record an accepted apply as pending until its root consumer writes a terminal outcome.

    This DynamicUser-owned directory stays separate from root-owned changes/. Lost runs remain
    honestly pending with a growing age, while normal outcomes remove their matching marker.
    """
    pdir = os.path.join(state_dir, "pending")
    os.makedirs(pdir, exist_ok=True)
    if sum(e.name.startswith(".tmp-") for e in os.scandir(pdir)) >= PENDING_KEEP:
        raise OSError("pending marker temporary-file limit reached")
    body = json.dumps({**(extra or {}), "status": "pending", "change_id": cid, "accepted_at": _utcnow()}).encode()
    tmp = os.path.join(pdir, ".tmp-" + cid)
    try:
        with open(tmp, "wb") as f:
            f.write(body)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, os.path.join(pdir, cid + ".json"))
    finally:
        if os.path.exists(tmp):
            try: os.unlink(tmp)
            except OSError as e: print("control pending-marker temporary cleanup failed: %s" % e, file=sys.stderr)
    # Prune to the newest PENDING_KEEP: normally control-apply clears these as it lands terminal
    # outcomes, but a run of crashes/supersessions (see above) would otherwise grow this dir forever.
    try:
        stale = sorted(
            (e for e in os.scandir(pdir) if e.name.endswith(".json") and not e.name.startswith(".")),
            key=lambda e: e.stat().st_mtime, reverse=True,
        )[PENDING_KEEP:]
        for e in stale:
            os.unlink(e.path)
    except OSError:
        pass


def _with_age(body_bytes):
    """Inject a derived `age_seconds` next to a served record's own timestamp (`applied_at` for a
    terminal/started outcome, `accepted_at` for a pending one — #344 items 2 & 3) so a poller, or a
    human reading a days-old record, can tell fresh from stale without its own clock math. Computed
    at SERVE time, never stored: the file on disk keeps just the one timestamp it was written with.
    Additive only, and best-effort — a body without a recognized timestamp (or a parse hiccup) is
    served unchanged rather than risking turning a good response into a 500.
    """
    try:
        obj = json.loads(body_bytes)
        ts = obj.get("applied_at") or obj.get("accepted_at")
        if isinstance(ts, str):
            when = datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
            obj["age_seconds"] = max(0, int((datetime.now(timezone.utc) - when).total_seconds()))
            return json.dumps(obj).encode()
    except Exception:
        pass
    return body_bytes


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle(self):
        self._reaper = threading.Timer(self.timeout, self._drop)
        self._reaper.daemon = True
        self._reaper.start()
        try:
            super().handle()
        except ConnectionError:
            pass
        self._reaper.cancel()

    def _drop(self):
        try:
            self.connection.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def log_message(self, *_):  # quiet by design — a config write must not spill headers to the journal
        pass

    def _send(self, code, reason, obj):
        body = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        self.send_response_only(code, reason)  # no Server/Date banner, same wire discipline as the read API
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def _authed(self, scope=None):
        verdict = authorize(self.headers.get("Authorization"), self.client_address[0], TOKENS, UPDATE_TOKENS, scope, STATE_DIR, RESTART_TOKENS, MASTER_TOKEN)
        if verdict:
            self._send(verdict[0], verdict[1], {"error": verdict[2]})
        return not verdict

    def do_GET(self):
        parts = self.path.split("?", 1)
        if not self._authed("update-status" if parts[0] == "/update/status" else None):
            return
        if parts[0] == "/update/status":
            return self._send(*update_status_response(STATE_DIR, TOKENS))
        if parts[0] != "/status":
            return self._send(404, "Not Found", {"error": "not found"})
        cid = urllib.parse.parse_qs(parts[1]).get("change_id", [""])[0] if len(parts) == 2 else ""
        if cid:
            if not re.fullmatch(r"[0-9a-f]{16}", cid):
                return self._send(400, "Bad Request", {"error": "change_id must be 16 lowercase hex chars"})
            # #344 (item 2): a terminal outcome (written by the root control-apply oneshot) always
            # wins if one exists; state/pending/<cid>.json (written by THIS process at accept time,
            # see stage_pending()) is the fallback for a change still in flight — or one that never
            # got a terminal record at all (crashed / superseded run, deliberately left pending).
            try:
                with open(os.path.join(STATE_DIR, "changes", cid + ".json"), "rb") as f:
                    body = f.read()
            except OSError:
                try:
                    with open(os.path.join(STATE_DIR, "pending", cid + ".json"), "rb") as f:
                        body = f.read()
                except OSError:
                    return self._send(404, "Not Found", {"error": "no recorded outcome for that change_id"})
        else:
            try:
                with open(os.path.join(STATE_DIR, "status.json"), "rb") as f:
                    body = f.read()
            except OSError:
                return self._send(503, "Service Unavailable", {"status": "no change applied yet"})
        self._send(200, "OK", _with_age(body))

    def _read_json_body(self):
        """Shared body reader for /apply and /upgrade: enforce content-type, length cap, and JSON.
        Returns the parsed object, or None after having already sent the error response."""
        ctype = (self.headers.get("Content-Type") or "").split(";", 1)[0].strip()
        if ctype != "application/json":
            self._send(415, "Unsupported Media Type", {"error": "send application/json"})
            return None
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self._send(411, "Length Required", {"error": "Content-Length required"})
            return None
        if length <= 0 or length > MAX_BODY:
            self._send(413, "Payload Too Large", {"error": "body must be 1..%d bytes" % MAX_BODY})
            return None
        try:
            obj = parse_json_strict(self.rfile.read(length))
        except (ValueError, RecursionError):
            self._send(400, "Bad Request", {"error": "body is not valid JSON"})
            return None
        self._reaper.cancel()
        return obj

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        if not self._authed({"/restart": "restart", "/release": "release", "/update": "update", "/update-check": "update"}.get(path)):
            return
        if path == "/update-check": return update_check_handle(self, STATE_DIR, stage_change, lambda cid: stage_pending(STATE_DIR, cid, {"verb": "update-check"}))
        if path == "/restart":
            return self._send(*restart_response(STATE_DIR, stage_change, lambda cid: stage_pending(STATE_DIR, cid, {"verb": "restart"})))
        if path == "/release":
            return self._send(*release_response(STATE_DIR, stage_change, lambda cid: stage_pending(STATE_DIR, cid, {"verb": "release"})))
        if path == "/apply":
            return self._handle_apply()
        if path == "/upgrade":
            return self._handle_upgrade()
        if path == "/update":
            body = self._read_json_body()
            if body is not None:
                self._send(*update_request(STATE_DIR, stage_change, body, CFG_PATH, RUNNING_VERSION))
            return
        return self._send(404, "Not Found", {"error": "not found"})

    def _handle_upgrade(self):
        if not UPGRADE_ENABLED:
            return self._send(403, "Forbidden", {"error": "remote upgrade is disabled on this rig; set control_upgrade: \"enabled\" locally to allow it"})
        body = self._read_json_body()
        if body is None:
            return
        if (not isinstance(body, dict) or set(body) != {"version"} or not isinstance(body["version"], str)
                or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", body["version"])):
            return self._send(400, "Bad Request", {"error": 'body must be exactly {"version": "vX.Y.Z"}'})
        staged = json.dumps({"version": body["version"]}).encode()
        try:
            cid = stage_change(os.path.join(STATE_DIR, "spool"), staged, prefix="upgrade")
        except DurabilityUncertain as e:
            return self._send(202, "Accepted", dict(status="accepted", change_id=e.cid, warning=str(e), note="request is staged; do not retry now; poll GET /status?change_id=%s; if it remains unknown or pending, inspect the rig before resubmitting" % e.cid))
        except SpoolFull:
            return self._send(503, "Service Unavailable", {"error": "control queue is full; retry after pending work is processed"})
        except OSError as e:
            return self._send(500, "Internal Server Error", {"error": "could not stage upgrade: %s" % e})
        self._send(202, "Accepted", dict(status="accepted", change_id=cid,
                                         note="queued; the rig refuses anything that isn't a real, reachable release newer than the one installed (posting the installed version ends 'noop'; it does not independently verify the target is the newest). poll GET /status"))

    def _handle_apply(self):
        change = self._read_json_body()
        if change is None:
            return
        if not isinstance(change, dict) or not change:
            return self._send(400, "Bad Request", {"error": "body must be a non-empty JSON object of config keys"})
        bad = sorted(k for k in change if k not in WRITABLE)
        if bad:
            return self._send(400, "Bad Request", {"error": "keys not writable via the control path: %s" % ", ".join(bad),
                                                    "writable": sorted(WRITABLE)})
        # #257: refuse a change that would strip thermal protection via the remote path, before it is
        # ever staged. Local `rigforge.sh apply` is unaffected — it never reaches this receiver.
        unsafe = unsafe_reasons(change)
        if unsafe:
            return self._send(400, "Bad Request", {"error": "safety-critical change refused via the remote control path: %s; change it locally on the rig with rigforge.sh if intended" % "; ".join(unsafe)})
        tor_unsafe = donation_tor_reasons(change)
        if tor_unsafe:
            return self._send(400, "Bad Request", {"error": "refused via the remote control path: %s; change it locally on the rig with rigforge.sh if intended" % "; ".join(tor_unsafe)})
        staged = json.dumps({k: change[k] for k in change}).encode()
        warning = None
        try:
            cid = stage_change(os.path.join(STATE_DIR, "spool"), staged)
        except DurabilityUncertain as e:
            cid = e.cid
            warning = str(e)
        except SpoolFull:
            return self._send(503, "Service Unavailable", {"error": "control queue is full; retry after pending work is processed"})
        except OSError as e:
            return self._send(500, "Internal Server Error", {"error": "could not stage change: %s" % e})
        # #344 (item 2): record it pending now, not when control-apply eventually gets to it (see
        # stage_pending()) — best-effort: the spool file above is the thing control-apply actually
        # reads, so a pending-marker write failure shouldn't fail an otherwise-accepted change, just
        # cost the poller a 404 instead of "pending" until the terminal outcome lands.
        try:
            stage_pending(STATE_DIR, cid)
        except OSError:
            pass
        response = dict(status="accepted", change_id=cid,
                        note="queued for apply; poll GET /status and GET :%s/2/summary for the effective config" % os.environ.get("RIGFORGE_API_PORT", "8081"))
        if warning:
            response.update(warning=warning, note="request is staged; do not retry now; poll GET /status?change_id=%s; if it remains unknown or pending, inspect the rig before resubmitting" % cid)
        self._send(202, "Accepted", response)

    def _read_only(self):
        self._send(405, "Method Not Allowed", {"error": "method not allowed"})

    do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = _read_only

if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit("usage: control-server.py <bind> <port> <state-dir> <config.json>")
    bind, port, STATE_DIR, cfg = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
    RUNNING_VERSION = os.environ.get("RIGFORGE_VERSION", "")
    CFG_PATH = cfg
    TOKENS = load_tokens(cfg)
    UPDATE_TOKENS, RESTART_TOKENS, MASTER_TOKEN = load_update_tokens(cfg), load_restart_tokens(cfg), load_master_token(cfg)
    UPGRADE_ENABLED = load_upgrade_enabled(cfg)
    os.makedirs(os.path.join(STATE_DIR, "spool"), exist_ok=True)
    Handler.timeout = 10
    if ":" in bind:
        class _V6(HTTPServer):
            address_family = socket.AF_INET6
            def server_bind(self):
                try:
                    self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                except OSError:
                    pass
                HTTPServer.server_bind(self)

        server = _V6((bind, port), Handler)
    else:
        server = HTTPServer((bind, port), Handler)
    address = os.environ.get("NOTIFY_SOCKET")
    if address:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notify:
            notify.connect("\0" + address[1:] if address.startswith("@") else address)
            notify.sendall(b"READY=1")
    server.serve_forever(poll_interval=30)
