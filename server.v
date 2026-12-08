module grpc

import net.http
import net
import time
import runtime
import json2
import encoding.base64

// Connect-protocol unary server (connectrpc.com) over V's stdlib HTTP/1.1
// server: POST /pkg.Service/Method with a bare message body in the proto or
// JSON codec. Errors leave as Connect JSON ({"code","message","details"})
// with the spec's HTTP status mapping. gRPC clients cannot talk to this — that
// needs HTTP/2 trailers — but connect-go and connect-es clients can, natively,
// and Envoy bridges the rest.

pub enum Codec {
	proto
	json
}

// ServerContext carries per-call metadata between the transport and a handler:
// request leading metadata in, response leading metadata (headers) and
// trailing metadata (trailers) out. Keys are case-insensitive and may repeat
// (HTTP metadata is multi-valued), so values are ordered lists. In the Connect
// unary protocol, trailers are sent as response headers with a `Trailer-`
// prefix.
pub struct ServerContext {
mut:
	resp_headers  map[string][]string
	resp_trailers map[string][]string
pub:
	request_headers map[string][]string
	// peer comes from the socket, independent of the bounded header table.
	peer string
	// authority is the transport Host / HTTP/2 :authority.
	authority string
}

// header returns the first incoming value for a metadata key (case-insensitive),
// or '' — the common single-value case. For the rare repeated key, read the
// public `request_headers` map directly.
pub fn (c &ServerContext) header(key string) string {
	if key.to_lower() == 'remote-addr' { return c.peer }
	vals := c.request_headers[key.to_lower()] or { return '' }
	return if vals.len > 0 { vals[0] } else { '' }
}

// set_header replaces any leading response metadata for key with a single value.
pub fn (mut c ServerContext) set_header(key string, value string) {
	c.resp_headers[key.to_lower()] = [value]
}

// add_header appends a leading response metadata value, keeping any existing.
pub fn (mut c ServerContext) add_header(key string, value string) {
	c.resp_headers[key.to_lower()] << value
}

// set_trailer replaces any trailing response metadata for key with a single value.
pub fn (mut c ServerContext) set_trailer(key string, value string) {
	c.resp_trailers[key.to_lower()] = [value]
}

// add_trailer appends a trailing response metadata value, keeping any existing.
pub fn (mut c ServerContext) add_trailer(key string, value string) {
	c.resp_trailers[key.to_lower()] << value
}

// Service is implemented by vpbgen's generated <Name>Service dispatch
// structs; found=false means the path belongs to another service
pub interface Service {
mut:
	call(path string, codec Codec, body []u8, mut ctx ServerContext) !([]u8, bool)
}

pub struct ConnectServer {
pub mut:
	addr     string
	services []Service
	// Explicit authorities (host:port); loopback binds default to local names only.
	allowed_hosts []string
	cert          string
	cert_key      string
	// max_receive_bytes bounds allocation before reading an HTTP/1 body.
	// 0 disables this limit.
	max_receive_bytes       int           = 4 * 1024 * 1024
	read_timeout            time.Duration = 5 * time.second
	read_header_timeout     time.Duration = 5 * time.second
	write_timeout           time.Duration = 5 * time.second
	accept_timeout          time.Duration = time.second
	tls_handshake_timeout   time.Duration = 5 * time.second
	worker_num              int           = runtime.nr_jobs()
	pool_channel_slots      int           = 64
	max_keep_alive_requests int           = 10
	in_memory_verification  bool
	show_startup_message    bool                 = true
	on_running              fn (mut http.Server) = unsafe { nil }
}

pub fn (mut s ConnectServer) mount(svc Service) {
	s.services << svc
}

pub fn (mut s ConnectServer) listen_and_serve() ! {
	mut srv := s.http_server()!
	srv.listen_and_serve()
	return error('ConnectServer: server stopped or failed to start')
}

// http_server constructs the same configured transport used by listen_and_serve.
// The caller owns the listener and must close it if it does not start serving.
pub fn (mut s ConnectServer) http_server() !&http.Server {
	if (s.cert == '') != (s.cert_key == '') {
		return error('ConnectServer: TLS needs both cert and cert_key')
	}
	if s.max_receive_bytes < 0 || s.worker_num <= 0 || s.pool_channel_slots < 0
		|| s.max_keep_alive_requests < 0 {
		return error('ConnectServer: invalid server limit')
	}
	mut srv := &http.Server{
		addr:                        s.addr
		handler:                     s
		cert:                        s.cert
		cert_key:                    s.cert_key
		in_memory_verification:      s.in_memory_verification
		read_timeout:                s.read_timeout
		read_header_timeout:         s.read_header_timeout
		write_timeout:               s.write_timeout
		accept_timeout:              s.accept_timeout
		tls_handshake_timeout:       s.tls_handshake_timeout
		worker_num:                  s.worker_num
		pool_channel_slots:          s.pool_channel_slots
		max_keep_alive_requests:     s.max_keep_alive_requests
		show_startup_message:        s.show_startup_message
		on_running:                  s.on_running
		max_http1_request_body_size: s.max_receive_bytes
	}
	// V's TLS listener binds internally; an early return is reported by listen_and_serve.
	if s.cert == '' {
		srv.listener = net.listen_tcp(.ip, s.addr)!
		srv.addr = srv.listener.addr()!.str()
		s.addr = srv.addr
		srv.handler = s
	}
	return srv
}

// handle implements http.Handler; exposed so tests can drive it without
// sockets
pub fn (mut s ConnectServer) handle(req http.Request) http.Response {
	if !s.accepts_host(req.host) {
		return plain_response(421, 'unrecognized authority')
	}
	if req.method != .post {
		return plain_response(405, 'Connect requires POST')
	}
	path := req.url.all_before('?')
	ct := req.header.get(.content_type) or { '' }
	codec := if ct.starts_with('application/json') {
		Codec.json
	} else if ct.starts_with('application/proto') {
		Codec.proto
	} else {
		return plain_response(415, 'unsupported codec `${ct}`')
	}
	if enc := req.header.get(.content_encoding) {
		if enc != '' && enc != 'identity' {
			return connect_error_response(.unimplemented, 'compression is not supported', ServerContext{})
		}
	}
	mut ctx := server_context(req)
	if s.max_receive_bytes > 0 && req.data.len > s.max_receive_bytes {
		return connect_error_response(.resource_exhausted, receive_limit_message(req.data.len,
			s.max_receive_bytes), ctx)
	}
	body := req.data.bytes()
	for mut svc in s.services {
		res, found := svc.call(path, codec, body, mut ctx) or {
			if err is StatusError {
				return connect_error(err.status, ctx)
			}
			return connect_error_response(.internal, err.msg(), ctx)
		}
		if found {
			out_ct := if codec == .json { 'application/json' } else { 'application/proto' }
			mut resp := http.Response{
				http_version: '1.1'
				status_code:  200
				status_msg:   'OK'
				body:         res.bytestr()
			}
			resp.header.add(.content_type, out_ct)
			resp.header.add(.content_length, res.len.str())
			apply_metadata(mut resp, ctx)
			return resp
		}
	}
	// A routing miss: Connect maps an unrecognized path to HTTP 404, even
	// though the RPC error code is unimplemented (a handler that itself
	// returns unimplemented still gets the code's normal 501).
	mut nf := connect_error(Status{
		code:    .unimplemented
		message: 'no such procedure: ${path}'
	}, ctx)
	nf.status_code = 404
	return nf
}

// receive_limit_message is the resource_exhausted text both servers send for
// an over-limit request message.
fn receive_limit_message(size int, limit int) string {
	return 'message size ${size} is larger than configured max ${limit}'
}

// request_metadata lowercases every incoming header into the handler's request
// metadata, preserving repeated values in order.
fn request_metadata(h http.Header) map[string][]string {
	mut m := map[string][]string{}
	for k in h.unique_keys() {
		key := k.to_lower()
		vals := h.custom_values(k, exact: false)
		if key.ends_with('-bin') {
			mut decoded := []string{}
			for value in vals {
				for part in value.split(',') {
					mut padded := part.trim_space()
					for padded.len % 4 != 0 { padded += '=' }
					decoded << base64.decode_str(padded)
				}
			}
			m[key] = decoded
		} else {
			m[key] = vals
		}
	}
	return m
}

// apply_metadata writes a handler's response metadata onto the wire: leading
// metadata as plain headers, trailing metadata as `Trailer-`-prefixed headers
// per the Connect unary protocol. Repeated values become repeated headers.
fn apply_metadata(mut resp http.Response, ctx ServerContext) {
	for k, vals in ctx.resp_headers {
		if reserved_metadata(k) || k.starts_with('trailer-') || k.starts_with('connect-') {
			continue
		}
		for v in vals {
			resp.header.add_custom(k, metadata_value(k, v)) or {}
		}
	}
	for k, vals in ctx.resp_trailers {
		if reserved_metadata(k) || k.starts_with('connect-') || k.starts_with('trailer-connect-') {
			continue
		}
		for v in vals {
			resp.header.add_custom('trailer-${k}', metadata_value(k, v)) or {}
		}
	}
}

// Connect error codes are the gRPC snake_case names, except the US
// spelling of canceled
fn connect_code_name(c Code) string {
	if c == .cancelled {
		return 'canceled'
	}
	return c.str()
}

// HTTP status per the Connect protocol's code table
// (connectrpc.com/docs/protocol#error-codes). else = 500: ok, unknown,
// internal, data_loss.
fn connect_http_status(c Code) int {
	return match c {
		.cancelled { 499 }
		.invalid_argument, .failed_precondition, .out_of_range { 400 }
		.unauthenticated { 401 }
		.permission_denied { 403 }
		.not_found { 404 }
		.deadline_exceeded { 504 }
		.already_exists, .aborted { 409 }
		.resource_exhausted { 429 }
		.unimplemented { 501 }
		.unavailable { 503 }
		else { 500 }
	}
}

// connect_error renders a Status as a Connect error response: the JSON error
// body (code, message, and any typed details base64-encoded) with the spec
// HTTP status, plus the handler's response metadata.
fn connect_error(raw Status, ctx ServerContext) http.Response {
	status := normalize_error_status(raw)
	mut obj := {
		'code':    json2.Any(connect_code_name(status.code))
		'message': json2.Any(status.message)
	}
	if status.details.len > 0 {
		mut arr := []json2.Any{}
		for d in status.details {
			arr << json2.Any({
				'type':  json2.Any(d.type_name)
				// Connect error detail values are UNPADDED base64 (the spec's
				// reference uses RawStdEncoding); strip the `=` padding.
				'value': json2.Any(base64.encode(d.value).trim_right('='))
			})
		}
		obj['details'] = json2.Any(arr)
	}
	body := json2.Any(obj).json_str()
	mut resp := http.Response{
		http_version: '1.1'
		status_code:  connect_http_status(status.code)
		body:         body
	}
	resp.header.add(.content_type, 'application/json')
	resp.header.add(.content_length, body.len.str())
	apply_metadata(mut resp, ctx)
	return resp
}

fn connect_error_response(code Code, message string, ctx ServerContext) http.Response {
	return connect_error(Status{ code: code, message: message }, ctx)
}

fn plain_response(status int, msg string) http.Response {
	mut resp := http.Response{
		http_version: '1.1'
		status_code:  status
		body:         msg
	}
	resp.header.add(.content_type, 'text/plain')
	resp.header.add(.content_length, msg.len.str())
	return resp
}

// Transport and status fields must have exactly one authoritative producer.
fn reserved_metadata(key string) bool {
	return key.starts_with(':') || key.starts_with('grpc-') || key in [
		'content-length',
		'content-type',
		'content-encoding',
		'transfer-encoding',
		'connection',
		'keep-alive',
		'upgrade',
		'te',
		'trailer',
		'host',
	]
}

fn metadata_value(key string, value string) string {
	return if key.ends_with('-bin') { encode_bin_header(value.bytes()) } else { value }
}

fn server_context(req http.Request) ServerContext {
	return ServerContext{
		request_headers: request_metadata(req.header)
		peer:            req.remote_addr
		authority:       req.host
	}
}

fn (s &ConnectServer) accepts_host(authority string) bool {
	host := authority.to_lower()
	if s.allowed_hosts.len > 0 {
		return host != '' && s.allowed_hosts.any(it.to_lower() == host)
	}
	if s.addr == '' { return true }
	if host == '' { return false }
	bind_host := s.addr.all_before_last(':').to_lower()
	if bind_host !in ['localhost', '127.0.0.1', '[::1]'] { return true }
	port := s.addr.all_after_last(':')
	return host in ['localhost:${port}', '127.0.0.1:${port}', '[::1]:${port}']
}
