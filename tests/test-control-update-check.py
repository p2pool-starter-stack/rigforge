#!/usr/bin/env python3
import http.client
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
               "ACCESS_TOKENS_RESTART": ["granted"], "ACCESS_TOKENS_UPDATE": ["upd"]}, open(cfg, "w"))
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
        last = os.path.join(state, "update-check-last")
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

        code, body = call("/update-check", MASTER)
        assert code == 202 and body["status"] == "accepted" and len(body["change_id"]) == 16, (code, body)
        cid = body["change_id"]
        assert len(staged("update-check-")) == 1 and not staged("restart-") and not staged("upgrade-") and not staged("pending-")
        assert json.load(open(os.path.join(spool, staged("update-check-")[0]))) == {"update_check": True}
        marker = json.load(open(os.path.join(state, "pending", cid + ".json")))
        assert marker["status"] == "pending" and marker["verb"] == "update-check"
        assert call("/status?change_id=" + cid, MASTER, "GET")[1]["status"] == "pending"

        code, body = call("/update-check", MASTER)
        assert code == 409 and body["error"] == "an update check is already in flight", (code, body)
        assert len(staged("update-check-")) == 1
        for n in staged("update-check-"):
            os.unlink(os.path.join(spool, n))
        code, body = call("/update-check", MASTER)
        assert code == 429 and body["retry_after"] > 0 and "rate limited" in body["error"], (code, body)
        assert not staged("update-check-")
        reset()
        open(os.path.join(state, "update-check-last"), "w").write(repr(time.time() - 120))
        assert call("/update-check", MASTER)[0] == 202
        reset()

        assert call("/update-check", "tok-u")[0] == 202
        reset()
        for tok in ("tok-g", "tok-p"):
            code, body = call("/update-check", tok)
            assert code == 403 and "update scope" in body["error"], (tok, code, body)
        assert call("/update-check", None)[0] == 401
        assert call("/update-check", "wrong")[0] == 401
        assert call("/update-check", "r" * 64)[0] == 401
        assert not staged("update-check-")

        assert call("/update-check", MASTER, body=b"{}")[0] == 202
        reset()
        for bad in (b'{"url": "http://x"}', b'{"tag": "v1.0.0"}', b"[]", b'"x"', b"null"):
            code, body = call("/update-check", MASTER, body=bad)
            assert code == 400, (bad, code, body)
        assert call("/update-check", MASTER, body=b"not json")[0] == 400
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        conn.putrequest("POST", "/update-check")
        for name, value in (("Authorization", "Bearer " + MASTER), ("Content-Type", "application/json"), ("Transfer-Encoding", "chunked")):
            conn.putheader(name, value)
        conn.endheaders()
        assert conn.getresponse().status == 411
        conn.close()
        assert not staged("update-check-") and not os.path.exists(os.path.join(state, "update-check-last"))

        open(os.path.join(spool, "upgrade-aa.json"), "w").write("{}")
        code, body = call("/update-check", MASTER)
        assert code == 409 and "update is already in flight" in body["error"], (code, body)
        reset()
        old = time.time() - 3600
        claimed = [os.path.join(state, "active-" + verb) for verb in ("update", "upgrade")]
        for active in claimed:
            open(active, "w").write("1")
            code, body = call("/update-check", MASTER)
            assert code == 409 and body["error"] == "an update is already in flight" and not staged("update-check-"), (active, code, body)
            os.utime(active, (old, old))
        json.dump({"status": "started", "verb": "apply"}, open(os.path.join(state, "status.json"), "w"))
        assert call("/update-check", MASTER)[0] == 409
        json.dump({"status": "applied"}, open(os.path.join(state, "status.json"), "w"))
        assert call("/update-check", MASTER)[0] == 202
        for active in claimed:
            os.unlink(active)
        reset()
        record = os.path.join(state, "update-status.json")
        json.dump({"status": "started", "verb": "update"}, open(record, "w"))
        code, body = call("/update-check", MASTER)
        assert code == 409 and body["error"] == "an update is already in flight" and not staged("update-check-"), (code, body)
        json.dump({"status": "applied", "verb": "update"}, open(record, "w"))
        assert call("/update-check", MASTER)[0] == 202
        os.unlink(record)
        reset()
        active = os.path.join(state, "active-update-check")
        open(active, "w").write("1")
        code, body = call("/update-check", MASTER)
        assert code == 409 and body["error"] == "an update check is already in flight", (code, body)
        os.utime(active, (old, old))
        assert call("/update-check", MASTER)[0] == 202
        reset()
        os.unlink(active)

        last = os.path.join(state, "update-check-last")
        os.makedirs(last)
        code, body = call("/update-check", MASTER)
        assert code == 500 and not staged("update-check-"), (code, body)
        os.rmdir(last)
        reset()

        assert call("/update-check", MASTER, "GET")[0] == 404
        assert call("/restart", MASTER)[0] == 202 and not staged("update-check-")
        assert call("/update-check", MASTER)[0] == 202, "a staged restart neither blocks nor is blocked by an update check"
        assert call("/restart", MASTER)[0] == 409 and call("/restart", MASTER)[1]["error"] == "a restart is already in flight"
        codes = [call("/update-check", MASTER)[0] for _ in range(21)]
        assert set(codes) <= {409, 429} and codes[-1] == 429, codes
    finally:
        proc.terminate()
        err = proc.communicate(timeout=5)[1].decode()
    assert "tok-" not in err and MASTER not in err
