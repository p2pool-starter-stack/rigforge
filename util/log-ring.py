#!/usr/bin/env python3
import argparse
import importlib.util
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone

MIB = 1024 * 1024


def _load_redact():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "log-redact.py")
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("log_redact", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.redact_line


redact_line = _load_redact()


def _state_path(ring_path):
    return ring_path + ".state.json"


def _load_state(ring_path):
    try:
        with open(_state_path(ring_path), encoding="utf-8") as handle:
            state = json.load(handle)
        if isinstance(state, dict) and isinstance(state.get("next_seq"), int) and isinstance(state.get("total"), int) and isinstance(state.get("oldest_seq"), int):
            return state
    except (OSError, ValueError):
        pass
    return None


def _save_state(ring_path, state):
    tmp = _state_path(ring_path) + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(state, handle)
        handle.write("\n")
    os.replace(tmp, _state_path(ring_path))


def _scan(ring_path):
    entries = []
    try:
        with open(ring_path, encoding="utf-8", errors="replace") as handle:
            for raw in handle:
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    entry = json.loads(raw)
                except ValueError:
                    continue
                if isinstance(entry, dict) and isinstance(entry.get("seq"), int) and "line" in entry:
                    entries.append(entry)
    except OSError:
        pass
    return entries


def _seq_of(raw):
    try:
        entry = json.loads(raw)
    except ValueError:
        return 0
    if isinstance(entry, dict) and isinstance(entry.get("seq"), int):
        return entry["seq"]
    return 0


def _tail_state(ring_path):
    try:
        handle = open(ring_path, "rb")
    except OSError:
        return 0, True
    with handle:
        handle.seek(0, os.SEEK_END)
        end = handle.tell()
        if end == 0:
            return 0, True
        handle.seek(end - 1)
        clean = handle.read(1) == b"\n"
        pos = end
        head = b""
        while pos > 0:
            step = min(8192, pos)
            pos -= step
            handle.seek(pos)
            lines = (handle.read(step) + head).split(b"\n")
            head = lines[0]
            for raw in reversed(lines[1:]):
                seq = _seq_of(raw)
                if seq:
                    return seq, clean
        return _seq_of(head), clean


def _rebuild_state(ring_path):
    entries = _scan(ring_path)
    if not entries:
        return {"next_seq": 1, "total": 0, "oldest_seq": 1}
    top = max(entry["seq"] for entry in entries)
    return {"next_seq": top + 1, "total": top, "oldest_seq": entries[0]["seq"]}


def _write_entries(handle, entries):
    for entry in entries:
        handle.write(json.dumps(entry, ensure_ascii=False) + "\n")


def _rewrite_in_place(ring_path, tmp, entries):
    try:
        os.remove(tmp)
    except OSError:
        pass
    with open(ring_path, "w", encoding="utf-8") as handle:
        _write_entries(handle, entries)


def _encode(entry):
    return (json.dumps(entry, ensure_ascii=False) + "\n").encode("utf-8")


def _ring_size(ring_path):
    try:
        return os.path.getsize(ring_path)
    except OSError:
        return 0


def _compact(ring_path, state, max_bytes, incoming=0):
    entries = _scan(ring_path)
    sizes = [len(_encode(entry)) for entry in entries]
    total_size = sum(sizes)
    drop = 0
    target = max_bytes - max_bytes // 8 - incoming
    while total_size > target and drop < len(entries):
        total_size -= sizes[drop]
        drop += 1
    kept = entries[drop:]
    tmp = ring_path + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as handle:
            _write_entries(handle, kept)
        os.replace(tmp, ring_path)
    except OSError as error:
        _rewrite_in_place(ring_path, tmp, kept)
        sys.stderr.write("log-ring: compaction could not use %s (%s); rewrote the ring in place with %d entries\n" % (tmp, error, len(kept)))
    state["oldest_seq"] = kept[0]["seq"] if kept else state["next_seq"]


def _current_state(ring_path):
    state = _load_state(ring_path)
    if state is None or state["next_seq"] <= 0:
        state = _rebuild_state(ring_path)
    tail, clean = _tail_state(ring_path)
    if tail >= state["next_seq"]:
        state["next_seq"] = tail + 1
        state["total"] = max(state["total"], tail)
    return state, clean


def enforce_bound(ring_path, max_bytes):
    if _ring_size(ring_path) <= max_bytes:
        return
    state, _ = _current_state(ring_path)
    _compact(ring_path, state, max_bytes)
    _save_state(ring_path, state)


def append_entry(ring_path, max_bytes, line, ts=None):
    state, clean = _current_state(ring_path)
    if isinstance(line, bytes):
        redacted = redact_line(line)
    else:
        redacted = redact_line(line.encode("utf-8"))
    entry = {
        "seq": state["next_seq"],
        "ts": ts or datetime.now(timezone.utc).isoformat(),
        "line": redacted,
    }
    data = _encode(entry)
    while len(data) > max_bytes and entry["line"]:
        entry["line"] = entry["line"][: max(0, len(entry["line"]) - (len(data) - max_bytes))]
        data = _encode(entry)
    if not clean:
        data = b"\n" + data
    if _ring_size(ring_path) + len(data) > max_bytes:
        _compact(ring_path, state, max_bytes, len(data))
        data = data.lstrip(b"\n")
    with open(ring_path, "ab") as handle:
        handle.write(data)
    state["next_seq"] += 1
    state["total"] += 1
    state["oldest_seq"] = entry["seq"] if state["total"] == 1 else min(state["oldest_seq"], entry["seq"])
    _save_state(ring_path, state)
    return entry


def read_ring(ring_path, cursor=0):
    all_entries = _scan(ring_path)
    if not all_entries:
        return [], cursor, 0
    entries = [entry for entry in all_entries if entry["seq"] > cursor]
    if not entries:
        return [], cursor, 0
    lost = max(0, all_entries[0]["seq"] - cursor - 1)
    return entries, entries[-1]["seq"], lost


def _follow_file(path, ring_path, max_bytes, interval, drain):
    offset = 0
    if not drain:
        try:
            offset = os.path.getsize(path)
        except OSError:
            offset = 0
    while True:
        try:
            size = os.path.getsize(path)
        except OSError:
            size = 0
        if size < offset:
            offset = 0
        if size > offset:
            with open(path, "rb") as handle:
                handle.seek(offset)
                data = handle.read()
            offset += len(data)
            parts = data.split(b"\n")
            for raw in parts[:-1]:
                if raw:
                    append_entry(ring_path, max_bytes, raw)
            if parts[-1]:
                offset -= len(parts[-1])
        if drain:
            return
        time.sleep(interval)


def _journal_lines(unit, journalctl, follow):
    args = [journalctl, "-u", unit, "--no-pager", "-o", "cat"]
    if follow:
        args.extend(["-n", "0", "-f"])
    proc = subprocess.Popen(args, stdout=subprocess.PIPE)
    try:
        for raw in proc.stdout:
            yield raw.rstrip(b"\n")
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", choices=("file", "journal"), required=True)
    parser.add_argument("--ring", required=True)
    parser.add_argument("--max-bytes", type=int, required=True)
    parser.add_argument("--file", dest="file", default="")
    parser.add_argument("--unit", default="xmrig")
    parser.add_argument("--journalctl", default="/usr/bin/journalctl")
    parser.add_argument("--interval", type=float, default=0.2)
    parser.add_argument("--drain", action="store_true")
    args = parser.parse_args(argv)
    if args.max_bytes <= 0:
        parser.error("--max-bytes must be positive")
    enforce_bound(args.ring, args.max_bytes)
    if args.source == "file":
        if not args.file:
            parser.error("--file is required for source=file")
        _follow_file(args.file, args.ring, args.max_bytes, args.interval, args.drain)
    else:
        for raw in _journal_lines(args.unit, args.journalctl, not args.drain):
            if raw:
                append_entry(args.ring, args.max_bytes, raw)
        if not args.drain:
            sys.stderr.write("log-ring: journal follow ended; exiting so systemd restarts the writer\n")
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
