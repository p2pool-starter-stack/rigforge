# shellcheck shell=bash disable=SC1090,SC2034,SC2329
echo "== unit: log-line redactor against the shared vector file (#690) =="
LR_MOD="$ROOT/util/log-redact.py"
LR_VEC="$ROOT/tests/vectors/log-redaction-vectors.json"
LR_OUT="$(mktemp -d "$SANDBOX/lr.XXXXXX")"
[ -f "$LR_MOD" ] && ok "util/log-redact.py exists (#690)" || bad "util/log-redact.py is missing" ""
[ -f "$LR_VEC" ] && ok "tests/vectors/log-redaction-vectors.json exists (#690)" || bad "log-redaction-vectors.json is missing" ""
if ! command -v python3 >/dev/null 2>&1; then
    if [ -n "${RIGFORGE_KCOV:-}" ]; then
        echo "  skipped: the kcov image has no python3 and kcov measures Bash only, so the redactor vectors run in the main suite (#690)"
    else
        bad "python3 is required to run the redactor vectors (#690)" ""
    fi
elif [ -f "$LR_MOD" ] && [ -f "$LR_VEC" ]; then
    lr_rc=0
    python3 -I "$ROOT/tests/test-log-redact.py" "$LR_MOD" "$LR_VEC" "$LR_OUT" 2>"$LR_OUT/err" || lr_rc=$?
    if [ "$lr_rc" -eq 0 ]; then ok "redactor harness ran to completion (#690)"; else bad "redactor harness exited $lr_rc (#690)" "$(tail -n 3 "$LR_OUT/err" 2>/dev/null)"; fi
    if [ -s "$LR_OUT/results" ]; then
        while IFS=$'\t' read -r lr_v lr_label; do
            if [ "$lr_v" = ok ]; then ok "$lr_label (#690)"; else bad "$lr_label (#690)" ""; fi
        done <"$LR_OUT/results"
    else
        bad "redactor harness produced no results (#690)" "$(tail -n 3 "$LR_OUT/err" 2>/dev/null)"
    fi
fi
