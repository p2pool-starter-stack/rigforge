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
TOKEN = "m" * 32
reasons = runpy.run_path(server)["unsafe_reasons"]

for bad in ("٨٠", " 80 ", "²", "8²", "", "  ", "+80", "-80", "80.0", "0080", "9" * 5000):
    assert reasons({"max_temp_c": bad}), repr(bad)
for good in ("80", "040", "110", "40"):
    assert not reasons({"max_temp_c": good}), repr(good)

with tempfile.TemporaryDirectory() as d:
    cfg = os.path.join(d, "config.json")
    state = os.path.join(d, "state")
    json.dump({"ACCESS_TOKEN": TOKEN, "control_upgrade": "enabled"}, open(cfg, "w"))
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    proc = subprocess.Popen([sys.executable, server, "127.0.0.1", str(port), state, cfg], stderr=subprocess.PIPE)
    base = "http://127.0.0.1:%d" % port

    def post(body, path="/apply"):
        req = urllib.request.Request(base + path, method="POST", data=body)
        req.add_header("Content-Type", "application/json")
        req.add_header("Authorization", "Bearer " + TOKEN)
        try:
            return urllib.request.urlopen(req, timeout=5).status
        except urllib.error.HTTPError as e:
            return e.code
        except (urllib.error.URLError, ConnectionError):
            return None

    try:
        for _ in range(50):
            try:
                urllib.request.urlopen(urllib.request.Request(base + "/status", headers={"Authorization": "Bearer " + TOKEN}), timeout=2)
                break
            except urllib.error.HTTPError:
                break
            except (urllib.error.URLError, ConnectionError):
                time.sleep(0.1)
        refused = [
            b'{"autotune":NaN}',
            b'{"watchdog_interval_min":Infinity}',
            b'{"watchdog_interval_min":-Infinity}',
            b'{"watchdog_interval_min":1e999}',
            json.dumps({"max_temp_c": "²"}).encode(),
            json.dumps({"max_temp_c": "٨٠"}).encode(),
            json.dumps({"max_temp_c": " 80 "}).encode(),
            b"[" * 30000 + b"]" * 30000,
            b'{"a":' * 9000 + b"1" + b"}" * 9000,
            b"null",
        ]
        for body in refused:
            assert post(body) == 400, body[:40]
        assert post(b"null", "/upgrade") == 400
        assert post(json.dumps({"max_temp_c": "80"}).encode()) == 202
        assert post(json.dumps({"max_temp_c": 80}).encode()) == 202
        assert proc.poll() is None
    finally:
        proc.terminate()
        proc.wait(timeout=5)
print("ok")
