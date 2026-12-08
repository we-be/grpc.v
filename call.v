module grpc

import time

// Per-call configuration for a unary RPC, applied via functional options
// (the Go-gRPC idiom): `client.method(req, grpc.timeout(d), grpc.header(k, v))`.
// Options compose left-to-right over the client's defaults; later ones win.

// CallOption mutates the resolved config for one call.
pub type CallOption = fn (mut c CallConfig)

// CallConfig is the config for a single call after the client defaults and
// every CallOption have been applied. Metadata is multi-valued (a header key
// may repeat), mirroring the server's ServerContext.
pub struct CallConfig {
pub mut:
	timeout     time.Duration       // deadline for the call; 0 = none unless timeout_set
	timeout_set bool                // timeout() was applied, so a timeout <= 0 has already passed
	metadata    map[string][]string // request headers (metadata) sent with the call
	ca_file     string              // PEM CA certificate(s) trusted in place of the system store
	cert_file   string              // PEM client certificate, for servers that require mutual TLS
	key_file    string              // PEM private key for cert_file
	// max_receive_bytes caps the response body, checked as it arrives; 0 = no limit
	max_receive_bytes int = default_max_receive_bytes
}

// default_max_receive_bytes admits one maximum-size message.
const default_max_receive_bytes = int(max_frame_len) + frame_header_len

// timeout sets a deadline: a `grpc-timeout` header for the server plus a
// matching client-side bound on the whole call, surfaced as
// `deadline_exceeded`. A deadline of zero or less has already passed, so the
// call fails that way without being sent.
pub fn timeout(d time.Duration) CallOption {
	return fn [d] (mut c CallConfig) {
		c.timeout = d
		c.timeout_set = true
	}
}

// header appends one request header (metadata entry) to the call; calling it
// again with the same key adds another value rather than replacing. Keys the
// transport owns (host, content-length, te, grpc-timeout, ...) are dropped.
pub fn header(key string, value string) CallOption {
	return fn [key, value] (mut c CallConfig) {
		c.metadata[key] << value
	}
}

// metadata appends several request headers to the call at once.
pub fn metadata(kvs map[string][]string) CallOption {
	return fn [kvs] (mut c CallConfig) {
		for k, vals in kvs {
			c.metadata[k] << vals
		}
	}
}

// ca_file trusts the PEM CA certificate(s) at path in place of the system
// store — how a private-CA or self-signed server is reached with the
// certificate still verified. Usually set once in Client.options.
pub fn ca_file(path string) CallOption {
	return fn [path] (mut c CallConfig) {
		c.ca_file = path
	}
}

// client_cert presents a client certificate (mutual TLS); both are PEM file
// paths.
pub fn client_cert(cert_path string, key_path string) CallOption {
	return fn [cert_path, key_path] (mut c CallConfig) {
		c.cert_file = cert_path
		c.key_file = key_path
	}
}

// max_receive_bytes caps the response body the call will take; past it the
// call fails with resource_exhausted before the rest is read. 0 means no
// limit. A server stream's messages share the one cap.
pub fn max_receive_bytes(n int) CallOption {
	return fn [n] (mut c CallConfig) {
		c.max_receive_bytes = n
	}
}

// Reply pairs a decoded unary response with the server's response metadata.
// V's HTTP/2 layer merges response headers and trailers into one set, so
// `metadata` holds both, minus the transport and gRPC control headers. Keys are
// lower-cased and may repeat, so values are ordered lists.
pub struct Reply[T] {
pub:
	msg      T
	metadata map[string][]string
}

// RawReply is the untyped result of Client.unary: the single response message
// payload plus response metadata. Generated stubs decode it into a Reply[T].
pub struct RawReply {
pub:
	payload  []u8
	metadata map[string][]string
}

// RawStreamReply is the untyped result of Client.server_stream: every response
// message payload (buffered) plus response metadata. Generated server-streaming
// stubs decode the list into a Reply[[]T].
pub struct RawStreamReply {
pub:
	payloads [][]u8
	metadata map[string][]string
}

// encode_grpc_timeout renders a duration as a grpc-timeout value: the finest
// unit whose integer value fits the spec's 8-digit maximum, so short deadlines
// keep full precision and long ones still fit. Coarser units round up, as
// grpc-go does, so the server's deadline never fires before the client's.
fn encode_grpc_timeout(d time.Duration) string {
	if d <= 0 {
		return '0n'
	}
	ns := i64(d)
	if ns <= 99_999_999 {
		return '${ns}n'
	}
	us := ceil_div(ns, 1_000)
	if us <= 99_999_999 {
		return '${us}u'
	}
	ms := ceil_div(ns, 1_000_000)
	if ms <= 99_999_999 {
		return '${ms}m'
	}
	secs := ceil_div(ns, 1_000_000_000)
	if secs <= 99_999_999 {
		return '${secs}S'
	}
	mins := ceil_div(secs, 60)
	if mins <= 99_999_999 {
		return '${mins}M'
	}
	return '${ceil_div(mins, 60)}H'
}

// ceil_div divides positive a by b, rounding up without overflowing near max_i64.
fn ceil_div(a i64, b i64) i64 {
	return a / b + if a % b != 0 { 1 } else { 0 }
}
