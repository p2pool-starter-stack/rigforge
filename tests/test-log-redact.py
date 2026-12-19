import json, os, runpy, subprocess, sys

mod, vec, out = sys.argv[1:4]
m = runpy.run_path(mod)
doc = json.load(open(vec, encoding="utf-8"))
vectors = doc["vectors"]
rows = []


def emit(ok, label):
    rows.append(("ok" if ok else "bad") + "\t" + label.replace("\n", " "))


def run_cli(data):
    p = subprocess.run([sys.executable, "-I", mod], input=data, capture_output=True)
    return p.returncode, p.stdout


def well_formed(v):
    return isinstance(v, dict) and all(isinstance(v.get(k), str) for k in ("name", "input", "expected"))


emit(bool(doc.get("note")) and len(vectors) >= 20, "vector file carries its shared-file note and at least 20 vectors")
for i, v in enumerate(vectors):
    if not well_formed(v):
        emit(False, "vector %d is malformed (needs string name, input, expected)" % i)
        emit(False, "vector %d is malformed (idempotence not checked)" % i)
        continue
    emit(m["redact_line"](v["input"].encode("utf-8")) == v["expected"], "vector: " + v["name"])
    emit(m["redact_line"](v["expected"].encode("utf-8")) == v["expected"], "idempotent: " + v["name"])
good = [v for v in vectors if well_formed(v)]
rc, got = run_cli("".join(v["input"] + "\n" for v in good).encode("utf-8"))
want = "".join(v["expected"] + "\n" for v in good).encode("utf-8")
emit(rc == 0 and got == want, "stdin filter exits 0 and reproduces every vector in order")
combined = [v for v in good if all(k in v["expected"] for k in ("[redacted-token]", "[redacted-password]", "[redacted-address]"))]
emit(bool(combined), "a vector redacts a token, a password and an address on one line")
emit(any(len(v["input"].encode("utf-8")) > 4096 for v in good), "a vector carries an over-4096-byte line")
rc, big = run_cli(b"a" * 3000000 + b"\nok\n")
emit(rc == 0 and big == b"[truncated]\nok\n", "a multi-megabyte line is cut, the filter exits 0 and the next line survives")
emit(len(rows) == 2 * len(vectors) + 5, "harness recorded one row per check for all %d vectors" % len(vectors))
with open(os.path.join(out, "results"), "w", encoding="utf-8") as f:
    f.write("\n".join(rows) + "\n")
