#!/usr/bin/env python3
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

with tempfile.TemporaryDirectory() as d:
    state = os.path.join(d, "state")
    os.makedirs(os.path.join(state, "spool"))
    assert not guard["update_in_flight"](state)
    open(os.path.join(state, "spool", "update-aa.json"), "w").close()
    assert guard["update_in_flight"](state)
    os.unlink(os.path.join(state, "spool", "update-aa.json"))
    assert not guard["update_in_flight"](state)

    rec = os.path.join(state, guard["UPDATE_APPLY_FILE"])
    json.dump({"status": "started", "update": {"state": "pending"}}, open(rec, "w"))
    assert guard["update_apply_started"](state)
    assert guard["authorize"]("Bearer " + MASTER, "s1", {MASTER}, {MASTER}, "update", state, (), MASTER)[0] == 409
    assert guard["authorize"]("Bearer " + MASTER, "s1", {MASTER}, {MASTER}, "update-status", state, (), MASTER) is None
    assert guard["restart_blocker"](state) is None
    stale = time.time() - guard["UPDATE_STARTED_TTL"] - 5
    os.utime(rec, (stale, stale))
    assert not guard["update_apply_started"](state)
    for terminal in ("applied", "failed", "rejected", "rolled_back"):
        json.dump({"status": terminal}, open(rec, "w"))
        assert not guard["update_apply_started"](state), terminal
    open(rec, "w").write("{")
    assert not guard["update_apply_started"](state)
    os.unlink(rec)
    for verb in ("update", "upgrade"):
        active = os.path.join(state, "active-" + verb)
        open(active, "w").close()
        assert guard["update_in_flight"](state), verb
        assert guard["authorize"]("Bearer " + MASTER, "s1", {MASTER}, {MASTER}, "update", state, (), MASTER)[0] == 409, verb
        assert guard["restart_blocker"](state) == guard["UPGRADE_BUSY"], verb
        stale = time.time() - guard["ACTIVE_TTL"] - 5
        os.utime(active, (stale, stale))
        assert not guard["update_in_flight"](state), verb
        os.unlink(active)
    assert guard["restart_blocker"](state) is None

    view = guard["update_status_response"]
    check_rec = os.path.join(state, guard["UPDATE_STATUS_FILE"])
    assert view(state)[0] == 503
    pending = {"status": "started", "change_id": "b" * 16, "applied_at": "2026-12-20T10:00:00Z",
               "reason": "the image updater verified the update and is rebooting this rig; the verdict is recorded after the boot",
               "update": {"state": "pending", "from": "2.0.3", "to": "2.0.5", "path": "/data/pithead"}}
    json.dump(pending, open(rec, "w"))
    code, _, out = view(state)
    assert code == 200 and out["status"] == "started" and out["reason"] == pending["reason"], out
    assert out["update"] == {"state": "pending", "from": "2.0.3", "to": "2.0.5"}, out
    assert "update_check" not in out and "/data" not in json.dumps(out)
    json.dump(dict(pending, reason="not enough free space on /data/x for host.example", update={"state": "bogus", "from": "../x", "to": 5}), open(rec, "w"))
    out = view(state)[2]
    assert out["reason"] is None and out["update"] == {"state": None, "from": None, "to": None}, out
    json.dump(dict(pending, update={"state": "pending", "to": "2.0.5"}), open(rec, "w"))
    assert view(state, ("2.0.5",))[2]["update"]["to"] is None
    json.dump(pending, open(rec, "w"))
    json.dump({"status": "applied", "change_id": "a" * 16, "applied_at": "2026-12-19T10:00:00Z",
               "update_check": {"kind": "appliance", "os": {"running": "2.0.3", "available": "2.0.5", "newer": True}}}, open(check_rec, "w"))
    out = view(state)[2]
    assert out["status"] == "started" and out["change_id"] == "b" * 16 and out["update"]["state"] == "pending", out
    assert out["update_check"]["os"]["available"] == "2.0.5", out
    json.dump(dict(pending, applied_at="2026-12-18T10:00:00Z"), open(rec, "w"))
    out = view(state)[2]
    assert out["status"] == "applied" and out["change_id"] == "a" * 16 and out["update"]["state"] == "pending", out
    os.unlink(rec)
    out = view(state)[2]
    assert out["status"] == "applied" and "update" not in out, out
    open(rec, "w").write("[")
    assert view(state)[0] == 500
    os.unlink(rec)
    os.unlink(check_rec)
    assert view(state)[0] == 503

    lone = os.path.join(d, "lone")
    os.makedirs(lone)
    shutil.copy(os.path.join(os.path.dirname(os.path.abspath(server)), "control-guard.py"), lone)
    old_unit = runpy.run_path(os.path.join(lone, "control-guard.py"))
    assert old_unit["update_status_response"](state)[0] == 503
    assert b"re-renders" in json.dumps(old_unit["update_status_response"](state)[2]).encode()
    assert old_unit["update_in_flight"](state) is False

    def staged_files():
        return sorted(n for n in os.listdir(os.path.join(state, "spool")) if n.endswith(".json"))

    def start(cfg, env_extra=None):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        env = dict(os.environ)
        env.pop("RIGFORGE_APPLIANCE", None)
        env.update(env_extra or {})
        proc = subprocess.Popen([sys.executable, server, "127.0.0.1", str(port), state, cfg],
                                env=env, stderr=subprocess.PIPE)
        return proc, "http://127.0.0.1:%d" % port

    def call(base, token, body, raw=None):
        req = urllib.request.Request(base + "/update", data=(raw if raw is not None else json.dumps(body).encode()),
                                     method="POST")
        if token:
            req.add_header("Authorization", "Bearer " + token)
        req.add_header("Content-Type", "application/json")
        try:
            r = urllib.request.urlopen(req, timeout=5)
            return r.status, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()
        except urllib.error.URLError:
            return None, None

    def ready(base):
        req = urllib.request.Request(base + "/status")
        req.add_header("Authorization", "Bearer " + MASTER)
        for _ in range(50):
            try:
                urllib.request.urlopen(req, timeout=5)
                return
            except urllib.error.HTTPError:
                return
            except urllib.error.URLError:
                time.sleep(0.1)
        raise AssertionError("receiver did not start")

    diy = os.path.join(d, "diy.json")
    json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"granted": "tok-g", "plain": "tok-p"},
               "ACCESS_TOKENS_UPDATE": ["granted"]}, open(diy, "w"))
    proc, base = start(diy, {"RIGFORGE_VERSION": "1.19.0"})
    try:
        ready(base)
        assert call(base, MASTER, {"tag": "v1.20.0"})[0] == 403
        assert b"/upgrade" in call(base, MASTER, {"tag": "v1.20.0"})[1]
        assert staged_files() == []
        assert call(base, None, {})[0] == 401
        assert call(base, "wrong", {})[0] == 401
        assert call(base, "tok-p", {})[0] == 403
        assert call(base, MASTER, None, raw=b"null")[0] == 400
    finally:
        proc.kill()

    tor = os.path.join(d, "tor.json")
    json.dump({"ACCESS_TOKEN": MASTER, "ACCESS_TOKENS": {"granted": "tok-g", "plain": "tok-p"},
               "ACCESS_TOKENS_UPDATE": ["granted"], "tor_socks5": "127.0.0.1:9050"}, open(tor, "w"))
    proc, base = start(tor, {"RIGFORGE_VERSION": "1.19.0"})
    try:
        ready(base)
        for body, code in (({"tag": "v1.20.0", "extra": 1}, 400),
                           ({"tag": "https://example.invalid/v1.20.0"}, 400),
                           ({"tag": "../v1.20.0"}, 400),
                           ({"tag": "v1.20"}, 400),
                           ({"tag": "v1.0.1234567"}, 400),
                           ({"tag": "v1.20.0", "coordinator_version": "1.0.1234567"}, 400),
                           ({"tag": 120}, 400),
                           ({"coordinator_version": "1.20"}, 400),
                           ({"coordinator_version": "https://example.invalid"}, 400),
                           ({"tag": "v1.20.0", "coordinator_version": "v1.19.5"}, 400),
                           ({"tag": "v1.19.0"}, 400),
                           ({"tag": "v1.18.9"}, 400),
                           ({"tag": "v2.0.0", "coordinator_version": "v1.20.0"}, 400)):
            assert call(base, MASTER, body)[0] == code, (body, code)
        assert call(base, MASTER, ["v1.20.0"], raw=b'["v1.20.0"]')[0] == 400
        assert staged_files() == []
        code, body = call(base, "tok-g", {"tag": "v1.9.0", "coordinator_version": "1.10.0"})
        assert code == 400, body
        code, body = call(base, "tok-g", {"tag": "v1.20.0", "coordinator_version": "v1.20.0"})
        assert code == 202, body
        got = json.loads(body)
        assert got["status"] == "accepted" and got["change_id"]
        names = staged_files()
        assert len(names) == 1 and names[0].startswith("update-"), names
        assert json.load(open(os.path.join(state, "spool", names[0]))) == {"tag": "v1.20.0", "coordinator_version": "1.20.0"}
        assert call(base, MASTER, {"tag": "v1.21.0"})[0] == 409
        os.rename(os.path.join(state, "spool", names[0]), os.path.join(d, "taken.json"))
        for marker in (os.path.join(state, "spool", "update-check-" + "a" * 16 + ".json"), os.path.join(state, "active-update-check")):
            open(marker, "w").close()
            code, body = call(base, MASTER, {})
            assert code == 409 and b"an update check is already in flight" in body, (marker, code, body)
            assert not [n for n in staged_files() if not n.startswith("update-check-")]
            os.unlink(marker)
        os.rename(os.path.join(d, "taken.json"), os.path.join(state, "spool", names[0]))
        assert call(base, "tok-g", {})[0] == 409
        os.unlink(os.path.join(state, "spool", names[0]))
        code, body = call(base, MASTER, {})
        assert code == 202, body
        assert json.load(open(os.path.join(state, "spool", staged_files()[0]))) == {}
        os.unlink(os.path.join(state, "spool", staged_files()[0]))
        code, body = call(base, MASTER, {"coordinator_version": "v9.9.9"})
        assert code == 202, body
        assert json.load(open(os.path.join(state, "spool", staged_files()[0]))) == {"coordinator_version": "9.9.9"}
    finally:
        proc.kill()

    for name in staged_files():
        os.unlink(os.path.join(state, "spool", name))
    proc, base = start(tor)
    try:
        ready(base)
        assert call(base, MASTER, {"tag": "v1.20.0"})[0] == 503
    finally:
        proc.kill()

    proc, base = start(diy, {"RIGFORGE_VERSION": "1.19.0", "RIGFORGE_APPLIANCE": "1"})
    try:
        ready(base)
        assert call(base, MASTER, {"tag": "v1.20.0"})[0] == 202
    finally:
        proc.kill()

print("test-control-update: ok")
