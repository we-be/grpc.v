#!/usr/bin/env bash
# Live interop: V unary client vs a real grpc-go server over TLS/h2.
#   1. self-signed localhost cert (generated once, gitignored)
#   2. build + start the Go server
#   3. run the V client's assertions against it
set -euo pipefail
cd "$(dirname "$0")"

# shellcheck source=interop/script_helpers.sh
. ./script_helpers.sh
ADDR="${ADDR:-$(loopback_addr)}"
require_free "$ADDR"
command -v go >/dev/null || { echo "go toolchain required"; exit 1; }

# shellcheck source=interop/certs.sh
. ./certs.sh
ensure_certs

(cd goserver && go build -o "$tmp/kvserver" .)

"$tmp/kvserver" -addr "$ADDR" -cert "$tmp/certs/server.crt" -key "$tmp/certs/server.key" &
SRV=$!

wait_server "$ADDR"

"$V" run vclient "https://localhost:${ADDR##*:}" "$tmp/certs/server.crt"
