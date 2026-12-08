#!/usr/bin/env bash
# JSON codec smoke, including a restart to prove persistence.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=interop/script_helpers.sh
. ../../interop/script_helpers.sh
data="$tmp/db"
bin="$tmp/kvd"
ADDR="${ADDR:-$(loopback_addr)}"
"$V" -o "$bin" . >/dev/null
start() {
  require_free "$ADDR"
  "$bin" "$data" "$ADDR" &
  SRV=$!
  wait_server "$ADDR"
}
call() {
  curl --fail --max-time 10 -sS -X POST "http://$ADDR/kvd.KVD/$1" \
    -H 'content-type: application/json' -d "$2"
}
expect() {
  [ "$1" = "$2" ] || { echo "FAIL $3: got $1, want $2" >&2; exit 1; }
}
start
expect "$(call Put '{"key":"aGk=","value":"d29ybGQ="}')" '{}' 'first put'
expect "$(call Put '{"key":"aGk=","value":"eA=="}')" '{"replaced":true}' 'second put'
expect "$(call Get '{"key":"aGk="}')" '{"found":true,"value":"eA=="}' 'get'
expect "$(call Get '{"key":"bm8="}')" '{}' 'miss'
expect "$(call Put '{"key":"YQ==","value":"MQ=="}')" '{}' 'put a'
expect "$(call Put '{"key":"Yg==","value":"Mg=="}')" '{}' 'put b'
expect "$(call Range '{"limit":2}')" '{"kvs":[{"key":"YQ==","value":"MQ=="},{"key":"Yg==","value":"Mg=="}],"more":true}' 'range limit'
expect "$(call Range '{"start":"YQ==","end":"Yg=="}')" '{"kvs":[{"key":"YQ==","value":"MQ=="}]}' 'range window'
expect "$(call Delete '{"key":"YQ=="}')" '{"existed":true}' 'delete'
expect "$(call Get '{"key":"YQ=="}')" '{}' 'deleted gone'
status=$(curl --max-time 10 -sS -o "$tmp/error.json" -w '%{http_code}' \
  -X POST "http://$ADDR/kvd.KVD/Put" -H 'content-type: application/json' -d '{"key":""}')
expect "$status" 400 'empty key status'
# The JSON message is descriptive; only the error code is part of this check.
python3 - "$tmp/error.json" <<'PY'
import json, sys
assert json.load(open(sys.argv[1]))['code'] == 'invalid_argument'
PY
kill "$SRV"
wait "$SRV" 2>/dev/null || true
SRV=
start
expect "$(call Get '{"key":"aGk="}')" '{"found":true,"value":"eA=="}' 'get after restart'
echo 'kvd smoke OK'
