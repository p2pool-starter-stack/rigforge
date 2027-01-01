import contextlib
import io
import json
import shutil
import os
import runpy
import subprocess
import sys
import time

mod, out = sys.argv[1:3]
m = runpy.run_path(mod)
rows = []


def emit(ok, label):
    rows.append(("ok" if ok else "bad") + "\t" + label.replace("\n", " "))


def check(label, fn):
    try:
        emit(bool(fn()), label)
    except Exception as e:
        import traceback; traceback.print_exc()
        emit(False, label + " raised " + type(e).__name__ + ": " + str(e))


def cli(*args):
    return subprocess.run([sys.executable, "-I", mod, *args], capture_output=True, text=True)


def read_raw(path):
    with open(path, encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


d = os.path.join(out, "ring")
shutil.rmtree(d, ignore_errors=True)
os.makedirs(d, exist_ok=True)

src = os.path.join(d, "in.log")
with open(src, "w", encoding="utf-8") as handle:
    handle.write("first line\nsecond line\nthird line\n")
ring = os.path.join(d, "file.jsonl")
check("file source fills the ring (#691)", lambda: (cli("--source", "file", "--file", src, "--ring", ring, "--max-bytes", "4096", "--drain").returncode == 0))
entries = read_raw(ring)
check("file entries have seq/ts/line, seq from 1 (#691)", lambda: (len(entries) == 3 and [e["seq"] for e in entries] == [1, 2, 3] and all(set(e) == {"seq", "ts", "line"} for e in entries)))
check("file entry lines are stored verbatim when clean (#691)", lambda: (entries[0]["line"] == "first line"))

shim = os.path.join(d, "journalctl")
with open(shim, "w", encoding="utf-8") as handle:
    handle.write('#!/bin/sh\nprintf "journal one\\njournal two\\n"\n')
os.chmod(shim, 0o700)
jring = os.path.join(d, "journal.jsonl")
check("journal source fills the ring through a shimmed journalctl (#691)", lambda: (cli("--source", "journal", "--unit", "xmrig", "--journalctl", shim, "--ring", jring, "--max-bytes", "4096", "--drain").returncode == 0))
check("journal entries are seq-ordered (#691)", lambda: ([e["seq"] for e in read_raw(jring)] == [1, 2]))

bound_ring = os.path.join(d, "bound.jsonl")
for i in range(20):
    m["append_entry"](bound_ring, 300, "padding line %d" % i)
check("ring never exceeds the configured cap (#691)", lambda: (os.path.getsize(bound_ring) <= 300))
state = json.load(open(bound_ring + ".state.json", encoding="utf-8"))
check("ring records oldest surviving seq and total appended (#691)", lambda: (state["total"] == 20 and state["next_seq"] == 21 and state["oldest_seq"] == read_raw(bound_ring)[0]["seq"]))
chunk, nxt, lost = m["read_ring"](bound_ring, 0)
check("cursor read after wrap reports the exact lost-line count (#691)", lambda: (lost == state["oldest_seq"] - 1 and len(chunk) + lost == 20 and nxt == 20))
rest, nxt2, lost2 = m["read_ring"](bound_ring, chunk[0]["seq"])
check("cursor read returns the next chunk with no loss (#691)", lambda: (lost2 == 0 and [e["seq"] for e in rest] == [e["seq"] for e in chunk[1:]] and nxt2 == 20))

restart_ring = os.path.join(d, "restart.jsonl")
snippet = "import runpy,sys; m=runpy.run_path(%r); m['append_entry'](%r, 4096, sys.argv[1])" % (mod, restart_ring)
subprocess.run([sys.executable, "-I", "-c", snippet, "restart one"], check=True)
subprocess.run([sys.executable, "-I", "-c", snippet, "restart two"], check=True)
check("seq survives a writer restart with the ring kept (#691)", lambda: ([e["seq"] for e in read_raw(restart_ring)] == [1, 2]))

secret_ring = os.path.join(d, "secrets.jsonl")
m["append_entry"](secret_ring, 4096, "2026-01-02 xmrig cfg ACCESS_TOKEN=exampletoken pass=hunter2 user=4MoWCXos5s9eLi3pwfkgY5EzteT7bSzjyuYtB718F4twMXzxsnZtHhrayyFkPNUKWT1uc76qEgKE4Pj3Np8WeoxJdCddLLj url=pool.lan:3333")
raw = open(secret_ring, encoding="utf-8").read()
check("fed secrets land fully redacted at rest (#691)", lambda: ("[redacted-token]" in raw and "[redacted-password]" in raw and "[redacted-address]" in raw and "hunter2" not in raw and "exampletoken" not in raw and "4MoWCXos5s9eLi3pwfkgY5EzteT7bSzjyuYtB718F4twMXzxsnZtHhrayyFkPNUKWT1uc76qEgKE4Pj3Np8WeoxJdCddLLj" not in raw))

ordered_ring = os.path.join(d, "ordered.jsonl")
m["append_entry"](ordered_ring, 4096, "later ts first", ts="2026-01-03T00:00:00+00:00")
m["append_entry"](ordered_ring, 4096, "earlier ts second", ts="2026-01-01T00:00:00+00:00")
entries, _, _ = m["read_ring"](ordered_ring, 0)
check("ordering is by seq, never by ts (#691)", lambda: ([e["line"] for e in entries] == ["later ts first", "earlier ts second"] and entries[1]["ts"] == "2026-01-01T00:00:00+00:00"))

crash_ring = os.path.join(d, "crash.jsonl")
slack_ts = "2026-01-01T00:00:00+00:00"
m["append_entry"](crash_ring, 4096, "before crash one", ts=slack_ts)
m["append_entry"](crash_ring, 4096, "before crash two", ts=slack_ts)
with open(crash_ring, "a", encoding="utf-8") as handle:
    handle.write(json.dumps({"seq": 3, "ts": slack_ts, "line": "written, state not saved"}) + "\n")
m["append_entry"](crash_ring, 4096, "after crash", ts=slack_ts)
check("a crash between the ring write and the state save never reuses a seq (#691)", lambda: ([e["seq"] for e in read_raw(crash_ring)] == [1, 2, 3, 4]))

compact_ring = os.path.join(d, "compact.jsonl")
for i in range(12):
    m["append_entry"](compact_ring, 100000, "slack line %02d %s" % (i, "-" * 40), ts=slack_ts)
m["append_entry"](compact_ring, 1000, "slack line 12 %s" % ("-" * 40), ts=slack_ts)
check("compaction leaves slack, so the ring is not rewritten on every append (#691)", lambda: (0 < os.path.getsize(compact_ring) <= 875))
compact_oldest = json.load(open(compact_ring + ".state.json", encoding="utf-8"))["oldest_seq"]
m["append_entry"](compact_ring, 1000, "slack line 13 %s" % ("-" * 40), ts=slack_ts)
check("the append after a compaction keeps the same oldest entry (#691)", lambda: json.load(open(compact_ring + ".state.json", encoding="utf-8"))["oldest_seq"] == compact_oldest)

torn_ring = os.path.join(d, "torn.jsonl")
for i in range(3):
    m["append_entry"](torn_ring, 4096, "before torn %d" % (i + 1), ts=slack_ts)
with open(torn_ring, "a", encoding="utf-8") as handle:
    handle.write(json.dumps({"seq": 4, "ts": slack_ts, "line": "complete, newline missing"}))
m["append_entry"](torn_ring, 4096, "after unterminated", ts=slack_ts)
check("an entry left without its newline is closed, never glued to the next (#691)", lambda: ([e["seq"] for e in m["read_ring"](torn_ring, 0)[0]] == [1, 2, 3, 4, 5]))

cut_ring = os.path.join(d, "cut.jsonl")
for i in range(3):
    m["append_entry"](cut_ring, 4096, "before cut %d" % (i + 1), ts=slack_ts)
with open(cut_ring, "a", encoding="utf-8") as handle:
    handle.write('{"seq": 4, "ts": "2026-01-01T00:00:00+00:00", "li')
m["append_entry"](cut_ring, 4096, "after cut", ts=slack_ts)
cut_entries, _, cut_lost = m["read_ring"](cut_ring, 0)
check("a write cut mid-line is skipped, and the next entry is readable (#691)", lambda: ([e["seq"] for e in cut_entries] == [1, 2, 3, 4] and cut_entries[-1]["line"] == "after cut" and cut_lost == 0))

long_ring = os.path.join(d, "long.jsonl")
m["append_entry"](long_ring, 1 << 20, "before long one", ts=slack_ts)
m["append_entry"](long_ring, 1 << 20, "before long two", ts=slack_ts)
long_state = open(long_ring + ".state.json", encoding="utf-8").read()
m["append_entry"](long_ring, 1 << 20, "\x01" * 3500, ts=slack_ts)
with open(long_ring + ".state.json", "w", encoding="utf-8") as handle:
    handle.write(long_state)
m["append_entry"](long_ring, 1 << 20, "after long", ts=slack_ts)
check("a line wider than a fixed tail window never reuses a seq (#691)", lambda: ([e["seq"] for e in m["read_ring"](long_ring, 0)[0]] == [1, 2, 3, 4]))

follow_shim = os.path.join(d, "journalctl-args")
with open(follow_shim, "w", encoding="utf-8") as handle:
    handle.write('#!/bin/sh\nprintf "%s\\n" "$*"\n')
os.chmod(follow_shim, 0o700)
follow_args = list(m["_journal_lines"]("xmrig", follow_shim, True))
check("journal follow starts at the end, with no backlog re-appended (#691)", lambda: (follow_args == [b"-u xmrig --no-pager -o cat -n 0 -f"]))

fail_shim = os.path.join(d, "journalctl-fail")
with open(fail_shim, "w", encoding="utf-8") as handle:
    handle.write('#!/bin/sh\nprintf "journal one\\n"\nprintf "journalctl boom\\n" >&2\nexit 1\n')
os.chmod(fail_shim, 0o700)
fail_ring = os.path.join(d, "journal-fail.jsonl")
fail_run = cli("--source", "journal", "--unit", "xmrig", "--journalctl", fail_shim, "--ring", fail_ring, "--max-bytes", "4096")
check("a journal follow that ends exits non-zero, so systemd restarts the writer (#691)", lambda: fail_run.returncode != 0)
check("a journal follow that ends keeps journalctl's stderr in the writer's output (#691)", lambda: "journalctl boom" in fail_run.stderr)
check("a journal follow that ends keeps the lines it already read (#691)", lambda: [e["line"] for e in read_raw(fail_ring)] == ["journal one"])
kill_shim = os.path.join(d, "journalctl-kill")
with open(kill_shim, "w", encoding="utf-8") as handle:
    handle.write('#!/bin/sh\nprintf "journal before kill\\n"\nkill -9 $$\n')
os.chmod(kill_shim, 0o700)
kill_run = cli("--source", "journal", "--unit", "xmrig", "--journalctl", kill_shim, "--ring", os.path.join(d, "journal-kill.jsonl"), "--max-bytes", "4096")
check("a journal follow killed by a signal exits non-zero (#691)", lambda: kill_run.returncode != 0)


class StopFollow(Exception):
    pass


def lines_of(path):
    return [e["line"] for e in read_raw(path)] if os.path.exists(path) else []


def rewrite(path, text):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def append_to(path, text):
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(text)


def follow(path, ring, steps):
    pending = iter(steps)

    def fake_sleep(_seconds):
        step = next(pending, None)
        if step is None:
            raise StopFollow()
        step()

    real_sleep = time.sleep
    time.sleep = fake_sleep
    try:
        m["_follow_file"](path, ring, 4096, 0, False)
    except StopFollow:
        pass
    finally:
        time.sleep = real_sleep


follow_dir = os.path.join(d, "follow")
os.makedirs(follow_dir, exist_ok=True)
start_log = os.path.join(follow_dir, "start.log")
rewrite(start_log, "old one\nold two\n")
start_ring = os.path.join(follow_dir, "start.jsonl")
follow(start_log, start_ring, [lambda: append_to(start_log, "new one\n")])
check("a file follow starts at the end and does not re-append old lines (#691)", lambda: lines_of(start_ring) == ["new one"])

trunc_log = os.path.join(follow_dir, "trunc.log")
rewrite(trunc_log, "first one\nfirst two\n")
trunc_ring = os.path.join(follow_dir, "trunc.jsonl")
follow(trunc_log, trunc_ring, [lambda: rewrite(trunc_log, "after truncate\n")])
check("a file follow that finds the file truncated reads it again from the top (#691)", lambda: lines_of(trunc_ring) == ["after truncate"])

partial_log = os.path.join(follow_dir, "partial.log")
rewrite(partial_log, "")
partial_ring = os.path.join(follow_dir, "partial.jsonl")
follow(partial_log, partial_ring, [lambda: append_to(partial_log, "half"), lambda: append_to(partial_log, " line\n")])
check("a line completed across two polls is stored whole, once (#691)", lambda: lines_of(partial_ring) == ["half line"])

stuck_ring = os.path.join(d, "stuck.jsonl")
os.makedirs(stuck_ring + ".tmp", exist_ok=True)
stuck_err = io.StringIO()
with contextlib.redirect_stderr(stuck_err):
    for i in range(12):
        m["append_entry"](stuck_ring, 1000, "stuck line %02d %s" % (i, "-" * 60), ts=slack_ts)
stuck_entries, _, stuck_lost = m["read_ring"](stuck_ring, 0)
check("a compaction that cannot write its copy still holds the byte bound (#691)", lambda: os.path.getsize(stuck_ring) <= 1000)
check("a compaction that cannot write its copy is reported, not swallowed (#691)", lambda: "compaction could not use" in stuck_err.getvalue())
check("a compaction that cannot write its copy keeps the newest entries in order and reports the loss (#691)", lambda: (
    [e["seq"] for e in stuck_entries] == list(range(stuck_entries[0]["seq"], 13))
    and stuck_entries[-1]["line"].startswith("stuck line 11")
    and stuck_lost == stuck_entries[0]["seq"] - 1 > 0
))

blocked_ring = os.path.join(d, "blocked-state.jsonl")
os.makedirs(blocked_ring + ".state.json.tmp", exist_ok=True)
blocked_raised = 0
for i in range(14):
    try:
        m["append_entry"](blocked_ring, 1000, "blocked line %02d %s" % (i, "-" * 60), ts=slack_ts)
    except OSError:
        blocked_raised += 1
check("a state file that cannot be saved still holds the byte bound (#691)", lambda: blocked_raised > 0 and os.path.getsize(blocked_ring) <= 1000)

peak_ring = os.path.join(d, "peak.jsonl")
ring_globals = m["append_entry"].__globals__
real_compact = ring_globals["_compact"]
peaks = []


def watching_compact(path, *args):
    peaks.append(os.path.getsize(path))
    return real_compact(path, *args)


ring_globals["_compact"] = watching_compact
for i in range(40):
    m["append_entry"](peak_ring, 1000, "peak line %02d %s" % (i, "-" * 60), ts=slack_ts)
ring_globals["_compact"] = real_compact
check("the ring is compacted before an append can pass the cap (#691)", lambda: bool(peaks) and max(peaks) <= 1000)

wide_ring = os.path.join(d, "wide.jsonl")
m["append_entry"](wide_ring, 500, "short", ts=slack_ts)
m["append_entry"](wide_ring, 500, "w " * 2000, ts=slack_ts)
check("a line wider than the whole cap is cut to fit it (#691)", lambda: os.path.getsize(wide_ring) <= 500 and read_raw(wide_ring)[-1]["seq"] == 2 and read_raw(wide_ring)[-1]["line"].startswith("w w "))

lower_ring = os.path.join(d, "lower.jsonl")
for i in range(30):
    m["append_entry"](lower_ring, 100000, "lower line %02d %s" % (i, "-" * 60), ts=slack_ts)
quiet = os.path.join(d, "quiet.log")
rewrite_quiet = open(quiet, "w", encoding="utf-8")
rewrite_quiet.close()
lowered = cli("--source", "file", "--file", quiet, "--ring", lower_ring, "--max-bytes", "1000", "--drain")
check("a lowered cap is enforced at startup, before any new line (#691)", lambda: lowered.returncode == 0 and os.path.getsize(lower_ring) <= 1000)
check("startup compaction keeps the newest entries and records the oldest seq (#691)", lambda: (
    read_raw(lower_ring)[-1]["seq"] == 30
    and json.load(open(lower_ring + ".state.json", encoding="utf-8"))["oldest_seq"] == read_raw(lower_ring)[0]["seq"]
    and m["read_ring"](lower_ring, 0)[2] == read_raw(lower_ring)[0]["seq"] - 1
))

with open(os.path.join(out, "results"), "w", encoding="utf-8") as handle:
    handle.write("\n".join(rows) + "\n")
sys.exit(0 if all(r.startswith("ok\t") for r in rows) else 1)
