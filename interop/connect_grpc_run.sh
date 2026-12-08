#!/usr/bin/env bash
# Live interop: the V gRPC client vs a connect-go server over TLS/h2.
# connect-go answers the gRPC protocol on the same handler, so this runs the
# identical vclient assertions as run.sh against a second, independent
# implementation of the wire story.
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

(cd goserver && go build -o "$tmp/connectserver" ./connectserver)

"$tmp/connectserver" -addr "$ADDR" -cert "$tmp/certs/server.crt" -key "$tmp/certs/server.key" &
SRV=$!

# a bare TCP probe against a TLS port makes the Go server log one benign
# "TLS handshake error ... EOF" — that line is the readiness check, not a failure
wait_server "$ADDR"

"$V" run vclient "https://localhost:${ADDR##*:}" "$tmp/certs/server.crt"
