#!/usr/bin/env python3
import json
import os
import runpy
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

server = sys.argv[1]
api = runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(server)), "api-server.py"))
MASTER = "m" * 32
NAMED = "n" * 32

with tempfile.TemporaryDirectory() as d:
    cfg = os.path.join(d, "config.json")
    state = os.path.join(d, "state")
    spool = os.path.join(state, "spool")
    json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"granted": NAMED}, "ACCESS_TOKENS_RESTART": ["granted"],
               "ACCESS_TOKENS_UPDATE": ["granted"]}, open(cfg, "w"))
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

    def staged():
        return [n for n in os.listdir(spool) if n.startswith("release-")]

    try:
        for _ in range(50):
            try:
                call("/status", MASTER, "GET")
                break
            except urllib.error.URLError:
                time.sleep(0.1)

        derived = api["derive_read_token"](MASTER)
        for who, token, want in (("derived read token", derived, 401), ("named token", NAMED, 403), ("no token", None, 401), ("wrong token", "x" * 32, 401)):
            code, _ = call("/release", token)
            assert code == want, (who, code)
            assert not staged(), who
        assert call("/release", MASTER, "GET")[0] == 404

        code, body = call("/release", MASTER)
        assert code == 202 and body["status"] == "accepted" and len(body["change_id"]) == 16, (code, body)
        cid = body["change_id"]
        assert len(staged()) == 1
        assert json.load(open(os.path.join(spool, staged()[0]))) == {"release": True}
        marker = json.load(open(os.path.join(state, "pending", cid + ".json")))
        assert marker["status"] == "pending" and marker["verb"] == "release", marker
        assert call("/status?change_id=" + cid, MASTER, "GET")[1]["status"] == "pending"

        code, body = call("/restart", NAMED)
        assert code == 409 and body["error"] == "a release is in flight", (code, body)
        code, body = call("/release", MASTER)
        assert code == 409 and body["error"] == "a release is in flight" and len(staged()) == 1, (code, body)
        for n in staged():
            os.unlink(os.path.join(spool, n))
        open(os.path.join(state, "active-release"), "w").write("1")
        code, body = call("/restart", NAMED)
        assert code == 409 and body["error"] == "a release is in flight", (code, body)
        code, body = call("/release", MASTER)
        assert code == 409 and not staged(), (code, body)
        old = time.time() - 3600
        os.utime(os.path.join(state, "active-release"), (old, old))
        code, body = call("/release", MASTER)
        assert code == 202, ("a stale active-release marker from a killed oneshot must not block", code, body)
        for n in staged():
            os.unlink(os.path.join(spool, n))
        os.unlink(os.path.join(state, "active-release"))
    finally:
        proc.terminate()
        proc.wait()

    new = "f" * 64
    json.dump({"ACCESS_TOKEN": new, "ACCESS_TOKENS": {"granted": NAMED}}, open(cfg, "w"))
    tokens = api["load_tokens"](cfg)
    read_tokens = {api["derive_read_token"](t) for t in tokens}
    assert MASTER not in tokens and derived not in read_tokens and derived not in tokens
    assert new in tokens and NAMED in tokens and api["derive_read_token"](new) in read_tokens

    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    base = "http://127.0.0.1:%d" % port
    proc = subprocess.Popen([sys.executable, server, "127.0.0.1", str(port), state, cfg], stderr=subprocess.PIPE)
    try:
        for _ in range(50):
            try:
                call("/status", new, "GET")
                break
            except urllib.error.URLError:
                time.sleep(0.1)
        assert call("/status", MASTER, "GET")[0] == 401
        assert call("/status", derived, "GET")[0] == 401
        assert call("/release", MASTER)[0] == 401
        assert call("/status", NAMED, "GET")[0] in (200, 503)
        assert call("/release", NAMED)[0] == 403
        assert call("/release", new)[0] == 202
    finally:
        proc.terminate()
        proc.wait()
print("ok")
