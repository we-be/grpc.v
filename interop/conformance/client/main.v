// Client-under-test for the official Connect conformance runner
// (connectrpc.com/conformance) in client mode. The runner writes
// length-prefixed ClientCompatRequests on stdin; each one becomes a grpc.Client
// call against the runner's reference server, answered with a
// ClientCompatResponse on stdout. client_run.sh generates client_compat_pb.v
// beside this file from the vendored protos.
//
// Scope is what grpc.Client offers: gRPC over TLS and HTTP/2, proto codec, no
// compression, unary plus the buffered server- and client-stream calls. Its
// RPCs cannot be cancelled. V's HTTP/2 client merges response headers and
// trailers into one set, so the harness can tell the runner that a key arrived
// but not in which section: it reports the merged metadata as both.
module main

import grpc
import os
import time

const default_service = 'connectrpc.conformance.v1.ConformanceService'

fn main() {
	dir := os.join_path(os.vtmp_dir(), 'grpc-conformance-client-${os.getpid()}')
	os.mkdir_all(dir) or {
		eprintln('conformance client: ${err}')
		exit(1)
	}
	serve(dir) or {
		eprintln('conformance client: ${err}')
		os.rmdir_all(dir) or {}
		exit(1)
	}
	os.rmdir_all(dir) or {}
}

// serve answers requests until the runner closes stdin.
fn serve(dir string) ! {
	mut n := 0
	for {
		raw := read_msg() or { return }
		req := ClientCompatRequest.decode(raw)!
		n++
		result := run_case(req, os.join_path(dir, n.str())) or {
			write_msg(ClientCompatResponse{
				test_name: req.test_name
				result:    ClientCompatResponse_Error{
					value: ClientErrorResult{
						message: err.msg()
					}
				}
			}.encode())
			continue
		}
		write_msg(ClientCompatResponse{
			test_name: req.test_name
			result:    ClientCompatResponse_Response{
				value: result
			}
		}.encode())
	}
}

// run_case makes the one call req describes. An error return means the case
// asks for something this client cannot do; an RPC failure is a result.
fn run_case(req ClientCompatRequest, prefix string) !ClientResponseResult {
	if req.protocol != .protocol_grpc || req.codec != .codec_proto
		|| req.compression !in [.compression_unspecified, .compression_identity] {
		return error('only gRPC with the proto codec and no compression is supported')
	}
	if req.server_tls_cert.len == 0 {
		return error('the client speaks gRPC over TLS only (no h2c)')
	}
	if _ := req.cancel {
		return error('grpc.Client calls cannot be cancelled')
	}
	ca := prefix + '-ca.pem'
	os.write_file(ca, req.server_tls_cert.bytestr())!
	mut opts := [grpc.ca_file(ca)]
	if creds := req.client_tls_creds {
		cert, key := prefix + '-cert.pem', prefix + '-key.pem'
		os.write_file(cert, creds.cert.bytestr())!
		os.write_file(key, creds.key.bytestr())!
		opts << grpc.client_cert(cert, key)
	}
	for h in req.request_headers {
		for v in h.value {
			opts << grpc.header(h.name, v)
		}
	}
	host := if req.host.contains(':') { '[${req.host}]' } else { req.host }
	mut c := grpc.Client{
		base_url: 'https://${host}:${req.port}'
		options:  opts
	}
	method := req.method or { return error('no method named') }
	path := '/${req.service or { default_service }}/${method}'
	mut msgs := [][]u8{}
	for m in req.request_messages {
		msgs << m.value
	}
	// the delay comes before each message, inside the deadline; a buffered
	// call sends them together, so it waits out every delay first
	start := time.now()
	time.sleep(time.Duration(req.request_delay_ms) * time.millisecond * if msgs.len > 1 {
		msgs.len
	} else {
		1
	})
	if ms := req.timeout_ms {
		c.options << grpc.timeout(time.Duration(ms) * time.millisecond - time.since(start))
	}
	match req.stream_type {
		.stream_type_unary, .stream_type_server_stream {
			if msgs.len != 1 {
				return error('expected exactly one request message, got ${msgs.len}')
			}
			if req.stream_type == .stream_type_unary {
				reply := c.unary(path, msgs[0]) or { return rpc_error(err) }
				return ok_result(reply.metadata, [reply.payload])
			}
			reply := c.server_stream(path, msgs[0]) or { return rpc_error(err) }
			return ok_result(reply.metadata, reply.payloads)
		}
		.stream_type_client_stream {
			reply := c.client_stream(path, msgs) or { return rpc_error(err) }
			return ok_result(reply.metadata, [reply.payload])
		}
		else {
			return error('bidi streams need incremental delivery, which grpc.Client does not offer')
		}
	}
}

// ok_result decodes each reply message: every ConformanceService response type
// holds its ConformancePayload in field 1, so one decoder serves them all.
fn ok_result(md map[string][]string, msgs [][]u8) !ClientResponseResult {
	mut payloads := []ConformancePayload{}
	for m in msgs {
		r := UnaryResponse.decode(m)!
		payloads << r.payload or { ConformancePayload{} }
	}
	hdrs := headers(md)
	return ClientResponseResult{
		response_headers:  hdrs
		response_trailers: hdrs
		payloads:          payloads
	}
}

fn rpc_error(err IError) !ClientResponseResult {
	if err !is grpc.StatusError {
		return err
	}
	st := (err as grpc.StatusError).status
	mut details := []GoogleProtobuf_Any{}
	for d in st.details {
		details << GoogleProtobuf_Any{
			type_url: 'type.googleapis.com/${d.type_name}'
			value:    d.value
		}
	}
	return ClientResponseResult{
		error: Error_{
			code:    unsafe { Code(int(st.code)) }
			message: if st.message != '' { ?string(st.message) } else { none }
			details: details
		}
	}
}

fn headers(md map[string][]string) []Header {
	mut out := []Header{}
	for k, vals in md {
		out << Header{
			name:  k
			value: vals
		}
	}
	return out
}

// read_msg reads one 4-byte big-endian length-prefixed message from stdin.
fn read_msg() ![]u8 {
	l := read_full(4)!
	n := (int(l[0]) << 24) | (int(l[1]) << 16) | (int(l[2]) << 8) | int(l[3])
	return read_full(n)
}

fn read_full(n int) ![]u8 {
	mut buf := []u8{len: n}
	mut got := 0
	mut si := os.stdin()
	for got < n {
		mut chunk := []u8{len: n - got}
		r := si.read(mut chunk)!
		if r <= 0 {
			return error('eof after ${got}/${n} bytes')
		}
		for i in 0 .. r {
			buf[got + i] = chunk[i]
		}
		got += r
	}
	return buf
}

// write_msg writes one 4-byte big-endian length-prefixed message to stdout.
fn write_msg(data []u8) {
	n := u32(data.len)
	mut out := [u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
	out << data
	mut so := os.stdout()
	so.write(out) or { panic(err) }
	so.flush()
}
