#!/usr/bin/env bash
# The official Connect conformance suite (connectrpc.com/conformance) in
# client mode: the runner's reference servers against grpc.Client, driven
# through client/main.v as gRPC over TLS and HTTP/2 (config_client.yaml).
# Generates the client-protocol types from the vendored protos, builds the
# client-under-test, and runs the cases. Documented gaps live in
# known_failing_client.txt — the runner REQUIRES those to fail, so a gap we
# quietly fix trips CI until we delete its line.
set -euo pipefail
cd "$(dirname "$0")"

V="${V:-v}"
VMODULES="${VMODULES:-$HOME/.vmodules}"
pbgen="$VMODULES/protobuf/cmd/vpbgen"
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
cp client/*.v "$tmp/"
"$V" run "$pbgen" -m main -I proto -o "$tmp/client_compat_pb.v" \
  proto/connectrpc/conformance/v1/client_compat.proto >/dev/null
"$V" -o "$tmp/conf-client" "$tmp"

runner="${CONNECTCONFORMANCE:-$(command -v connectconformance || true)}"
[ -n "$runner" ] || { echo "connectconformance v1.0.5 required" >&2; exit 1; }
"$runner" --mode client --conf config_client.yaml \
  --known-failing @known_failing_client.txt -- "$tmp/conf-client"
echo "gRPC client conformance OK"
