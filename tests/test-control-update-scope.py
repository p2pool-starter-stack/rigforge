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
mod = runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(server)), "control-guard.py"))
mod["hmac"] = __import__("hmac")

with tempfile.TemporaryDirectory() as d:
    cfg = os.path.join(d, "config.json")
    state = os.path.join(d, "state")
    json.dump({"ACCESS_TOKEN": "master", "ACCESS_TOKENS": {"granted": "tok-g", "plain": "tok-p"},
               "ACCESS_TOKENS_UPDATE": ["granted", "ghost"]}, open(cfg, "w"))
    assert mod["load_update_tokens"](cfg) == {"master", "tok-g"}
    json.dump({"ACCESS_TOKEN": "master", "ACCESS_TOKENS": {"plain": "tok-p"}}, open(cfg, "w"))
    assert mod["load_update_tokens"](cfg) == {"master"}
    assert mod["load_update_tokens"](os.path.join(d, "missing.json")) == set()

    os.makedirs(os.path.join(state, "spool"))
    assert not mod["update_in_flight"](state)
    open(os.path.join(state, "spool", "upgrade-aa.json"), "w").close()
    assert mod["update_in_flight"](state)
    os.unlink(os.path.join(state, "spool", "upgrade-aa.json"))
    json.dump({"status": "started"}, open(os.path.join(state, "status.json"), "w"))
    assert mod["update_in_flight"](state)
    json.dump({"status": "applied"}, open(os.path.join(state, "status.json"), "w"))
    assert not mod["update_in_flight"](state)

    limited, fail = mod["rate_limited"], mod["record_failure"]
    for i in range(mod["FAIL_LIMIT"]):
        assert not limited("a", now=100.0 + i)
        fail("a", now=100.0 + i)
    assert limited("a", now=110.0)
    assert not limited("b", now=110.0)
    assert not limited("a", now=100.0 + mod["FAIL_WINDOW"] + mod["FAIL_LIMIT"])
    assert "a" not in mod["_FAILS"]
    for i in range(mod["MAX_SOURCES"] + 50):
        fail("s%d" % i, now=500.0)
    assert len(mod["_FAILS"]) <= mod["MAX_SOURCES"] + 1
    for _ in range(mod["FAIL_LIMIT"]):
        fail("overflow-new", now=500.0)
    assert limited("overflow-new", now=500.0)
    assert not limited("overflow-new", now=500.0 + mod["FAIL_WINDOW"] + 1)

    ensure = """
import runpy, sys
m = runpy.run_path(sys.argv[1], run_name="not_main")
m.update(runpy.run_path(sys.argv[1].replace("control-server.py", "control-guard.py")))
H = m["Handler"]
def update(self):
    if self._authed("update"):
        self._send(200, "OK", {"ok": True})
H.do_PUT = update
g = H._authed.__globals__
g.update(m)
g["STATE_DIR"], g["TOKENS"], g["UPDATE_TOKENS"] = sys.argv[3], {"master", "tok-g", "tok-p"}, {"master", "tok-g"}
H.timeout = 10
m["HTTPServer"](("127.0.0.1", int(sys.argv[2])), H).serve_forever()
"""
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    proc = subprocess.Popen([sys.executable, "-c", ensure, server, str(port), state], stderr=subprocess.PIPE)
    url = "http://127.0.0.1:%d/x" % port

    def call(token):
        req = urllib.request.Request(url, method="PUT")
        if token:
            req.add_header("Authorization", "Bearer " + token)
        try:
            return urllib.request.urlopen(req, timeout=5).status
        except urllib.error.HTTPError as e:
            return e.code
        except urllib.error.URLError:
            return None

    try:
        for _ in range(50):
            if call("master") is not None:
                break
            time.sleep(0.1)
        assert call("master") == 200
        assert call("tok-g") == 200
        assert call("tok-p") == 403
        derived = mod["hmac"].new(b"master", b"rigforge:api-read:v1", "sha256").hexdigest()
        open(os.path.join(state, "spool", "upgrade-bb.json"), "w").close()
        assert call("master") == 409
        assert call("tok-g") == 409
        assert call("tok-p") == 403
        os.unlink(os.path.join(state, "spool", "upgrade-bb.json"))
        assert call(None) == 401
        assert call("wrong") == 401
        assert call(derived) == 401
        for _ in range(mod["FAIL_LIMIT"]):
            call("wrong")
        assert call("wrong") == 429
        assert call("master") == 429
    finally:
        proc.terminate()
        err = proc.communicate(timeout=5)[1].decode()
    assert "control auth failed from 127.0.0.1" in err
    assert "wrong" not in err
