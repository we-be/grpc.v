// Server-under-test for the official Connect conformance runner
// (connectrpc.com/conformance). The runner writes a length-prefixed
// ServerCompatRequest on stdin, expects a ServerCompatResponse (host+port) on
// stdout, then drives RPCs against the ConformanceService we stand up. The
// request's protocol picks the transport: Connect rides grpc.ConnectServer on
// HTTP/1.1 (config.yaml); gRPC rides grpc.GrpcServer over cleartext h2c
// (config_grpc.yaml). One handler serves both.
//
// Scope: unary only (ServerStream/ClientStream/BidiStream are post-1.0). The
// generated glue skips those rpcs, so this handler implements Unary,
// IdempotentUnary, and Unimplemented.
module main

import grpc
import os
import time
import net.http

struct ConformanceHandler {}

fn (mut h ConformanceHandler) unary(mut ctx grpc.ServerContext, req UnaryRequest) !UnaryResponse {
	def := req.response_definition or { UnaryResponseDefinition{} }
	info := apply_and_build(mut ctx, def, req.to_any())!
	return UnaryResponse{
		payload: payload_for(def, info)!
	}
}

fn (mut h ConformanceHandler) idempotent_unary(mut ctx grpc.ServerContext, req IdempotentUnaryRequest) !IdempotentUnaryResponse {
	def := req.response_definition or { UnaryResponseDefinition{} }
	info := apply_and_build(mut ctx, def, req.to_any())!
	return IdempotentUnaryResponse{
		payload: payload_for(def, info)!
	}
}

fn (mut h ConformanceHandler) unimplemented(mut ctx grpc.ServerContext, req UnimplementedRequest) !UnimplementedResponse {
	return grpc.StatusError{
		status: grpc.Status{
			code:    .unimplemented
			message: 'unimplemented'
		}
	}
}

// server_stream / client_stream exist only to satisfy the generated handler
// interface. This harness runs Connect / unary only (config.yaml), so the
// streaming transports are never driven against it.
fn (mut h ConformanceHandler) server_stream(mut ctx grpc.ServerContext, req ServerStreamRequest) ![]ServerStreamResponse {
	return grpc.StatusError{
		status: grpc.Status{
			code:    .unimplemented
			message: 'server streaming not exercised by this harness'
		}
	}
}

fn (mut h ConformanceHandler) client_stream(mut ctx grpc.ServerContext, reqs []ClientStreamRequest) !ClientStreamResponse {
	return grpc.StatusError{
		status: grpc.Status{
			code:    .unimplemented
			message: 'client streaming not exercised by this harness'
		}
	}
}

// apply_and_build sets the response metadata the definition asks for, honors
// its delay, and builds the RequestInfo echoing what the server observed. On
// the error arm it returns the requested error (with RequestInfo appended to
// the details, per the conformance spec).
fn apply_and_build(mut ctx grpc.ServerContext, def UnaryResponseDefinition, req_any GoogleProtobuf_Any) !ConformancePayload_RequestInfo {
	for hdr in def.response_headers {
		for v in hdr.value {
			ctx.add_header(hdr.name, v)
		}
	}
	for hdr in def.response_trailers {
		for v in hdr.value {
			ctx.add_trailer(hdr.name, v)
		}
	}
	if def.response_delay_ms > 0 {
		delay := time.Duration(def.response_delay_ms) * time.millisecond
		if remaining := ctx.remaining_timeout() {
			time.sleep(if remaining < delay { remaining } else { delay })
		} else {
			time.sleep(delay)
		}
	}
	ctx.check_deadline()!
	info := build_request_info(ctx, req_any)
	if resp := def.response {
		if resp is UnaryResponseDefinition_Error {
			return to_status_error(resp.value, info)
		}
	}
	return info
}

// payload_for is only reached on the success arm (the error arm already
// returned), so it carries the requested data plus the RequestInfo.
fn payload_for(def UnaryResponseDefinition, info ConformancePayload_RequestInfo) !ConformancePayload {
	mut data := []u8{}
	if resp := def.response {
		if resp is UnaryResponseDefinition_ResponseData {
			data = resp.value.clone()
		}
	}
	return ConformancePayload{
		data:         data
		request_info: info
	}
}

fn build_request_info(ctx grpc.ServerContext, req_any GoogleProtobuf_Any) ConformancePayload_RequestInfo {
	mut hdrs := []Header{}
	for k, vals in ctx.request_headers {
		hdrs << Header{
			name:  k
			value: vals
		}
	}
	mut info := ConformancePayload_RequestInfo{
		request_headers: hdrs
		requests:        [req_any]
	}
	// Connect sends the deadline as plain milliseconds; gRPC as a
	// grpc-timeout value (digits + unit). Echo whichever arrived.
	if t := grpc_timeout_ms(ctx.header('grpc-timeout')) {
		info.timeout_ms = t
	} else {
		t := ctx.header('connect-timeout-ms')
		if t != '' {
			info.timeout_ms = t.i64()
		}
	}
	return info
}

// grpc_timeout_ms decodes a grpc-timeout header (1-8 ASCII digits and one of
// H M S m u n) to whole milliseconds, none for an empty or malformed value.
fn grpc_timeout_ms(s string) ?i64 {
	if s.len < 2 || s.len > 9 {
		return none
	}
	digits := s[..s.len - 1]
	for c in digits {
		if c < `0` || c > `9` {
			return none
		}
	}
	n := digits.i64()
	match s[s.len - 1] {
		`H` { return n * 3_600_000 }
		`M` { return n * 60_000 }
		`S` { return n * 1_000 }
		`m` { return n }
		`u` { return n / 1_000 }
		`n` { return n / 1_000_000 }
		else { return none }
	}
}

fn to_status_error(e Error_, info ConformancePayload_RequestInfo) grpc.StatusError {
	mut details := []grpc.ErrorDetail{}
	for d in e.details {
		details << grpc.ErrorDetail{
			type_name: d.type_url.all_after_last('/')
			value:     d.value
		}
	}
	info_any := info.to_any()
	details << grpc.ErrorDetail{
		type_name: info_any.type_url.all_after_last('/')
		value:     info_any.value
	}
	return grpc.StatusError{
		status: grpc.Status{
			code:    grpc.code_from_int(int(e.code)) or { grpc.Code.unknown }
			message: e.message or { '' }
			details: details
		}
	}
}

fn main() {
	raw := read_msg() or {
		eprintln('conformance harness: read handshake failed: ${err}')
		exit(1)
	}
	compat := ServerCompatRequest.decode(raw) or {
		eprintln('conformance harness: decode ServerCompatRequest failed: ${err}')
		exit(1)
	}

	limit := int(compat.message_receive_limit)
	if compat.protocol == .protocol_grpc {
		mut gs := grpc.GrpcServer{
			addr:                 '127.0.0.1:0'
			max_receive_bytes:    limit
			// The runner keeps a connection per case; use the public worker option.
			worker_num:           64
			show_startup_message: false
			on_running:           announce_server
		}
		gs.mount(ConformanceServiceService{ h: ConformanceHandler{} })
		gs.listen_and_serve() or {
			eprintln('conformance harness: ${err}')
			exit(1)
		}
	} else {
		mut cs := grpc.ConnectServer{
			addr:                 '127.0.0.1:0'
			max_receive_bytes:    limit
			worker_num:           64
			show_startup_message: false
			on_running:           announce_server
		}
		cs.mount(ConformanceServiceService{ h: ConformanceHandler{} })
		cs.listen_and_serve() or {
			eprintln('conformance harness: ${err}')
			exit(1)
		}
	}
}

fn announce_server(mut srv http.Server) {
	write_msg(ServerCompatResponse{
		host: srv.addr.all_before_last(':')
		port: srv.addr.all_after_last(':').u32()
	}.encode())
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
