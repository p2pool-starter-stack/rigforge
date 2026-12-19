# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: log-line redactor against the shared vector file (#690) =="
LR_MOD="$ROOT/util/log-redact.py"
LR_VEC="$ROOT/tests/vectors/log-redaction-vectors.json"
LR_OUT="$(mktemp -d "$SANDBOX/lr.XXXXXX")"
[ -f "$LR_MOD" ] && ok "util/log-redact.py exists (#690)" || bad "util/log-redact.py is missing" ""
[ -f "$LR_VEC" ] && ok "tests/vectors/log-redaction-vectors.json exists (#690)" || bad "log-redaction-vectors.json is missing" ""
if [ -f "$LR_MOD" ] && [ -f "$LR_VEC" ]; then
    python3 -I - "$LR_MOD" "$LR_VEC" "$LR_OUT" <<'PY' || true
import json, os, runpy, subprocess, sys

mod, vec, out = sys.argv[1:4]
m = runpy.run_path(mod)
doc = json.load(open(vec, encoding="utf-8"))
vectors = doc["vectors"]
res = open(os.path.join(out, "results"), "w", encoding="utf-8")


def emit(ok, label):
    res.write(("ok" if ok else "bad") + "\t" + label.replace("\n", " ") + "\n")


emit(bool(doc.get("note")) and len(vectors) >= 20, "vector file carries its shared-file note and at least 20 vectors")
for v in vectors:
    raw = v["input"].encode("utf-8")
    emit(m["redact_line"](raw) == v["expected"], "vector: " + v["name"])
    emit(m["redact_line"](v["expected"].encode("utf-8")) == v["expected"], "idempotent: " + v["name"])
stdin = "".join(v["input"] + "\n" for v in vectors).encode("utf-8")
got = subprocess.run([sys.executable, "-I", mod], input=stdin, capture_output=True).stdout.decode("utf-8")
want = "".join(v["expected"] + "\n" for v in vectors)
emit(got == want, "stdin filter reproduces every vector in order")
combined = [v for v in vectors if all(k in v["expected"] for k in ("[redacted-token]", "[redacted-password]", "[redacted-address]"))]
emit(bool(combined), "a vector redacts a token, a password and an address on one line")
emit(any(len(v["input"].encode("utf-8")) > 4096 for v in vectors), "a vector carries an over-4096-byte line")
big = subprocess.run([sys.executable, "-I", mod], input=b"a" * 3000000 + b"\nok\n", capture_output=True).stdout
emit(big == b"[truncated]\nok\n" or (big.endswith(b"[truncated]\nok\n") and len(big) < 4200), "a multi-megabyte line is cut and the next line survives")
res.close()
PY
    if [ -s "$LR_OUT/results" ]; then
        while IFS=$'\t' read -r lr_v lr_label; do
            if [ "$lr_v" = ok ]; then ok "$lr_label (#690)"; else bad "$lr_label (#690)" ""; fi
        done <"$LR_OUT/results"
    else
        bad "redactor harness produced no results (#690)" ""
    fi
fi
