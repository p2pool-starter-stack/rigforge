#!/usr/bin/env python3
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

server = sys.argv[1]
MASTER = "m" * 32

with tempfile.TemporaryDirectory() as d:
    cfg = os.path.join(d, "config.json")
    state = os.path.join(d, "state")
    spool = os.path.join(state, "spool")
    json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"granted": "tok-g", "plain": "tok-p", "upd": "tok-u"},
               "ACCESS_TOKENS_RESTART": ["granted", "ghost"], "ACCESS_TOKENS_UPDATE": ["upd"]}, open(cfg, "w"))
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    proc = subprocess.Popen([sys.executable, server, "127.0.0.1", str(port), state, cfg], stderr=subprocess.PIPE)
    base = "http://127.0.0.1:%d" % port

    def call(path, token, method="POST", body=None):
        req = urllib.request.Request(base + path, method=method, data=body)
        if body is not None:
            req.add_header("Content-Type", "application/json")
        if token:
            req.add_header("Authorization", "Bearer " + token)
        try:
            r = urllib.request.urlopen(req, timeout=5)
            return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read())
        except urllib.error.URLError:
            return None, None

    def staged(prefix):
        return [n for n in os.listdir(spool) if n.startswith(prefix)]

    def reset():
        for n in os.listdir(spool):
            os.unlink(os.path.join(spool, n))
        last = os.path.join(state, "restart-last")
        if os.path.exists(last):
            os.unlink(last)
        status = os.path.join(state, "status.json")
        if os.path.exists(status):
            os.unlink(status)

    try:
        for _ in range(50):
            if call("/status", MASTER, "GET")[0] is not None:
                break
            time.sleep(0.1)

        code, body = call("/restart", MASTER)
        assert code == 202 and body["status"] == "accepted" and len(body["change_id"]) == 16, (code, body)
        body_cid = body["change_id"]
        assert len(staged("restart-")) == 1
        assert json.load(open(os.path.join(spool, staged("restart-")[0]))) == {"restart": True}
        assert os.path.exists(os.path.join(state, "restart-last"))

        code, body = call("/restart", MASTER)
        assert code == 409 and body["error"] == "a restart is already in flight", (code, body)
        assert len(staged("restart-")) == 1
        marker = os.path.join(state, "pending", body_cid + ".json")
        assert json.load(open(marker))["status"] == "pending" and json.load(open(marker))["verb"] == "restart"
        assert call("/status?change_id=" + body_cid, MASTER, "GET")[1]["status"] == "pending"
        for n in staged("restart-"):
            os.unlink(os.path.join(spool, n))
        code, body = call("/restart", MASTER)
        assert code == 429 and body["retry_after"] > 0 and "rate limited" in body["error"], (code, body)
        assert not staged("restart-")
        reset()
        open(os.path.join(state, "restart-last"), "w").write(repr(time.time() + 86400))
        code, body = call("/restart", MASTER)
        assert code == 429 and 0 < body["retry_after"] <= 61, (code, body)
        reset()

        assert call("/restart", "tok-g")[0] == 202
        reset()
        assert call("/restart", "tok-p")[0] == 403
        assert call("/restart", "tok-u")[0] == 403
        assert call("/restart", None)[0] == 401
        assert call("/restart", "wrong")[0] == 401
        assert not staged("restart-")

        open(os.path.join(spool, "pending-aa.json"), "w").write("{}")
        code, body = call("/restart", MASTER)
        assert code == 409 and body["error"] == "an apply is in flight", (code, body)
        reset()
        os.makedirs(os.path.join(state, "pending"), exist_ok=True)
        marker = os.path.join(state, "pending", "0123456789abcdef.json")
        open(marker, "w").write(json.dumps({"status": "pending", "change_id": "0123456789abcdef"}))
        code, body = call("/restart", MASTER)
        assert code == 202, ("a superseded or finished apply's pending marker is history, not work in flight", code, body)
        reset()
        os.unlink(marker)
        old = time.time() - 3600
        for verb, reason in (("apply", "an apply is in flight"), ("upgrade", "an upgrade is in flight"), ("restart", "a restart is already in flight")):
            active = os.path.join(state, "active-" + verb)
            open(active, "w").write("1")
            code, body = call("/restart", MASTER)
            assert code == 409 and body["error"] == reason, (verb, code, body)
            os.utime(active, (old, old))
            assert call("/restart", MASTER)[0] == 202, ("a stale active marker from a killed consumer must not block", verb)
            reset()
            os.unlink(active)
        json.dump({"status": "applied", "verb": "restart"}, open(os.path.join(state, "status.json"), "w"))
        open(os.path.join(spool, "upgrade-cc.json"), "w").write("{}")
        code, body = call("/restart", MASTER)
        assert code == 409 and body["error"] == "an upgrade is in flight", ("the reason comes from the blocking operation", code, body)
        reset()
        last = os.path.join(state, "restart-last")
        os.makedirs(last)
        code, body = call("/restart", MASTER)
        assert code == 500 and not staged("restart-"), ("a cooldown that cannot be recorded refuses the restart", code, body)
        os.rmdir(last)
        for n in os.listdir(state):
            if n.startswith("restart-last."):
                os.unlink(os.path.join(state, n))
        reset()
        os.rename(os.path.join(state, "pending"), os.path.join(state, "pending.d"))
        open(os.path.join(state, "pending"), "w").write("")
        code, body = call("/restart", MASTER)
        assert code == 500 and not staged("restart-"), ("a pending record that cannot be written refuses the restart", code, body)
        os.unlink(os.path.join(state, "pending"))
        os.rename(os.path.join(state, "pending.d"), os.path.join(state, "pending"))
        reset()
        open(os.path.join(spool, "upgrade-bb.json"), "w").write("{}")
        code, body = call("/restart", MASTER)
        assert code == 409 and body["error"] == "an upgrade is in flight", (code, body)
        reset()
        json.dump({"status": "started"}, open(os.path.join(state, "status.json"), "w"))
        code, body = call("/restart", MASTER)
        assert code == 409 and body["error"] == "an upgrade is in flight", (code, body)
        json.dump({"status": "started", "verb": "restart"}, open(os.path.join(state, "status.json"), "w"))
        code, body = call("/restart", MASTER)
        assert code == 409 and body["error"] == "a restart is already in flight", (code, body)
        old = time.time() - 3600
        os.utime(os.path.join(state, "status.json"), (old, old))
        code, body = call("/restart", MASTER)
        assert code == 202, ("a stale started restart record must not block forever", code, body)
        reset()
        json.dump({"status": "started"}, open(os.path.join(state, "status.json"), "w"))
        os.utime(os.path.join(state, "status.json"), (old, old))
        code, body = call("/restart", MASTER)
        assert code == 409 and body["error"] == "an upgrade is in flight", (code, body)
        json.dump({"status": "applied"}, open(os.path.join(state, "status.json"), "w"))
        assert call("/restart", MASTER)[0] == 202
        reset()

        for tok in (MASTER, "tok-p", "tok-g"):
            code, body = call("/apply", tok, body=json.dumps({"DONATION": 0}).encode())
            assert code == 202 and body["status"] == "accepted", (tok, code, body)
            reset()
        assert call("/apply", "tok-p", body=b'{"nope": 1}')[0] == 400
        assert call("/apply", None, body=b'{"DONATION": 0}')[0] == 401
        assert call("/nowhere", MASTER)[0] == 404
        assert call("/status", "tok-p", "GET")[0] in (200, 503)
        assert call("/restart", MASTER, "GET")[0] == 404
    finally:
        proc.terminate()
        err = proc.communicate(timeout=5)[1].decode()
    assert "tok-" not in err and MASTER not in err
