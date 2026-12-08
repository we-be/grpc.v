module grpc

import encoding.base64
import net.http
import protobuf
import time

// Client speaks unary + buffered-streaming gRPC over V's stdlib HTTP client.
// Real gRPC needs HTTP/2, which net.http negotiates via ALPN on https URLs
// only, so base_url must be https:// and a server that does not pick h2 is
// refused. The server's certificate is always verified: a private-CA or
// self-signed server is reached by trusting its CA with ca_file.
pub struct Client {
pub mut:
	base_url string              // https://host[:port], no trailing slash
	metadata map[string][]string // default headers merged into every call
	options  []CallOption        // default options applied before each call's own, e.g. ca_file
}

// unary sends one framed request to path ('/pkg.Service/Method') and returns
// the single response payload plus response metadata. Client.metadata forms the
// defaults; CallOptions layer on top (deadline, per-call metadata). Non-OK
// outcomes — including a fired deadline — surface as StatusError.
pub fn (mut c Client) unary(path string, msg []u8, opts ...CallOption) !RawReply {
	status_code, h, body := c.do_call(path, encode_frame(msg, false), ...opts)!
	payload := parse_unary_response(status_code, h, body)!
	return RawReply{
		payload:  payload
		metadata: response_metadata(h)
	}
}

// server_stream sends one request and buffers the whole response stream: every
// response message the server framed into the body, in order. The transport is
// a single POST, so this materializes the stream rather than delivering it
// incrementally.
pub fn (mut c Client) server_stream(path string, msg []u8, opts ...CallOption) !RawStreamReply {
	status_code, h, body := c.do_call(path, encode_frame(msg, false), ...opts)!
	payloads := parse_response(status_code, h, body, 0)!
	return RawStreamReply{
		payloads: payloads
		metadata: response_metadata(h)
	}
}

// client_stream sends the whole request stream — every message framed into one
// body — and returns the single response. The buffered request rides in one
// POST, so the server's receive-body cap applies to the batch.
pub fn (mut c Client) client_stream(path string, msgs [][]u8, opts ...CallOption) !RawReply {
	mut body := []u8{}
	for m in msgs {
		body << encode_frame(m, false)
	}
	status_code, h, respbody := c.do_call(path, body, ...opts)!
	payload := parse_unary_response(status_code, h, respbody)!
	return RawReply{
		payload:  payload
		metadata: response_metadata(h)
	}
}

// do_call performs the HTTP round-trip shared by every call shape: resolve the
// config, set the gRPC request headers (content-type, te, grpc-timeout, and
// metadata), POST the already-framed body, and return the raw response. A fired
// deadline or any transport failure surfaces as a StatusError.
fn (mut c Client) do_call(path string, body []u8, opts ...CallOption) !(int, http.Header, []u8) {
	// net.http speaks h2 only over TLS; an http:// call would go out as
	// cleartext HTTP/1.1, metadata and all
	if !c.base_url.starts_with('https://') {
		return StatusError{
			status: Status{
				code:    .invalid_argument
				message: 'base_url must be https://'
			}
		}
	}
	// path is appended to base_url: without a leading '/' it would extend the
	// authority ('@host:port/...' re-points the call), and '?' or '#' would end it
	if !path.starts_with('/') || path.contains_any('?#') {
		return StatusError{
			status: Status{
				code:    .invalid_argument
				message: 'malformed method path'
			}
		}
	}
	cfg := c.call_config(opts)
	// a propagated deadline that has already passed must not turn into none
	if cfg.timeout_set && cfg.timeout <= 0 {
		return StatusError{
			status: Status{
				code:    .deadline_exceeded
				message: 'deadline already passed'
			}
		}
	}
	mut h := http.new_header()
	h.add(.content_type, 'application/grpc+proto')
	h.add_custom('te', 'trailers') or { return metadata_error('te', err) }
	if cfg.timeout > 0 {
		h.add_custom('grpc-timeout', encode_grpc_timeout(cfg.timeout)) or {
			return metadata_error('grpc-timeout', err)
		}
	}
	for k, vals in cfg.metadata {
		if reserved_metadata(k) {
			continue
		}
		for v in vals {
			h.add_custom(k, v) or { return metadata_error(k, err) }
		}
	}
	mut fc := http.FetchConfig{
		url:            c.base_url + path
		method:         .post
		header:         h
		data:           body.bytestr()
		enable_http2:   true // gRPC is h2-only; net.http advertises h2 over TLS only on request
		validate:       true
		verify:         cfg.ca_file
		cert:           cfg.cert_file
		cert_key:       cfg.key_file
		allow_redirect: false // a redirect would resend body and metadata wherever it points
		max_retries:    1     // net.http replays failed h2 calls the server may already have run
	}
	if cfg.max_receive_bytes > 0 {
		// the same cap for whatever a content-encoding inflates to: the
		// first-byte check below cannot rule out every compressed stream
		fc.max_total_decompressed_bytes = cfg.max_receive_bytes
	}
	mut guard := &RecvGuard{
		limit: cfg.max_receive_bytes
	}
	fc.on_progress_body = fn [mut guard] (_ &http.Request, chunk []u8, so_far u64, _ u64, _ int) ! {
		guard.check(chunk, so_far)!
	}
	if cfg.timeout > 0 {
		// enforce the deadline client-side too, not just as a server hint
		fc.read_timeout = cfg.timeout
		fc.write_timeout = cfg.timeout
	}
	start := time.now()
	resp := fetch_within(fc, cfg.timeout) or {
		// attribute the failure to the deadline only if the deadline actually
		// elapsed — robust regardless of how the transport words the error.
		// Checked first: an abandoned fetch may still be writing guard.
		if cfg.timeout > 0 && time.since(start) >= cfg.timeout {
			return transport_error(err, true)
		}
		if guard.exceeded {
			return StatusError{
				status: Status{
					code:    .resource_exhausted
					message: 'response exceeds max_receive_bytes ${guard.limit}'
				}
			}
		}
		if guard.unframed {
			return StatusError{
				status: Status{
					code:    .internal
					message: 'response body is not gRPC-framed'
				}
			}
		}
		return transport_error(err, false)
	}
	// an HTTP/1.1 fallback has no trailers: any grpc-status there is a plain
	// header, which proxies and non-gRPC endpoints can supply
	if resp.http_version != '2.0' {
		return StatusError{
			status: Status{
				code:    .unavailable
				message: 'server did not negotiate HTTP/2'
			}
		}
	}
	return resp.status_code, resp.header, resp.body.bytes()
}

// fetch_within bounds the whole call by d when d > 0. net.http's read timeout
// is an idle timer that every DATA frame resets, and its connect and TLS
// handshake ignore it, so the fetch runs on its own thread and is abandoned at
// the deadline; it ends when net.http's own timeouts end it.
fn fetch_within(fc http.FetchConfig, d time.Duration) !http.Response {
	if d <= 0 {
		return http.fetch(fc)
	}
	ch := chan Fetched{cap: 1}
	spawn fn [fc, ch] () {
		resp := http.fetch(fc) or {
			ch <- Fetched{
				failed: true
				err:    err.msg()
			}
			return
		}
		ch <- Fetched{
			resp: resp
		}
	}()
	select {
		r := <-ch {
			if r.failed {
				return error(r.err)
			}
			return r.resp
		}
		d {
		}
	}
	return error('deadline exceeded after ${d}')
}

struct Fetched {
	resp   http.Response
	failed bool
	err    string
}

// RecvGuard sees each response body chunk as it arrives: net.http buffers the
// whole body, then inflates any content-encoding without a cap, before
// grpc.v can look at it.
@[heap]
struct RecvGuard {
	limit i64
mut:
	started  bool
	exceeded bool
	unframed bool
}

fn (mut g RecvGuard) check(chunk []u8, so_far u64) ! {
	if !g.started && chunk.len > 0 {
		g.started = true
		// a gRPC body opens with a frame flag, 0 or 1; gzip and deflate
		// streams cannot, so a compression bomb stops here, still compressed
		if chunk[0] > 1 {
			g.unframed = true
			return error('response body is not gRPC-framed')
		}
	}
	if g.limit > 0 && so_far > u64(g.limit) {
		g.exceeded = true
		return error('response exceeds max_receive_bytes')
	}
}

// call_config resolves one call's config: the client's metadata and options,
// then the call's own.
fn (c &Client) call_config(opts []CallOption) CallConfig {
	// deep copy: map.clone() shares the value arrays, so one call's appends
	// could land in another's
	mut md := map[string][]string{}
	for k, v in c.metadata {
		md[k] = v.clone()
	}
	mut cfg := CallConfig{
		metadata: md
	}
	for o in c.options {
		o(mut cfg)
	}
	for o in opts {
		o(mut cfg)
	}
	return cfg
}

// transport_error maps a failed fetch to a gRPC status: a fired deadline to
// deadline_exceeded, any other transport failure (refused, reset, DNS) to
// unavailable — the gRPC convention.
fn transport_error(err IError, deadline_hit bool) StatusError {
	code := if deadline_hit { Code.deadline_exceeded } else { Code.unavailable }
	return StatusError{
		status: Status{
			code:    code
			message: printable_text(err.msg())
		}
	}
}

// response_metadata collects response headers/trailers under lower-cased keys,
// every spelling of a name merged into one entry, minus what the transport and
// the protocol own, so callers see only application metadata.
fn response_metadata(h http.Header) map[string][]string {
	mut m := map[string][]string{}
	for k in h.unique_keys() {
		if reserved_metadata(k) {
			continue
		}
		vals := h.custom_values(k, exact: false)
		if vals.len > 0 {
			m[k.to_lower()] = vals
		}
	}
	return m
}

// parse_response is the shared response contract, testable without a server:
// validate the grpc-status (the HTTP status only when there is none) and the
// content-type (a non-OK status is a StatusError with the percent-decoded
// grpc-message), then return the response message payloads the body carried:
// all of them when max_msgs is 0, else at most max_msgs + 1, enough to tell
// too many. The h2 layer merges response trailers into the header set, so
// grpc-status is readable here either way.
fn parse_response(status_code int, h http.Header, body []u8, max_msgs int) ![][]u8 {
	// the HTTP status speaks only for a reply without grpc-status (a proxy's
	// error page); a present grpc-status, even a malformed one, wins
	statuses := h.custom_values('grpc-status')
	if statuses.len == 0 && status_code != 200 {
		return StatusError{
			status: Status{
				code:    code_from_http(status_code)
				message: 'HTTP ${status_code}'
			}
		}
	}
	ct := h.get(.content_type) or { '' }
	if !ct.starts_with('application/grpc') {
		return StatusError{
			status: Status{
				code:    .unknown
				message: printable_text('unexpected content-type `${ct}`')
			}
		}
	}
	// gRPC in another codec (+json) is not ours to hand to the proto decoder
	if ct.all_before(';').trim_space().to_lower() !in ['application/grpc', 'application/grpc+proto'] {
		return StatusError{
			status: Status{
				code:    .internal
				message: printable_text('unexpected codec in content-type `${ct}`')
			}
		}
	}
	// gRPC compresses per message (grpc-encoding), never the body: a
	// content-encoding means net.http has already inflated whatever was sent
	ce := h.get(.content_encoding) or { '' }
	if ce != '' && ce.to_lower() != 'identity' {
		return StatusError{
			status: Status{
				code:    .internal
				message: 'unexpected content-encoding'
			}
		}
	}
	// net.http merges leading headers and trailers, headers first: a leading
	// grpc-status: 0 would otherwise mask the trailer's real outcome
	if statuses.len == 0 {
		return StatusError{
			status: Status{
				code:    .unknown
				message: 'missing grpc-status'
			}
		}
	}
	if statuses.len > 1 || h.custom_values('grpc-message').len > 1 {
		return StatusError{
			status: Status{
				code:    .internal
				message: 'more than one grpc-status or grpc-message'
			}
		}
	}
	gs := statuses[0]
	// .int() parses garbage as 0, which would read as OK — reject first
	if gs.len == 0 || !gs.bytes().all(it >= `0` && it <= `9`) {
		return StatusError{
			status: Status{
				code:    .unknown
				message: printable_text('malformed grpc-status `${gs}`')
			}
		}
	}
	code := code_from_int(gs.int()) or {
		return StatusError{
			status: Status{
				code:    .unknown
				message: err.msg()
			}
		}
	}
	if code != .ok {
		return StatusError{
			status: Status{
				code:    code
				message: printable_text(percent_decode(h.get_custom('grpc-message') or { '' }))
				details: status_details(h, code)
			}
		}
	}
	// decode one frame at a time and stop one past max_msgs: a body packed
	// with empty frames costs many times its size once every frame is held
	mut payloads := [][]u8{}
	mut off := 0
	for off < body.len && (max_msgs == 0 || payloads.len <= max_msgs) {
		f, n := decode_frame(body[off..]) or { return frame_error(err) }
		if n == 0 {
			return StatusError{
				status: Status{
					code:    .internal
					message: 'truncated frame at offset ${off}'
				}
			}
		}
		if f.compressed {
			// the client offers no encoding, so the peer broke the protocol
			return StatusError{
				status: Status{
					code:    .internal
					message: 'compressed response not supported'
				}
			}
		}
		payloads << f.payload
		off += n
	}
	return payloads
}

// max_details_bin is the longest grpc-status-details-bin trailer the client
// decodes. Details ride in the headers, which gRPC peers keep to a few KiB.
const max_details_bin = 64 * 1024

// status_details reads a failed call's typed error details from the
// grpc-status-details-bin trailer: base64, padded or not, of a
// google.rpc.Status. grpc-status and grpc-message stay the outcome: a trailer
// that is missing, repeated, oversized, malformed, or that speaks for another
// status code gives no details, never a different error.
fn status_details(h http.Header, code Code) []ErrorDetail {
	vals := h.custom_values('grpc-status-details-bin')
	if vals.len != 1 || vals[0].len > max_details_bin {
		return []
	}
	raw := decode_bin_header(vals[0]) or { return [] }
	return decode_rpc_status_details(raw, code) or { []ErrorDetail{} }
}

// decode_bin_header reads a `-bin` metadata value: standard base64, with or
// without padding. V's decoder takes whole 4-character groups only and does
// not report a bad character, so both are settled here.
fn decode_bin_header(s string) ?[]u8 {
	body := s.trim_right('=')
	if body.len == 0 || s.len - body.len > 2 || body.len % 4 == 1 {
		return none
	}
	for c in body {
		if !c.is_alnum() && c != `+` && c != `/` {
			return none
		}
	}
	return base64.decode(body + '='.repeat((4 - body.len % 4) % 4))
}

// decode_rpc_status_details returns the details of an encoded
// google.rpc.Status (field 3, repeated Any), provided its code (field 1) is
// `code`. An Any's type_url loses the `type.googleapis.com/` prefix, the
// reverse of encode_rpc_status; the name is peer text and is cleaned like a
// status message.
fn decode_rpc_status_details(b []u8, code Code) ![]ErrorDetail {
	mut out := []ErrorDetail{}
	mut said := 0
	mut d := protobuf.Decoder{
		buf: b
	}
	for d.more() {
		field, wt := d.read_tag()!
		if field == 1 && wt == .varint {
			said = d.read_int32()!
		} else if field == 3 && wt == .len_delim {
			mut a := protobuf.Decoder{
				buf: d.read_view()!
			}
			mut type_url := ''
			mut value := []u8{}
			for a.more() {
				f, awt := a.read_tag()!
				if f == 1 && awt == .len_delim {
					type_url = a.read_string()!
				} else if f == 2 && awt == .len_delim {
					value = a.read_bytes()!
				} else {
					a.skip(awt)!
				}
			}
			out << ErrorDetail{
				type_name: printable_text(type_url.trim_string_left('type.googleapis.com/'))
				value:     value
			}
		} else {
			d.skip(wt)!
		}
	}
	if said != int(code) {
		return error('grpc-status-details-bin is for status ${said}')
	}
	return out
}

// metadata_error reports a request header net.http refuses (a bad name, CR or
// LF in a value, too many fields) as the StatusError every call returns.
fn metadata_error(key string, err IError) StatusError {
	return StatusError{
		status: Status{
			code:    .internal
			message: printable_text('metadata `${key}`: ${err.msg()}')
		}
	}
}

// frame_error keeps decode_frame's own status (resource_exhausted for an
// oversized frame) and makes any other framing fault internal.
fn frame_error(err IError) StatusError {
	if err is StatusError {
		return err
	}
	return StatusError{
		status: Status{
			code:    .internal
			message: err.msg()
		}
	}
}

// parse_unary_response is parse_response constrained to exactly one message.
fn parse_unary_response(status_code int, h http.Header, body []u8) ![]u8 {
	payloads := parse_response(status_code, h, body, 1)!
	if payloads.len != 1 {
		got := if payloads.len == 0 { 'none' } else { 'more' }
		return StatusError{
			status: Status{
				code:    .unimplemented
				message: 'expected 1 response message, got ${got}'
			}
		}
	}
	return payloads[0]
}

// HTTP status to gRPC code, per the gRPC-over-HTTP/2 spec
fn code_from_http(status int) Code {
	return match status {
		400 { Code.internal }
		401 { Code.unauthenticated }
		403 { Code.permission_denied }
		404 { Code.unimplemented }
		429, 502, 503, 504 { Code.unavailable }
		else { Code.unknown }
	}
}
