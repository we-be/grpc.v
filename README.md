# grpc.v

> [!NOTE]
> **This library is no longer developed.** V 0.5.3 and later ship a gRPC client
> and server in the standard library (`net.grpc`), and new work belongs there.
> What this library does that the standard one does not yet is being raised
> upstream, one issue at a time. The code and the releases stay available; the
> last release is 0.5.3.

[![CI](https://github.com/we-be/grpc.v/actions/workflows/ci.yml/badge.svg)](https://github.com/we-be/grpc.v/actions/workflows/ci.yml)

Native gRPC for V, with [Connect](https://connectrpc.com) for reach. Built on
[protobuf.v](https://github.com/we-be/protobuf.v). Write a `.proto`; `vpbgen`
generates a typed client and a server you plug a handler into. Framing, status
codes, trailers, and JSON are handled.

- **Native gRPC server**: real gRPC over HTTP/2 (TLS via ALPN, or cleartext
  h2c), status in trailers, unary + buffered streaming. Proven against live
  grpc-go.
- **gRPC client**: real gRPC over HTTP/2 and TLS with the server certificate
  validated, proven against a live grpc-go server.
- **Connect server**: the same service over HTTP/1.1 in proto and JSON, for
  browsers, connect clients, and curl. Proven against connect-go and the
  official Connect conformance suite, whose gRPC cases also run against the
  native server.
- **Generated glue**: `<Service>Client`, a `<Service>Handler`, and dispatch,
  from `vpbgen -grpc`.
- **Typed errors**: `StatusError` with a gRPC/Connect code and a decoded message.
- **Limits by default**: message size caps, transport timeouts, contained
  handler panics, and generated decoders that bound nesting and merge cost.

Native HTTP/2 gRPC is the design center. Connect is a compatibility transport
(a browser `fetch` can't read h2 trailers, so it can't speak raw gRPC), not the
focus.

## Requirements

grpc.v needs **V 0.5.3**: [`.v-version`](.v-version) holds that release's
commit, which is what CI builds via [`.github/setup-v.sh`](.github/setup-v.sh).
Earlier V lacks the HTTP/2 response trailers, h2c and bounded request parsing
the servers rely on. Messages and stubs come from
[protobuf.v](https://github.com/we-be/protobuf.v) **1.5.1**, the release this
one is tested against; older stubs must be regenerated.

## Setup

```sh
git clone --branch v1.5.1 https://github.com/we-be/protobuf.v ~/.vmodules/protobuf
git clone --branch v0.5.3 https://github.com/we-be/grpc.v ~/.vmodules/grpc
```

```proto
// echo.proto
syntax = "proto3";
package echo;
message Msg { string text = 1; }
service Echo { rpc Say (Msg) returns (Msg); }
```

```sh
v run ~/.vmodules/protobuf/cmd/vpbgen -m main -o echo_pb.v -grpc echo_grpc.v echo.proto
```

## Server

`vpbgen -grpc` emits an `EchoHandler` interface and an `EchoService` dispatch
struct. Implement it, mount it, serve:

```v
struct Handlers {}

fn (mut h Handlers) say(mut ctx grpc.ServerContext, req Msg) !Msg {
	return Msg{ text: 'you said: ${req.text}' }
}

fn main() {
	// gRPC over TLS; leave cert and cert_key out for cleartext h2c
	mut srv := grpc.GrpcServer{
		addr:     'localhost:50051'
		cert:     'server.crt'
		cert_key: 'server.key'
	}
	srv.mount(EchoService{ h: Handlers{} })
	srv.listen_and_serve()!
}
```

grpc-go, grpcurl, and connect clients reach it directly. `ctx` reads request
metadata, the peer address and the call's deadline, and sets response
headers, trailers, and typed error details.

## Client

```v
mut client := EchoClient{
	c: grpc.Client{
		base_url: 'https://localhost:50051'
		// trust a private CA or a self-signed certificate; leave out for a public one
		options:  [grpc.ca_file('server.crt')]
	}
}
reply := client.say(Msg{ text: 'hello' })!
println(reply.msg.text)
```

Every call returns `grpc.Reply[T]{ msg, metadata }`. Per-call options compose:
`client.say(req, grpc.timeout(d), grpc.header(k, v))`; `Client.options` holds
options applied to every call. Every failed call returns a
`grpc.StatusError`; its `status.details` holds the typed error details the
server sent. The client speaks h2 over TLS only, so `base_url` must be
`https://`, and it validates the server certificate: `grpc.ca_file` trusts a
private CA, `grpc.client_cert` presents a client certificate.

## Streaming

Buffered. A server-streaming handler returns `![]Resp` (the client gets
`Reply[[]Resp]`); a client-streaming handler takes `[]Req`. Each rides one HTTP
request carrying multiple gRPC frames, so it fits finite streams and inherits
the request-body cap. Bidirectional and true incremental streaming wait on an
upstream `net.http` streaming-handler API.

## Connect (compatibility)

The same `EchoService` mounts on `grpc.ConnectServer` for HTTP/1.1 in proto and
JSON, what browsers (connect-es), connect-go, and curl use:

```v
mut srv := grpc.ConnectServer{ addr: ':8080' }
srv.mount(EchoService{ h: Handlers{} })
srv.listen_and_serve()!
```

Set `cert` and `cert_key` to serve HTTPS. Bound to a loopback address the
server answers only local `Host` names; `allowed_hosts` lists any others.

Add `-json` to `vpbgen` for the JSON codec:

```sh
curl -X POST localhost:8080/echo.Echo/Say \
  -H 'content-type: application/json' -d '{"text":"hi"}'
```

## Scope and limitations

What the 1.0 surface covers, and what it deliberately leaves out:

- **Streaming is buffered.** Server- and client-streaming carry the whole
  stream in one HTTP request and response (`![]Resp`, `[]Req`), so they fit
  finite streams. `vpbgen` skips bidirectional rpcs, leaving a comment in their
  place. Bidi and incremental streaming wait on an upstream `net.http`
  streaming-handler API.
- **Connect is unary.** `ConnectServer` serves unary rpcs over HTTP/1.1, proto
  and JSON, POST only (no Connect GET). A streaming rpc is not routed there: it
  answers 404 `unimplemented`. Serve streaming over `GrpcServer`.
- **No compression.** The client sends uncompressed and fails a compressed
  response `internal`. `GrpcServer` answers a compressed request with
  `unimplemented` and `grpc-accept-encoding: identity`; `ConnectServer`
  answers a non-identity `content-encoding` with `unimplemented`.
- **Size caps.** Both servers cap a request message at `max_receive_bytes`,
  4 MiB by default (`resource_exhausted`; 0 removes the limit).
  `ConnectServer` refuses a body over twice that with 413 before reading it.
  V's HTTP/2 server refuses a request body over 8 MiB with
  `RST_STREAM(REFUSED_STREAM)`, not a status, which bounds every `GrpcServer`
  request, a buffered client stream included; `GrpcServer` answers anything
  that is not HTTP/2 with 505. A gRPC frame over 32 MiB
  (`grpc.max_frame_len`) or a body of more than 65536 frames
  (`grpc.max_frames`) is rejected by the client and by `GrpcServer`. The
  client stops a response that passes `grpc.max_receive_bytes(n)` while it
  arrives; the default is one maximum-size message.
- **Timeouts and workers.** Both servers expose V's transport settings with
  V's defaults: 30 s read, write, accept and TLS-handshake timeouts, one
  worker per core, 100 requests per kept-alive connection. Size them for
  your load.
- **Deadlines are cooperative.** A request's `grpc-timeout` or
  `connect-timeout-ms` becomes `ctx.deadline`. A request that arrives
  expired is not dispatched and a result that comes back late is
  `deadline_exceeded`, but a running handler is not interrupted: long
  handlers call `ctx.check_deadline()!`. On the client, `grpc.timeout(d)`
  bounds the whole call; a timeout of zero or less fails without sending.
- **Handlers.** A panic in a handler is answered `internal` and the server
  keeps running. Error messages sent to a peer are cut at 8 KiB with control
  bytes replaced.
- **Metadata.** Keys the transport or the protocol owns (`host`,
  `content-length`, `te`, anything starting with `grpc-` or `:`) are dropped
  from call metadata and from what a handler sets. `Reply.metadata` keys are
  lower-cased; V's HTTP/2 client merges response headers and trailers into
  that one set.
- **Transports.** `GrpcServer` serves TLS (ALPN h2) or cleartext h2c.
  `ConnectServer` serves HTTP/1.1, plaintext or TLS. The `Client` speaks h2
  over TLS only: an `http://` target is refused, a redirect is an error, a
  call is sent once, and a reply that did not arrive on HTTP/2 is
  `unavailable`. Calls cannot be cancelled.
- **V's HTTP stack is young.** grpc.v sets every limit `net.http` offers,
  but some resource use inside V's HTTP/2 and TLS code has no setting to
  bound it, and the servers have no mutual TLS or cipher controls. Put a
  hardened proxy in front of a server that faces a hostile network.
- **V 0.5.3.** See [Requirements](#requirements).
- **Platforms.** CI runs Linux and macOS, but the conformance suite and the
  grpc-go-client-vs-`GrpcServer` leg are Linux-only: on macos/arm64, V's
  `http.Server` corrupts request bytes under its request loop.

## Stability

Pre-1.0 (**0.x**). Wire behavior (framing, trailers, Connect, status codes,
error details) is proven against grpc-go, connect-go, and the official
[Connect conformance suite](interop/conformance), and is stable. The V API is
still converging and may break in any 0.x release. See
[CHANGELOG.md](CHANGELOG.md), and [ROADMAP.md](ROADMAP.md) for the road to 1.0.

## Examples

- [examples/registry](examples/registry): a native gRPC feature tour leaning on
  protobuf.v's richer schema (maps, `Timestamp`/`Duration`, `Any`, an
  `allow_alias` enum, recursion). Handler, client, and codecs all generated.
- [examples/kvd](examples/kvd): etcd-lite over
  [vlang/leveldb](https://github.com/vlang/leveldb), served via Connect for the
  curl/JSON demo. `smoke.sh` drives it with curl and restarts mid-run to prove
  on-disk persistence.

Both are demos with no authentication; they listen on 127.0.0.1 unless given
another address.

## What's proven

CI runs six live interop suites against reference implementations on every push:

| suite | what it proves |
|---|---|
| [`interop/grpc_run.sh`](interop) | a real grpc-go client vs the V `GrpcServer` over h2c (unary, server-streaming, client-streaming) |
| [`interop/run.sh`](interop) | the V client vs a real grpc-go server over TLS/h2 |
| [`interop/connect_grpc_run.sh`](interop) | the same client assertions vs a connect-go server over TLS/h2 |
| [`interop/connect_run.sh`](interop) | connect-go clients vs the V `ConnectServer`, both codecs |
| [`interop/conformance/run.sh`](interop/conformance) | the official Connect conformance suite in server mode: gRPC over h2c vs `GrpcServer` (64/64) and Connect vs `ConnectServer` (81/88; the other 7 send chunked request bodies, which V 0.5.3's HTTP/1.1 server rejects) |
| [`interop/conformance/client_run.sh`](interop/conformance) | the same suite in client mode vs the V `Client` over TLS/h2: 79 of 101, the gaps listed with reasons in [`known_failing_client.txt`](interop/conformance/known_failing_client.txt) (metadata on errors, cancellation) |

Generated `*_pb.v`/`*_grpc.v` are checked in;
[`interop/check_generated.sh`](interop) fails CI on drift.

## Development

```sh
v test .
interop/grpc_run.sh   # needs a go toolchain for the reference peers
```

## License

MIT
