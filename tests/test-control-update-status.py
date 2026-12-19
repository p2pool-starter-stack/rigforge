#!/usr/bin/env python3
import hmac
import json
import os
import runpy
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

server = sys.argv[1]
MASTER = "m" * 32
guard = runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(server)), "control-guard.py"))

wait, reset = guard["request_wait"], guard["_REQS"].clear
PER, GLOBAL, WINDOW = guard["REQUEST_LIMIT"], guard["REQUEST_GLOBAL_LIMIT"], guard["REQUEST_WINDOW"]
assert PER < GLOBAL
for i in range(PER):
    assert wait("a", now=100.0 + i / 100) == 0
assert wait("a", now=101.0) > 0
assert wait("b", now=101.0) == 0
assert wait("a", now=100.0 + WINDOW + 0.5) == 0
reset()
for i in range(PER):
    assert wait("a", now=200.0) == 0
retry = wait("a", now=230.0)
assert retry == WINDOW - 30 + 1, retry
reset()
sources = ["s%d" % i for i in range(GLOBAL)]
for s in sources:
    assert wait(s, now=300.0) == 0
assert wait("one-more", now=301.0) > 0
assert wait(sources[0], now=301.0) > 0
assert wait("one-more", now=300.0 + WINDOW + 1) == 0
assert len(guard["_REQS"]) == 1
reset()

view = guard["update_status_view"]
hostile = {"status": "applied", "change_id": "0123456789abcdef", "applied_at": "2026-12-18T10:00:00Z",
           "backup": "/var/lib/rigforge-control/backup/x", "source": "control", "changed_keys": ["pools"],
           "reason": "see /var/lib/rigforge-control for tok-secret", "ACCESS_TOKEN": MASTER, "hostname": "rig01.lan",
           "update_check": {"kind": "appliance", "listing_seen_at": "2026-12-18T09:59:00Z", "path": "/data/pithead",
                            "os": {"running": "2.0.3", "available": "2.0.5", "newer": True, "url": "http://h/x"},
                            "rigforge": {"running": "1.20.0", "available": None, "note": "RigForge ships inside the OS bundle on an appliance"},
                            "note": "the release channel may be stale or frozen"}}
out = view(hostile, secrets=("tok-secret",))
dumped = json.dumps(out)
for leaked in ("/var/lib", "/data", "tok-secret", MASTER, "rig01", "http://", "backup", "hostname", "path", "changed_keys"):
    assert leaked not in dumped, leaked
assert out["status"] == "applied" and out["change_id"] == "0123456789abcdef" and out["reason"] is None
assert out["update_check"]["os"] == {"running": "2.0.3", "available": "2.0.5", "newer": True}
assert out["update_check"]["rigforge"] == {"running": "1.20.0", "available": None, "newer": None, "note": "RigForge ships inside the OS bundle on an appliance"}
assert out["update_check"]["kind"] == "appliance" and out["update_check"]["listing_seen_at"] == "2026-12-18T09:59:00Z"
assert isinstance(out["age_seconds"], int) and out["age_seconds"] >= 0
junk = view({"status": "bogus", "change_id": "../../x", "applied_at": "yesterday", "reason": "x" * 500,
             "update_check": {"kind": "evil", "os": {"running": "1.2.3; rm", "available": ["2.0.0"]}}})
assert junk["status"] is None and junk["change_id"] is None and junk["applied_at"] is None and junk["reason"] is None
assert "age_seconds" not in junk
assert junk["update_check"]["kind"] is None and junk["update_check"]["os"] == {"running": None, "available": None, "newer": None}
fixed = view({"status": "failed", "reason": "the release channel could not be reached; nothing was changed"})
assert fixed["reason"] == "the release channel could not be reached; nothing was changed" and "update_check" not in fixed

derived = hmac.new(MASTER.encode(), b"rigforge:api-read:v1", "sha256").hexdigest()


def start(d, cfg, state):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    proc = subprocess.Popen([sys.executable, server, "127.0.0.1", str(port), state, cfg], stderr=subprocess.PIPE)
    return proc, "http://127.0.0.1:%d" % port


def call(base, path, token, method="GET"):
    req = urllib.request.Request(base + path, method=method)
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        r = urllib.request.urlopen(req, timeout=5)
        return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except urllib.error.URLError:
        return None, None


def ready(base):
    for _ in range(50):
        if call(base, "/status", MASTER)[0] is not None:
            return
        time.sleep(0.1)
    raise AssertionError("receiver did not start")


with tempfile.TemporaryDirectory() as d:
    cfg = os.path.join(d, "config.json")
    state = os.path.join(d, "state")
    json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"granted": "tok-g", "plain": "tok-p"},
               "ACCESS_TOKENS_UPDATE": ["granted", "ghost"]}, open(cfg, "w"))
    record = os.path.join(state, "update-check-status.json")
    proc, base = start(d, cfg, state)
    errs = []
    try:
        ready(base)
        assert call(base, "/update/status", MASTER)[0] == 503
        assert json.loads(call(base, "/update/status", MASTER)[1]) == {"status": "no update check recorded yet"}
        assert call(base, "/update/status", None)[0] == 401
        assert call(base, "/update/status", "wrong")[0] == 401
        assert call(base, "/update/status", derived)[0] == 401
        assert call(base, "/update/status", "tok-p")[0] == 403
        assert call(base, "/update/status", "tok-g")[0] == 503
        assert call(base, "/update/status", MASTER, "POST")[0] == 404
        assert call(base, "/status", "tok-p")[0] == 503
        assert call(base, "/update/status/extra", MASTER)[0] == 404

        with open(record, "w") as f:
            json.dump(hostile, f)
        code, body = call(base, "/update/status", "tok-g")
        assert code == 200
        text = body.decode()
        for leaked in ("/var/lib", "/data/pithead", "tok-secret", MASTER, "tok-g", "tok-p", "rig01", "backup", "hostname"):
            assert leaked not in text, leaked
        got = json.loads(text)
        assert got["status"] == "applied" and got["update_check"]["os"]["available"] == "2.0.5"

        open(record, "w").write("{not json")
        assert call(base, "/update/status", MASTER)[0] == 500
        open(record, "w").write("[1]")
        assert call(base, "/update/status", MASTER)[0] == 500
        with open(record, "w") as f:
            json.dump({"status": "failed", "change_id": "fedcba9876543210", "applied_at": "2026-12-18T10:00:00Z",
                       "reason": "the image updater refused the check (exit 1); nothing was changed"}, f)
        code, body = call(base, "/update/status", MASTER)
        assert code == 200 and json.loads(body)["status"] == "failed"
    finally:
        proc.terminate()
        errs.append(proc.communicate(timeout=5)[1].decode())

    proc, base = start(d, cfg, state)
    try:
        ready(base)
        code, body = call(base, "/update/status", MASTER)
        assert code == 200 and json.loads(body)["change_id"] == "fedcba9876543210"
        assert call(base, "/update/status", "tok-p")[0] == 403
        codes = [call(base, "/update/status", MASTER)[0] for _ in range(PER + 5)]
        assert codes[:PER - 2] == [200] * (PER - 2), codes
        assert codes[-1] == 429 and codes.count(429) >= 5, codes
        code, body = call(base, "/update/status", "tok-g")
        assert code == 429 and "retry in" in json.loads(body)["error"]
        assert call(base, "/update/status", "tok-p")[0] == 403
        assert call(base, "/update/status", "wrong")[0] == 401
        assert call(base, "/status", MASTER)[0] == 503
        assert call(base, "/apply", MASTER, "POST")[0] in (411, 415)
    finally:
        proc.terminate()
        errs.append(proc.communicate(timeout=5)[1].decode())
    assert "tok-g" not in "".join(errs) and MASTER not in "".join(errs)

    legacy = os.path.join(d, "creds")
    os.makedirs(legacy)
    shutil.copy(server, os.path.join(legacy, "server"))
    json.dump({"ACCESS_TOKEN": MASTER}, open(os.path.join(legacy, "config"), "w"))
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    old = subprocess.Popen([sys.executable, os.path.join(legacy, "server"), "127.0.0.1", str(port), os.path.join(d, "ls"), os.path.join(legacy, "config")],
                           env=dict(os.environ, CREDENTIALS_DIRECTORY=legacy), stderr=subprocess.PIPE)
    try:
        ready("http://127.0.0.1:%d" % port)
        assert call("http://127.0.0.1:%d" % port, "/update/status", MASTER)[0] == 403
        assert call("http://127.0.0.1:%d" % port, "/update/status", "wrong")[0] == 401
    finally:
        old.terminate()
        old.communicate(timeout=5)
