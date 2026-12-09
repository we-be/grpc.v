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

## [0.5.3] - 2026-12-08

The last release. V 0.5.3 and later ship `net.grpc` in the standard library;
development of this library stops here.

### Changed
- Built and tested against protobuf.v 1.5.1 (was 1.5.0). Its generator no longer
  leaves an unused binding for an `optional bool`, which did not build with
  `-prod`; the conformance stubs are regenerated.

## [0.5.2] - 2026-12-08

### Added
- **The client returns typed error details.** A failed call's
  `StatusError.status.details` now holds what the server sent in
  `grpc-status-details-bin` (base64 of a `google.rpc.Status`, padded or not),
  so the details `GrpcServer` writes reach a caller of `Client`. grpc-status
  and grpc-message still decide the outcome: a trailer that is repeated,
  malformed, longer than 64 KiB, or that carries another status code is
  ignored. Client conformance goes from 45 to 79 of 101.

## [0.5.1] - 2026-12-07

### Changed
- **Requires protobuf.v 1.5.0; regenerate stubs.** The committed stubs are
  regenerated with it: decoding a message is 10 to 17 % faster (a repeated
  field reserves its run of elements in one allocation, and a string map key
  is no longer allocated twice). Nothing in grpc.v's own API changed.

## [0.5.0] - 2026-12-07

Hardening release: the fixes from a full review of 0.4.0 (client, both
servers, examples, CI). Defaults changed in ways callers will notice; read
**Changed**. Requires V 0.5.3 and protobuf.v 1.4.0: **regenerate stubs**.

### Security
- **The client validates the server certificate.** `net.http`'s defaults
  were left in place, so no certificate was ever checked. New options
  `grpc.ca_file` (a private CA or self-signed certificate) and
  `grpc.client_cert` (mutual TLS); `Client.options` applies options to every
  call.
- **The client follows no redirect and sends a call once.** A 3xx used to be
  followed with the body and metadata, and a failed call was resent up to
  five times after the server had run it.
- **An `http://` `base_url` is refused, and so is a reply that is not
  HTTP/2.** Cleartext sent the call as HTTP/1.1, and an HTTP/1.1 answer could
  read as a gRPC success.
- **A method path cannot re-point the call** (`@host/...`), and call
  metadata cannot set `host`, framing headers, `grpc-` control keys or
  pseudo-headers.
- **Responses are capped while they arrive** (`grpc.max_receive_bytes`,
  default one maximum-size message), a content-encoded reply is refused, and
  inflation is capped: a compressed bomb no longer fills memory.
- **Exactly one `grpc-status` is required**; a leading `0` no longer masks
  the trailer's failure.
- **The client's deadline bounds the whole call**, connect and TLS handshake
  included, not just idle time between frames.
- **Text from a peer is cleaned** before it lands in a `StatusError`:
  control bytes and invalid UTF-8 become U+FFFD.
- **Both servers cap a request message at 4 MiB by default**
  (`max_receive_bytes`), `ConnectServer` refuses an oversized body before
  reading it, a frame count is bounded (`grpc.max_frames`), and `GrpcServer`
  no longer serves HTTP/1.1 (505), which had no body cap.
- **A handler panic is answered `internal`** instead of taking the process
  down.
- **Generated decoders are bounded**: with protobuf.v 1.4.0, deep nesting is
  an error instead of a stack overflow, repeated message fields merge in
  linear time, and nested `Any` JSON is depth-limited.
- **`ConnectServer` checks the `Host` header.** Bound to loopback it answers
  only local names (421 otherwise), which closes DNS rebinding from a
  browser; `allowed_hosts` lists others.
- **Handlers cannot set transport or protocol headers**, and `ctx.peer` comes
  from the socket, not from a header a client can send.
- **Error messages sent to a peer are bounded** (8 KiB) and kept valid
  UTF-8, so a reflected message cannot break the status encoding.
- **The examples lock their stores, cap what they retain, and listen on
  127.0.0.1** by default.

### Added
- **Server deadlines.** `grpc-timeout` and `connect-timeout-ms` become
  `ctx.deadline`, with `ctx.remaining_timeout()`, `ctx.deadline_exceeded()`
  and `ctx.check_deadline()!`. An expired request is not dispatched
  (Connect: HTTP 504) and a late result is `deadline_exceeded`; a running
  handler is not interrupted.
- **Transport settings on both servers**: read, write, accept and
  TLS-handshake timeouts, worker count, keep-alive requests, with V's
  defaults.
- **TLS on `ConnectServer`** (`cert`, `cert_key`).
- **`ctx.peer` and `ctx.authority`.**
- **The conformance suite runs in client mode** against `Client`
  (`interop/conformance/client_run.sh`): 45 of 101, every gap listed with
  its reason.

### Changed
- **Self-signed and private-CA servers need `grpc.ca_file`**, since the
  client now validates.
- **`grpc-status` wins over the HTTP status**; the HTTP mapping is used only
  when there is no `grpc-status`.
- **`Reply.metadata` keys are lower-cased and merged**, and transport and
  `grpc-` headers are no longer in it.
- **`grpc.timeout(d)` with `d <= 0` fails `deadline_exceeded` unsent** (it
  meant no deadline). `grpc-timeout` rounds up.
- **Every failed call returns a `StatusError`**: a bad frame is `internal`,
  an oversized one `resource_exhausted`, refused metadata `internal`.
- **A unary reply with no or several messages is `unimplemented`** (was
  `internal`), a compressed reply is `internal` (was `unimplemented`), and a
  reply in another gRPC codec (`application/grpc+json`) is refused.
- **`max_receive_bytes` defaults to 4 MiB on both servers** (was unlimited);
  set 0 for the old behaviour.
- **A malformed Connect request body is `invalid_argument`** (was
  `internal`), with regenerated stubs.
- **`ConnectServer` is stricter about requests**: an unsupported
  `connect-protocol-version` or charset, a media type that only shares a
  prefix, and a non-POST method (now with `Allow: POST`) are refused.
- **An oversized frame is `resource_exhausted`** on the server (was
  `internal`).
- **Connect conformance is 81 of 88** on V 0.5.3, whose HTTP/1.1 server
  rejects chunked request bodies before dispatch; the 7 cases are listed in
  `interop/conformance/known_failing.txt`. gRPC stays 64 of 64.
- **CI pins everything it builds from**: V and its bootstrap by commit,
  protobuf.v and leveldb by commit, actions by SHA, Go tools by version.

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
