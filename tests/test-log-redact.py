import json, os, runpy, subprocess, sys

mod, vec, out = sys.argv[1:4]
m = runpy.run_path(mod)
doc = json.load(open(vec, encoding="utf-8"))
vectors = doc["vectors"]
rows = []
MIN_VECTORS = 69
REQUIRED = (
    "all three secrets on one line",
    "adjacent address pair",
    "adjacent address pair on one separator",
    "over-4096-byte line is truncated and still redacted",
    "93-char run survives",
    "96-char run survives",
    "bearer header",
    "ACCESS_TOKEN env echo",
    "pool pass in a config echo",
    "wallet address alone",
)


def emit(ok, label):
    rows.append(("ok" if ok else "bad") + "\t" + label.replace("\n", " "))


def run_cli(data):
    p = subprocess.run([sys.executable, "-I", mod], input=data, capture_output=True)
    return p.returncode, p.stdout


def well_formed(v):
    return isinstance(v, dict) and all(isinstance(v.get(k), str) for k in ("name", "input", "expected")) and "\n" not in v["input"]


def check(label, fn):
    try:
        emit(bool(fn()), label)
    except Exception as e:
        emit(False, label + " raised " + type(e).__name__)


emit(bool(doc.get("note")), "vector file carries its shared-file note")
names = {v.get("name") for v in vectors if isinstance(v, dict)}
emit(len(vectors) >= MIN_VECTORS, "no vector was removed: at least %d are present" % MIN_VECTORS)
emit(len(names) == len(vectors), "vector names are unique")
for name in REQUIRED:
    emit(name in names, "required vector present: " + name)
for i, v in enumerate(vectors):
    if not well_formed(v):
        emit(False, "vector %d is malformed (needs string name, input and expected, and a single-line input)" % i)
        continue
    check("vector: " + v["name"], lambda: m["redact_line"](v["input"].encode("utf-8")) == v["expected"])
    check("idempotent: " + v["name"], lambda: m["redact_line"](v["expected"].encode("utf-8")) == v["expected"])
good = [v for v in vectors if well_formed(v)]
rc, got = run_cli("".join(v["input"] + "\n" for v in good).encode("utf-8"))
want = "".join(v["expected"] + "\n" for v in good).encode("utf-8")
emit(rc == 0 and got == want, "stdin filter exits 0 and reproduces every vector in order")
emit(any(all(k in v["expected"] for k in ("[redacted-token]", "[redacted-password]", "[redacted-address]")) for v in good), "a vector redacts a token, a password and an address on one line")
emit(any(len(v["input"].encode("utf-8")) > 4096 for v in good), "a vector carries an over-4096-byte line")
rc, big = run_cli(b"a" * 3000000 + b"\nok\n")
emit(rc == 0 and big == b"[truncated]\nok\n", "a multi-megabyte line is cut, the filter exits 0 and the next line survives")
with open(os.path.join(out, "results"), "w", encoding="utf-8") as f:
    f.write("\n".join(rows) + "\n")
