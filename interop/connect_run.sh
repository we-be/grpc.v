#!/usr/bin/env bash
# Connect-protocol interop: connect-go clients (proto + JSON codecs) vs
# the V ConnectServer over plain HTTP/1.1.
set -euo pipefail
cd "$(dirname "$0")"

# shellcheck source=interop/script_helpers.sh
. ./script_helpers.sh
ADDR="${ADDR:-$(loopback_addr)}"
require_free "$ADDR"
command -v go >/dev/null || { echo "go toolchain required"; exit 1; }

(cd goserver && go build -o "$tmp/connectclient" ./connectclient)
"$V" -o "$tmp/vserver" vserver

"$tmp/vserver" "$ADDR" connect &
SRV=$!

wait_server "$ADDR"

"$tmp/connectclient" "http://$ADDR"
echo "connect interop OK"
