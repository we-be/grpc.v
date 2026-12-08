module grpc

import net.http
import net.urllib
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
	// Handlers must check the deadline during long-running work.
	deadline time.Time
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
	// Bound json2 parser bookkeeping before it allocates per structural byte.
	max_json_structurals int = 65536
	cert                 string
	cert_key             string
	// max_receive_bytes caps a request message: a larger body is rejected
	// with resource_exhausted before any handler runs. The transport refuses
	// a body over twice this size with 413 before allocating it. 0 leaves
	// only V's own 8 MiB body cap.
	max_receive_bytes int = 4 * 1024 * 1024
	// transport limits, handed to http.Server; the defaults are V's own
	read_timeout            time.Duration = 30 * time.second
	read_header_timeout     time.Duration = http.default_http1_request_head_timeout
	write_timeout           time.Duration = 30 * time.second
	accept_timeout          time.Duration = 30 * time.second
	tls_handshake_timeout   time.Duration = 30 * time.second
	worker_num              int           = runtime.nr_jobs()
	pool_channel_slots      int           = 1024
	max_keep_alive_requests int           = 100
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
		max_http1_request_body_size: connect_body_cap(s.max_receive_bytes)
	}
	// V's TLS listener binds internally; an early return is reported by listen_and_serve.
	if s.cert == '' {
		listen_addr := if s.addr == '' || s.addr == ':0' { 'localhost:0' } else { s.addr }
		srv.listener = net.listen_tcp(.ip, listen_addr)!
		srv.addr = srv.listener.addr()!.str()
		s.addr = srv.addr
		srv.handler = s
	}
	return srv
}

// The transport cap sits above the message limit, so a body just over the
// limit still gets a Connect resource_exhausted error; anything far larger
// is refused before it is allocated.
fn connect_body_cap(limit int) int {
	if limit <= 0 {
		return http.default_max_http1_request_body_size
	}
	return if limit > max_int / 2 { max_int } else { 2 * limit }
}

// handle implements http.Handler; exposed so tests can drive it without
// sockets
pub fn (mut s ConnectServer) handle(req http.Request) http.Response {
	mut resp := http.Response{}
	s.handle_protected(req, mut resp)
	return resp
}

fn (mut s ConnectServer) handle_protected(req http.Request, mut resp http.Response) {
	defer {
		if _ := recover() {
			resp = connect_error_response(.internal, 'handler panic', ServerContext{})
		}
	}
	resp = s.handle_request(req)
}

fn (mut s ConnectServer) handle_request(req http.Request) http.Response {
	if req.method != .post {
		mut resp := plain_response(405, if req.method == .head {
			''
		} else {
			'Connect requires POST'
		})
		resp.header.add(.allow, 'POST')
		return resp
	}
	if !s.accepts_host(req.host) {
		return plain_response(421, 'unrecognized authority')
	}
	if !valid_body_framing(req) {
		mut resp := connect_error_response(.invalid_argument, 'invalid request framing', ServerContext{})
		resp.header.set(.connection, 'close')
		return resp
	}
	versions := req.header.custom_values('connect-protocol-version')
	if versions.len > 1 || (versions.len == 1 && versions[0] != '1') {
		return connect_error_response(.invalid_argument, 'unsupported protocol version', ServerContext{})
	}
	path := request_path(req.url) or { return plain_response(400, 'invalid request target') }
	ct := req.header.get(.content_type) or { '' }
	codec := connect_codec(ct) or { return plain_response(415, 'unsupported codec') }
	if enc := req.header.get(.content_encoding) {
		if enc != '' && enc != 'identity' {
			mut resp := connect_error_response(.unimplemented, 'supported encodings: identity', ServerContext{})
			resp.header.add(.accept_encoding, 'identity')
			return resp
		}
	}
	mut ctx := request_server_context(req, false) or {
		return connect_error_response(.invalid_argument, 'invalid timeout', ServerContext{})
	}
	if ctx.deadline_exceeded() {
		return connect_error_response(.deadline_exceeded, 'deadline exceeded', ctx)
	}
	if s.max_receive_bytes > 0 && req.data.len > s.max_receive_bytes {
		return connect_error_response(.resource_exhausted, receive_limit_message(req.data.len,
			s.max_receive_bytes), ctx)
	}
	if codec == .json && s.max_json_structurals > 0
		&& !json_structurals_within_limit(req.data, s.max_json_structurals) {
		return connect_error_response(.resource_exhausted, 'JSON structure exceeds limit', ctx)
	}
	body := req.data.bytes()
	for mut svc in s.services {
		res, found := svc.call(path, codec, body, mut ctx) or {
			if ctx.deadline_exceeded() {
				return connect_error_response(.deadline_exceeded, 'deadline exceeded', ctx)
			}
			if err is StatusError {
				return connect_error(err.status, ctx)
			}
			return connect_error_response(.internal, err.msg(), ctx)
		}
		if ctx.deadline_exceeded() {
			return connect_error_response(.deadline_exceeded, 'deadline exceeded', ctx)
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
	resp.header.add(.x_content_type_options, 'nosniff')
	resp.header.add(.content_length, msg.len.str())
	return resp
}

// Keys the transport or the protocol owns, dropped from metadata in both
// directions as grpc-go does: each has exactly one authoritative producer.
fn reserved_metadata(name string) bool {
	key := name.to_lower()
	return key.starts_with(':') || key.starts_with('grpc-') || key in [
		'content-length',
		'content-type',
		'content-encoding',
		'transfer-encoding',
		'connection',
		'keep-alive',
		'proxy-connection',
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

fn valid_body_framing(req http.Request) bool {
	if req.header.contains(.transfer_encoding) { return false }
	lengths := req.header.values(.content_length)
	if lengths.len == 0 { return req.version == .v2_0 }
	if lengths.len != 1 { return false }
	length := lengths[0].trim(' \t')
	if length.len == 0 { return false }
	mut size := 0
	for c in length {
		if c < `0` || c > `9` { return false }
		digit := int(c - `0`)
		if size > (max_int - digit) / 10 { return false }
		size = size * 10 + digit
	}
	return true
}

fn request_path(target string) !string {
	u := urllib.parse_request_uri(target)!
	return u.path
}

fn connect_codec(content_type string) !Codec {
	parts := media_type_parts(content_type)!
	base := parts[0].trim_space().to_lower()
	codec := match base {
		'application/json' { Codec.json }
		'application/proto' { Codec.proto }
		else { return error('unsupported media type') }
	}
	mut charset := ''
	for part in parts[1..] {
		if !part.contains('=') { return error('invalid media parameter') }
		key := part.all_before('=').trim_space().to_lower()
		if !media_type_token(key) { return error('invalid media parameter') }
		mut value := part.all_after('=').trim_space()
		if value.starts_with('"') && value.ends_with('"') && value.len >= 2 {
			value = unquote_media_parameter(value)!
		} else if !media_type_token(value) {
			return error('invalid media parameter')
		}
		if key == 'charset' {
			if (charset != '' && charset != value.to_lower()) || (codec == .json && value.to_lower() != 'utf-8') {
				return error('unsupported charset')
			}
			charset = value.to_lower()
		}
	}
	return codec
}

fn json_structurals_within_limit(body string, limit int) bool {
	mut quoted := false
	mut escaped := false
	mut count := 0
	for c in body {
		if quoted {
			if escaped {
				escaped = false
			} else if c == `\\` {
				escaped = true
			} else if c == `"` {
				quoted = false
			}
			continue
		}
		if c == `"` {
			quoted = true
		} else if c in [`[`, `{`, `,`, `:`] {
			count++
			if count > limit { return false }
		}
	}
	return true
}

// remaining_timeout is none without a deadline, and zero after expiration.
pub fn (c &ServerContext) remaining_timeout() ?time.Duration {
	if c.deadline.is_zero() { return none }
	remaining := c.deadline.unix_nano() - time.now().unix_nano()
	return time.Duration(if remaining > 0 { remaining } else { i64(0) })
}

pub fn (c &ServerContext) deadline_exceeded() bool {
	if remaining := c.remaining_timeout() { return remaining == 0 }
	return false
}

pub fn (c &ServerContext) check_deadline() ! {
	if c.deadline_exceeded() {
		return StatusError{ status: Status{ code: .deadline_exceeded, message: 'deadline exceeded' } }
	}
}

fn request_server_context(req http.Request, native_grpc bool) !ServerContext {
	ctx := server_context(req)
	key := if native_grpc { 'grpc-timeout' } else { 'connect-timeout-ms' }
	values := req.header.custom_values(key)
	if values.len == 0 { return ctx }
	if values.len != 1 { return error('duplicate timeout') }
	budget := parse_server_timeout(values[0], native_grpc)!
	return ServerContext{ ...ctx, deadline: time.now().add(budget) }
}

fn parse_server_timeout(value string, native_grpc bool) !time.Duration {
	mut digits := value
	mut unit := time.millisecond
	mut negative := false
	if native_grpc {
		if value.len < 2 || value.len > 9 { return error('invalid timeout') }
		digits = value[..value.len - 1]
		unit = match value[value.len - 1] {
			`H` { time.hour }
			`M` { time.minute }
			`S` { time.second }
			`m` { time.millisecond }
			`u` { time.microsecond }
			`n` { time.nanosecond }
			else { return error('invalid timeout unit') }
		}
	} else {
		if value.len > 10 { return error('invalid timeout') }
		if digits.starts_with('-') || digits.starts_with('+') {
			negative = digits[0] == `-`
			digits = digits[1..]
		}
	}
	if digits.len == 0 { return error('invalid timeout') }
	mut n := i64(0)
	for c in digits {
		if c < `0` || c > `9` { return error('invalid timeout') }
		n = n * 10 + i64(c - `0`)
	}
	if negative { return time.Duration(0) }
	// Leave room for adding the duration to the current Unix time.
	ceiling := time.Duration(i64(1) << 62)
	if n > i64(ceiling / unit) { return ceiling }
	return time.Duration(n) * unit
}

fn media_type_parts(value string) ![]string {
	mut parts := []string{}
	mut start := 0
	mut quoted := false
	mut escaped := false
	for i, c in value {
		if escaped {
			escaped = false
			continue
		}
		if quoted && c == `\\` {
			escaped = true
			continue
		}
		if c == `"` { quoted = !quoted }
		if c == `;` && !quoted {
			parts << value[start..i]
			start = i + 1
		}
	}
	if quoted || escaped { return error('invalid media parameter') }
	parts << value[start..]
	return parts
}

fn media_type_token(value string) bool {
	if value.len == 0 { return false }
	for c in value {
		if (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
			|| c in [`!`, `#`, `$`, `%`, `&`, `'`, `*`, `+`, `-`, `.`, `^`, `_`, `\``, `|`, `~`] {
			continue
		}
		return false
	}
	return true
}

fn unquote_media_parameter(value string) !string {
	mut out := []u8{}
	mut i := 1
	for i < value.len - 1 {
		if value[i] == `\\` {
			i++
		} else if value[i] == `"` {
			return error('invalid media parameter')
		}
		if i >= value.len - 1 || value[i] == `\r` || value[i] == `\n` {
			return error('invalid media parameter')
		}
		out << value[i]
		i++
	}
	return out.bytestr()
}
