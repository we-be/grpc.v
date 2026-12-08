#!/usr/bin/env bash
# Compare formatter output without erasing whitespace inside literals/comments.
set -euo pipefail
cd "$(dirname "$0")/.."
V="${V:-v}"
VMODULES="${VMODULES:-$HOME/.vmodules}"
pbgen="$VMODULES/protobuf/cmd/vpbgen"
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

compare_v() {
  cp "$2" "$tmp/committed.v"
  cp "$1" "$tmp/fresh.v"
  "$V" fmt -w "$tmp/committed.v" "$tmp/fresh.v" >/dev/null
  diff -u "$tmp/committed.v" "$tmp/fresh.v"
}
check() {
  "$V" run "$pbgen" -m main -json \
    -o "$tmp/$3_pb.v" -grpc "$tmp/$3_grpc.v" "$1" >/dev/null
  for suf in pb grpc; do
    compare_v "$tmp/$3_${suf}.v" "$2/$3_${suf}.v"
  done
}
check examples/kv/kv.proto examples/kv kv
check examples/kvd/kvd.proto examples/kvd kvd
check examples/registry/registry.proto examples/registry registry
"$V" run "$pbgen" -m main -json -I interop/conformance/proto \
  -o "$tmp/conformance_pb.v" interop/conformance/proto/harness_entry.proto >/dev/null
"$V" run "$pbgen" -m main -json -I interop/conformance/proto \
  -grpc "$tmp/conformance_grpc.v" interop/conformance/proto/connectrpc/conformance/v1/service.proto >/dev/null
for suf in pb grpc; do
  compare_v "$tmp/conformance_${suf}.v" "interop/conformance/conformance_${suf}.v"
done

# Match the recorded generator versions rather than normalizing away differences.
command -v protoc >/dev/null
# the stubs record protoc's version; CI pins it, a local protoc may differ
recorded=$(sed -n 's|^//[[:space:]]*protoc[[:space:]]*v[0-9]*\.\([0-9.]*\)$|\1|p' interop/goserver/kv/kv.pb.go)
if [ -z "${CI:-}" ] && [ "$(protoc --version)" != "libprotoc $recorded" ]; then
  echo "generated V code up to date; Go stubs not compared ($(protoc --version), recorded $recorded)"
  exit 0
fi
for tool in protoc-gen-go protoc-gen-go-grpc protoc-gen-connect-go; do
  command -v "$tool" >/dev/null || { echo "$tool required" >&2; exit 1; }
done
protoc -I examples/kv --go_out="$tmp" --go_opt=module=example.com/kvserver \
  --go-grpc_out="$tmp" --go-grpc_opt=module=example.com/kvserver \
  --connect-go_out="$tmp" --connect-go_opt=module=example.com/kvserver examples/kv/kv.proto
for file in kv/kv.pb.go kv/kv_grpc.pb.go kv/kvconnect/kv.connect.go; do
  diff -u "interop/goserver/$file" "$tmp/$file"
done
echo "generated code up to date"
