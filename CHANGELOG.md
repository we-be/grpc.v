# Changelog

All notable changes to grpc.v are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/).

## Stability

grpc.v is pre-1.0 (**0.x**). The **wire behavior** — gRPC framing, the Connect
protocol, status-code mapping, and error details — is production-solid, proven
against grpc-go, connect-go, and the official Connect conformance suite, and is
not expected to change. The **V API surface** is still converging and may break
in any 0.x release. The native gRPC server landed in 0.3.0 and is proven
against grpc-go and the official conformance suite's gRPC cases; 1.0 is the
API freeze (roadmap: [ROADMAP.md](ROADMAP.md), from issue #1).

## [Unreleased]

### Removed
- **`percent_encode` and `percent_decode` are no longer public.** They are
  the `grpc-message` codec the client and `GrpcServer` apply themselves;
  nothing outside the module calls them, so they leave the 1.0 surface
  (Gate 4 review).

## [0.4.0] - 2026-11-16

### Added
- **The official conformance suite runs against `GrpcServer`** — gRPC over
  h2c, unary, proto — alongside the Connect run (`interop/conformance/run.sh`,
  `config_grpc.yaml`): 64/64.
- **Typed error details over native gRPC.** A `StatusError` with details now
  rides as a `grpc-status-details-bin` trailer (a base64 `google.rpc.Status`,
  unpadded as grpc-go emits it), so grpc-go and connect-go clients see them.
  Connect already carried details in its error JSON.
- **Request size limits.** `ConnectServer.max_receive_bytes` and
  `GrpcServer.max_receive_bytes` reject a request message over the limit with
  `resource_exhausted` before any handler runs (Connect: HTTP 429). 0, the
  default, means no limit. Connect conformance is now 88/88.

### Changed
- **A unary rpc sent zero or several request messages is `unimplemented`**
  (was `invalid_argument`), as connect-go answers it and the conformance suite
  expects — the generated `grpc_call` dispatch, regenerated from protobuf.v's
  `vpbgen -grpc`.
- `GrpcServer` answers what the gRPC spec asks for on a request it cannot
  serve: a non-gRPC content-type gets a plain **HTTP 415** (was a gRPC-framed
  `internal`), a codec other than proto (`application/grpc+json`, …) is
  `unimplemented`, an unsupported `grpc-encoding` is `unimplemented` with
  `grpc-accept-encoding: identity` on the reply, and a frame flagged
  compressed under identity encoding is `internal` (was `unimplemented`).

### Fixed
- **The client speaks HTTP/2 on current V.** `net.http` now offers `h2` over
  TLS only when a request opts in, so the client sets `enable_http2` — without
  it every call went out as HTTP/1.1 and failed. CI pins V ee35432ff0.
- `canceled` passes conformance: V's `http.Server` now sends HTTP 499 for
  `canceled`, so that case left the known-failing list.

### Notes
- **Needs protobuf.v ≥ 1.3.0.** The checked-in stubs are regenerated with its
  `vpbgen` and call its new 32-bit wire helpers (`protobuf.int32_wire`).

## [0.3.0] - 2026-08-11

### Added
- **Native gRPC server** (`GrpcServer`): real gRPC over HTTP/2 — TLS via ALPN,
  or cleartext h2c on a plain listener — with 5-byte message framing and the
  terminal status in HTTP/2 trailers. Drives the same generated dispatch as
  `ConnectServer`, so one service is served over either transport unchanged.
  Proven against a real grpc-go client (v1.83.0) over h2c — unary,
  server-streaming, and client-streaming: success bodies, Trailers-Only errors,
  a percent-encoded `grpc-message`, the status-code table, and leading vs
  trailing metadata all round-trip (`interop/grpc_run.sh`,
  `interop/goserver/grpcclient`).
- **Buffered streaming** (server- and client-streaming). A server-streaming rpc
  materializes its whole response into the body as multiple gRPC frames; a
  client-streaming rpc consumes the whole buffered request. Generated stubs
  return `Reply[[]Resp]` / take `[]Req`; the client gains
  `server_stream`/`client_stream` (with `RawStreamReply`), and the generated
  `<Name>Service` a `grpc_call` message-list dispatch. Needs **protobuf.v ≥ 1.3.0**.
- `percent_encode` for writing the `grpc-message` trailer (inverse of the
  existing `percent_decode`).

### Notes
- **grpc.v now tracks V master.** The native gRPC server needs server-side
  HTTP/2 response trailers + h2c (vlang/v#28066), not yet in a tagged V release;
  CI builds against master via `setup-v`'s `check-latest`. The `ConnectServer`
  alone still builds on stable V.
- **Streaming is buffered, not incremental** — one POST each way, so it fits
  finite streams and inherits the server's 8 MiB request-body cap. True
  incremental delivery and **bidirectional** streaming need an upstream
  net.http streaming-handler API.

## [0.2.0] - 2026-08-10

### Added
- **Per-call options** (the Go-gRPC idiom): `client.rpc(req, grpc.timeout(d),
  grpc.header(k, v))`, with client-side deadline enforcement (surfaced as
  `deadline_exceeded`) and request/response metadata. Every generated stub
  returns `grpc.Reply[T]{ msg, metadata }`.
- **Server-side handler context** (`grpc.ServerContext`): handlers read request
  metadata and set response headers, trailers, and typed error details
  (`Status.details`). Connect unary trailers ride as `Trailer-`-prefixed
  response headers, so this works on V's HTTP/1.1 server today.
- **Official Connect conformance** wired into CI (`interop/conformance/`):
  Connect / unary / both codecs, 85/88 passing with the gaps enumerated in
  `known_failing.txt`. Runs on Linux; macos/arm64 is deferred pending an
  upstream V fix (`http.Server` corrupts request bytes under its request loop
  on arm64 — reproduced and isolated to the V stdlib, not grpc.v/json2).
- Frame-decoder fuzzing and adversarial server tests.

### Changed
- **Metadata is multi-valued on both sides** (`map[string][]string`) — HTTP
  metadata keys may repeat. `grpc.header()` now appends rather than replaces;
  `ServerContext` has `set_header`/`add_header` (and `_trailer`) plus `header()`
  (first value) and `headers()` (all). This resolves the earlier client/server
  asymmetry.
- Generated server glue threads a `mut ctx grpc.ServerContext` through the
  handler and dispatch — needs **protobuf.v ≥ 1.2.0** (1.2.1 recommended).

### Fixed
- Connect error-detail `value` is now unpadded base64 (the spec's
  `RawStdEncoding`); the code→HTTP status table matches connect-go exactly
  (`deadline_exceeded` → 504, `failed_precondition` → 400); an unrecognized
  procedure returns HTTP 404 (routing miss) with code `unimplemented`.
- A remote-DoS crash in the Connect JSON codec (a hostile bare-scalar/empty
  body panicking V's json2) — fixed upstream in protobuf.v 1.1.1, found by this
  repo's fuzzing.

## [0.1.0] - 2026-08-08

First release: a unary gRPC **client** (proven against grpc-go over TLS/HTTP-2)
and a Connect unary **server** (proto *and* JSON codecs, proven against
connect-go), with typed clients, handler interfaces, and dispatch generated by
protobuf.v's `vpbgen -grpc`. Includes the kvd etcd-lite dogfood over
vlang/leveldb.
