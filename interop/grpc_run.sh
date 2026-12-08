#!/usr/bin/env bash
# Live interop, the reverse of run.sh: a real grpc-go client vs the V native
# GrpcServer over cleartext h2c. Requires a V toolchain with server-side HTTP/2
# response-trailer support (vlang/v#28066) — set V=/path/to/v to point at it.
set -euo pipefail
cd "$(dirname "$0")"

# shellcheck source=interop/script_helpers.sh
. ./script_helpers.sh
ADDR="${ADDR:-$(loopback_addr)}"
require_free "$ADDR"
command -v go >/dev/null || { echo "go toolchain required"; exit 1; }

# V server in native gRPC mode + the grpc-go client
"$V" -o "$tmp/vgrpcserver" ./vserver
(cd goserver && go build -o "$tmp/grpcclient" ./grpcclient)

"$tmp/vgrpcserver" "$ADDR" grpc &
SRV=$!

wait_server "$ADDR"

"$tmp/grpcclient" "$ADDR"
