# shellcheck shell=bash
# shellcheck disable=SC2154

REDACT_PROGRAM='def mask: if length > 12 then .[0:4] + "…" + .[-4:] else "<redacted>" end; (if (.ACCESS_TOKEN // "") != "" then .ACCESS_TOKEN = "<redacted>" else . end) | (if (.ACCESS_TOKENS // {}) != {} then .ACCESS_TOKENS = (.ACCESS_TOKENS | map_values("<redacted>")) else . end) | (if .http?."access-token" != null then .http."access-token" = "<redacted>" else . end) | (if .pools then .pools = (.pools | map((if (.pass // "") != "" then .pass = "<redacted>" else . end) | (if (.user // "") != "" then .user = (.user | mask) else . end))) else . end)'

redact_vectors() {
    cat <<'DOCS'
{}
{"DONATION":3,"HOME_DIR":"DYNAMIC_HOME"}
{"z":1,"ACCESS_TOKEN":"tok12345","a":2}
{"ACCESS_TOKEN":""}
{"ACCESS_TOKEN":null}
{"ACCESS_TOKEN":false}
{"ACCESS_TOKENS":{"bench":"s1","api":"s2"}}
{"ACCESS_TOKENS":{}}
{"http":{"access-token":"tok","port":8080}}
{"http":{"port":8080}}
{"http":{"access-token":null}}
{"pools":[{"url":"pool1:3333","user":"worker1","pass":"secret"}]}
{"pools":[{"user":"4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD"}]}
{"pools":[{"user":"abcdefghijkl"}]}
{"pools":[{"user":"abcdefghijklm"}]}
{"pools":[{"user":"漢字テストです漢字テストです"}]}
{"pools":[{"pass":"","user":"worker1"}]}
{"pools":[{"user":"worker1"}]}
{"pools":[]}
{"ACCESS_TOKENS":["a","b"]}
{"ACCESS_TOKENS":[]}
{"pools":{"a":{"pass":"x","user":"y"}}}
{"pools":{}}
{"pools":[{"url":"a:1","user":"w1","pass":"p1"},{"url":"b:2","user":"4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD","pass":"p2secret"},{"user":"short","pass":""}]}
{"pools":{"a":{"user":"w1","pass":"p1"},"b":{"user":"4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD","pass":"p2secret"}}}
{"ACCESS_TOKEN":"tok","ACCESS_TOKENS":{"bench":"s"},"http":{"access-token":"ht"},"pools":[{"url":"p:3333","user":"walletaddr4AbCdefGHiJklMnOpQrStUvWxYz0","pass":"pw"}],"DONATION":3}
null
[1]
"s"
5
true
{bad
{"http":"str"}

{} {}
{"ACCESS_TOKEN":"first1"} {"pools":[{"user":"4AbCdefGHiJklMnOpQrStUvWxYz0123456789ABCD","pass":"p"}]}
{} 5
5 {}
{"http":"str"} {}
DOCS
}

run_redact() {
    header redact-config "$REDACT_PROGRAM"
    redact_vectors | rows redact-config plain "$REDACT_PROGRAM"
}
