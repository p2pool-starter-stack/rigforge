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
PER, GLOBAL, NAMED, WINDOW = 20, 40, 30, 60
assert (guard["REQUEST_LIMIT"], guard["REQUEST_GLOBAL_LIMIT"], guard["REQUEST_NAMED_LIMIT"], guard["REQUEST_WINDOW"]) == (PER, GLOBAL, NAMED, WINDOW)
for i in range(PER):
    assert wait("a", i % 2 == 0, now=100.0 + i / 100) == 0
assert wait("a", True, now=101.0) > 0
assert wait("a", False, now=101.0) > 0
assert wait("b", False, now=101.0) == 0
assert wait("a", True, now=100.0 + WINDOW + 0.5) == 0
reset()
for i in range(PER):
    assert wait("a", True, now=200.0) == 0
assert wait("a", True, now=230.0) == WINDOW - 30 + 1
reset()
admitted = sum(wait("s%d" % (i % 7), i % 3 == 0, now=300.0) == 0 for i in range(GLOBAL * 3))
assert admitted == GLOBAL, admitted
assert wait("fresh", True, now=301.0) > 0 and wait("fresh", False, now=301.0) > 0
assert wait("fresh", True, now=300.0 + WINDOW + 1) == 0
reset()
for i in range(NAMED):
    assert wait("n%d" % i, False, now=400.0) == 0
assert wait("n-new", False, now=400.0) > 0
for i in range(GLOBAL - NAMED):
    assert wait("m%d" % i, True, now=400.0) == 0
assert wait("m-new", True, now=400.0) > 0
assert sum(len(v) for k, v in guard["_REQS"].items() if k.startswith("s:")) == GLOBAL
reset()

auth, state_probe = guard["authorize"], tempfile.mkdtemp()
os.makedirs(os.path.join(state_probe, "spool"))
hdr = "Bearer " + MASTER
T, U = {MASTER, "tok-n", "tok-o"}, {MASTER, "tok-n", "tok-o"}
open(os.path.join(state_probe, "spool", "upgrade-aa.json"), "w").close()
for _ in range(PER * 3):
    assert auth(hdr, "z", T, U, "update", state_probe, (), MASTER)[0] == 409
os.unlink(os.path.join(state_probe, "spool", "upgrade-aa.json"))
assert auth(hdr, "z", T, U, "update", state_probe, (), MASTER) is None
for i in range(PER - 1):
    assert auth(("Bearer tok-n", "Bearer tok-o", hdr)[i % 3], "z", T, U, "update-status", state_probe, (), MASTER) is None
for h in ("Bearer tok-n", "Bearer tok-o", hdr):
    assert auth(h, "z", T, U, "update-status", state_probe, (), MASTER)[0] == 429
assert auth("Bearer tok-p", "z", T | {"tok-p"}, U, "update-status", state_probe, (), MASTER)[0] == 403
reset()
codes = [auth(("Bearer tok-n", "Bearer tok-o")[i % 2], "src%d" % i, T, U, "update-status", state_probe, (), MASTER) for i in range(GLOBAL * 2)]
assert codes.count(None) == NAMED and all(c[0] == 429 for c in codes if c), codes
assert all(auth(hdr, "elsewhere%d" % i, T, U, "update-status", state_probe, (), MASTER) is None for i in range(GLOBAL - NAMED))
assert auth(hdr, "elsewhere-last", T, U, "update-status", state_probe, (), MASTER)[0] == 429
reset()

cfgdir = tempfile.mkdtemp()
cfgp = os.path.join(cfgdir, "c.json")
json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"granted": "tok-g", "twin": "tok-g", "plain": "tok-p", "clone": MASTER},
           "ACCESS_TOKENS_UPDATE": ["granted", "plain"], "ACCESS_TOKENS_RESTART": "granted"}, open(cfgp, "w"))
assert guard["load_update_tokens"](cfgp) == {"tok-p"}
assert guard["load_restart_tokens"](cfgp) == set()
assert guard["load_master_token"](cfgp) == MASTER
json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"granted": "tok-g"}, "ACCESS_TOKENS_UPDATE": False}, open(cfgp, "w"))
assert guard["load_update_tokens"](cfgp) == {MASTER}
json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"a": "tok-a", "b": "tok-b"}, "ACCESS_TOKENS_UPDATE": ["a", 1], "ACCESS_TOKENS_RESTART": [None, "b"]}, open(cfgp, "w"))
assert guard["load_update_tokens"](cfgp) == {MASTER} and guard["load_restart_tokens"](cfgp) == {MASTER}

view = guard["update_status_view"]
NOTE_RF = "RigForge ships inside the OS bundle on an appliance"
hostile = {"status": "applied", "change_id": "0123456789abcdef", "applied_at": "2026-12-18T10:00:00Z",
           "backup": "/var/lib/rigforge-control/backup/x", "source": "control", "changed_keys": ["pools"],
           "reason": "see /var/lib/rigforge-control for tok-secret", "ACCESS_TOKEN": MASTER, "hostname": "rig01.lan",
           "update_check": {"kind": "appliance", "listing_seen_at": "2026-12-18T09:59:00Z", "path": "/data/pithead",
                            "os": {"running": "2.0.3", "available": "2.0.5", "newer": True, "url": "http://h/x"},
                            "rigforge": {"running": "1.20.0", "available": None, "note": NOTE_RF},
                            "note": "the release channel may be stale or frozen"}}
out = view(hostile, secrets=("tok-secret",))
dumped = json.dumps(out)
for leaked in ("/var/lib", "/data", "tok-secret", MASTER, "rig01", "http://", "backup", "hostname", "path", "changed_keys"):
    assert leaked not in dumped, leaked
assert out["status"] == "applied" and out["change_id"] == "0123456789abcdef" and out["reason"] is None
assert out["update_check"]["os"] == {"running": "2.0.3", "available": "2.0.5", "newer": True}
assert out["update_check"]["rigforge"] == {"running": "1.20.0", "available": None, "newer": None, "note": NOTE_RF}
assert out["update_check"]["kind"] == "appliance" and out["update_check"]["listing_seen_at"] == "2026-12-18T09:59:00Z"
assert out["update_check"]["note"] == "the release channel may be stale or frozen"
assert isinstance(out["age_seconds"], int) and out["age_seconds"] >= 0
hexmaster, digits = "0123456789abcdef", "424242"
leak = view({"change_id": hexmaster, "update_check": {"os": {"running": "1." + digits, "available": digits}, "rigforge": {"running": "9.9." + digits}}}, secrets=(hexmaster, digits))
assert hexmaster not in json.dumps(leak) and digits not in json.dumps(leak), leak
assert leak["change_id"] is None and leak["update_check"]["os"]["running"] is None and leak["update_check"]["os"]["available"] is None
known = ["this appliance image carries no pithead updater; nothing was checked",
         "the image updater refused the check (exit 1); its reason is in this rig's journal (journalctl -u rigforge-control-update-check); nothing was changed",
         "the image updater did not finish within 240 seconds; nothing was changed",
         "the image updater's answer could not be read; nothing was changed",
         "the RigForge release listing could not be read; nothing was changed",
         "the RigForge release listing could not be read through tor_socks5 (no direct fallback); nothing was changed",
         "refused: the update check request expired after waiting more than 600 seconds; nothing was requested",
         "throttled: too soon since the last update check; nothing was requested",
         "throttled: the update check cooldown state is unavailable; nothing was requested",
         "the update check ended before recording an outcome (aborted or killed); nothing was changed",
         "could not secure staged update check (processing directory, move, or symlink)"]
for good in known:
    assert view({"reason": good})["reason"] == good, good
for note in ("the release channel may have replayed an older listing", "the release channel may be stale or frozen", "standalone install: update with the git upgrade path"):
    assert view({"update_check": {"note": note}})["update_check"]["note"] == note
for bad in ("could not reach mirror.corp.internal", "dial fe80::1 failed", "could not reach 2001:db8::1; nothing was changed", "rig01 unreachable",
            "the image updater refused the check (exit 1) at rig01; nothing was changed", "the image updater did not finish within 240 seconds; nothing was changed ",
            "THIS APPLIANCE IMAGE CARRIES NO PITHEAD UPDATER; NOTHING WAS CHECKED", "the image updater did not finish within 9999999 seconds; nothing was changed", 7, None, ["x"]):
    assert view({"reason": bad, "update_check": {"note": bad, "rigforge": {"note": bad}}}) == {
        "status": None, "change_id": None, "applied_at": None, "reason": None,
        "update_check": {"kind": None, "listing_seen_at": None, "os": None,
                         "rigforge": {"running": None, "available": None, "newer": None, "note": None}, "note": None}}, bad
assert view({"update_check": {"rigforge": {"note": "the release channel may be stale or frozen"}}})["update_check"]["rigforge"]["note"] is None
for stamp in ("2026-99-99T99:99:99Z", "2026-02-30T00:00:00Z"):
    assert view({"applied_at": stamp})["applied_at"] is None
    assert "age_seconds" not in view({"applied_at": stamp})
junk = view({"status": "bogus", "change_id": "../../x", "applied_at": "yesterday", "reason": "x" * 500,
             "update_check": {"kind": "evil", "os": {"running": "1.2.3; rm", "available": ["2.0.0"]}}})
assert junk["status"] is None and junk["change_id"] is None and junk["applied_at"] is None and junk["reason"] is None
assert "age_seconds" not in junk
assert junk["update_check"]["kind"] is None and junk["update_check"]["os"] == {"running": None, "available": None, "newer": None}
assert view({"update_check": {"rigforge": {"running": "1" * 200}}})["update_check"]["rigforge"]["running"] is None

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
        open(record, "w").write("[" * 60000)
        assert call(base, "/update/status", MASTER)[0] == 500
        open(record, "w").write(json.dumps({"status": "applied"}) + " " * 70000 + "garbage")
        assert call(base, "/update/status", MASTER)[0] == 500
        open(record, "w").write(json.dumps({"status": "applied"}) + " " * 65000)
        assert call(base, "/update/status", MASTER)[0] == 200
        open(record, "w").write('{"status": "applied", "x": NaN}')
        assert call(base, "/update/status", MASTER)[0] == 500
        open(record, "w").write('{"status": "applied", "x": 1e999}')
        assert call(base, "/update/status", MASTER)[0] == 500
        open(record, "w").write(json.dumps({"applied_at": "2026-02-30T00:00:00Z", "status": "applied"}))
        code, body = call(base, "/update/status", MASTER)
        assert code == 200 and json.loads(body)["applied_at"] is None
        os.unlink(record)
        os.symlink(os.path.join(d, "config.json"), record)
        assert call(base, "/update/status", MASTER)[0] == 500
        os.unlink(record)
        os.mkfifo(record)
        assert call(base, "/update/status", MASTER)[0] == 500
        os.unlink(record)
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
        assert codes == [200] * (PER - 1) + [429] * 6, codes
        assert call(base, "/update/status", "tok-g")[0] == 429
        code, body = call(base, "/update/status", MASTER)
        assert code == 429 and "retry in" in json.loads(body)["error"]
        assert call(base, "/update/status", "tok-p")[0] == 403
        assert call(base, "/update/status", "wrong")[0] == 401
        assert call(base, "/status", MASTER)[0] == 503
        assert call(base, "/apply", MASTER, "POST")[0] in (411, 415)
    finally:
        proc.terminate()
        errs.append(proc.communicate(timeout=5)[1].decode())
    assert "tok-g" not in "".join(errs) and MASTER not in "".join(errs)

    hexmaster = "0123456789abcdef"
    cfg3, state3 = os.path.join(d, "shared.json"), os.path.join(d, "state3")
    json.dump({"ACCESS_TOKEN": hexmaster, "ACCESS_TOKENS": {"reader": "tok-r", "granted": "tok-g", "twin": "tok-g", "clone": hexmaster},
               "ACCESS_TOKENS_UPDATE": ["reader", "granted"]}, open(cfg3, "w"))
    os.makedirs(state3)
    with open(os.path.join(state3, "update-check-status.json"), "w") as f:
        json.dump({"status": "applied", "change_id": hexmaster, "applied_at": "2026-12-18T10:00:00Z",
                   "update_check": {"kind": "standalone", "os": None, "rigforge": {"running": "1.20.0", "available": "1.21.0"}}}, f)
    proc, base = start(d, cfg3, state3)
    try:
        ready(base)
        code, body = call(base, "/update/status", "tok-r")
        assert code == 200 and hexmaster not in body.decode() and json.loads(body)["change_id"] is None, body
        assert json.loads(body)["update_check"]["rigforge"]["available"] == "1.21.0"
        assert call(base, "/update/status", "tok-g")[0] == 403
        assert call(base, "/update/status", hexmaster)[0] == 403
        assert call(base, "/status", "tok-g")[0] == 503
    finally:
        proc.terminate()
        err3 = proc.communicate(timeout=5)[1].decode()
    assert "share a value" in err3 and "clone" in err3 and "twin" in err3 and hexmaster not in err3 and "tok-g" not in err3, err3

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
