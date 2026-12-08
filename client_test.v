module grpc

import compress.gzip
import encoding.base64
import encoding.utf8
import net
import net.http
import os
import time

fn hdr(pairs map[string]string) http.Header {
	mut h := http.new_header()
	for k, v in pairs {
		h.add_custom(k, v) or { panic(err) }
	}
	return h
}

const ok_hdr = {
	'content-type': 'application/grpc+proto'
	'grpc-status':  '0'
}

fn expect_status(status_code int, h http.Header, body []u8, want Code, msg_part string) {
	if _ := parse_unary_response(status_code, h, body) {
		assert false, 'expected StatusError ${want}'
	} else {
		if err is StatusError {
			assert err.status.code == want, 'got ${err.status.code}: ${err.status.message}'
			assert err.status.message.contains(msg_part), err.status.message
		} else {
			assert false, 'not a StatusError: ${err.msg()}'
		}
	}
}

fn test_ok_response() ! {
	payload := 'response bytes'.bytes()
	body := encode_frame(payload, false)
	got := parse_unary_response(200, hdr(ok_hdr), body)!
	assert got == payload
}

fn test_error_status_with_percent_message() {
	h := hdr({
		'content-type': 'application/grpc+proto'
		'grpc-status':  '3'
		'grpc-message': 'bad%20arg%3A%20id'
	})
	expect_status(200, h, [], .invalid_argument, 'bad arg: id')
}

fn test_missing_grpc_status() {
	h := hdr({
		'content-type': 'application/grpc+proto'
	})
	expect_status(200, h, [], .unknown, 'missing grpc-status')
}

fn test_malformed_grpc_status() {
	h := hdr({
		'content-type': 'application/grpc+proto'
		'grpc-status':  'abc'
	})
	expect_status(200, h, [], .unknown, 'malformed')
}

fn test_out_of_range_grpc_status() {
	h := hdr({
		'content-type': 'application/grpc+proto'
		'grpc-status':  '99'
	})
	expect_status(200, h, [], .unknown, 'invalid status code')
}

fn test_http_error_mapping() {
	expect_status(404, hdr({}), [], .unimplemented, 'HTTP 404')
	expect_status(503, hdr({}), [], .unavailable, 'HTTP 503')
	expect_status(418, hdr({}), [], .unknown, 'HTTP 418')
}

fn test_wrong_content_type() {
	h := hdr({
		'content-type': 'text/html'
		'grpc-status':  '0'
	})
	expect_status(200, h, [], .unknown, 'content-type')
}

fn test_multiple_frames_rejected() {
	mut body := encode_frame('a'.bytes(), false)
	body << encode_frame('b'.bytes(), false)
	expect_status(200, hdr(ok_hdr), body, .unimplemented, 'expected 1')
}

fn test_compressed_frame_rejected() {
	body := encode_frame('a'.bytes(), true)
	expect_status(200, hdr(ok_hdr), body, .internal, 'compressed')
}

fn test_percent_decode() {
	assert percent_decode('plain') == 'plain'
	assert percent_decode('a%20b%3a%3B') == 'a b:;'
	assert percent_decode('bad%zz%2') == 'bad%zz%2'
	assert percent_decode('%F0%9F%9A%80') == '🚀'
}

// Loopback peers for the transport tests. A throwaway self-signed P-256 cert
// for localhost and 127.0.0.1, valid until 2126; no real trust rides on it.
const test_cert = '-----BEGIN CERTIFICATE-----
MIIBejCCASCgAwIBAgIUHPQ+c5srFd3anneAEmb+j5MCfp0wCgYIKoZIzj0EAwIw
FDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIwODAxMTcwM1oYDzIxMjYxMTE0
MDExNzAzWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIBBggqhkjO
PQMBBwNCAARpV7VcZvUBOBUBYAUmmd7J7sbcg5ZU7MZBzTrgNQgAy4O7mr9+XMB8
5hYnj0NmvNWjhhr81GWJ1b7oTrWha9alo04wTDAdBgNVHQ4EFgQUVqpa5X7aRmOF
FN1jztpocSQ6rUMwDwYDVR0TAQH/BAUwAwEB/zAaBgNVHREEEzARgglsb2NhbGhv
c3SHBH8AAAEwCgYIKoZIzj0EAwIDSAAwRQIgUYemIJ7OV0dpd6L5ooAyPJAMFOJs
nxRQFPTN0RioI8cCIQD00jbf9GQPgpgnDToguVr7p6Cz5MZ7p1FuvlePOuz+Uw==
-----END CERTIFICATE-----
'

const test_key = '-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgsqHXrE6sCl4edWzs
A88q1Uyg2YenJgNfY0maNujhnmmhRANCAARpV7VcZvUBOBUBYAUmmd7J7sbcg5ZU
7MZBzTrgNQgAy4O7mr9+XMB85hYnj0NmvNWjhhr81GWJ1b7oTrWha9al
-----END PRIVATE KEY-----
'

// Peer answers every request with one canned reply and reports each arrival's
// host on hits, so a test can count what reached it.
struct Peer {
	hits    chan string = chan string{cap: 16}
	status  int         = 200
	header  map[string]string
	trailer map[string]string
	body    []u8
}

fn (mut p Peer) handle(req http.Request) http.Response {
	p.hits <- req.host
	mut h := http.new_header()
	for k, v in p.header {
		h.add_custom(k, v) or {}
	}
	mut t := http.new_header()
	for k, v in p.trailer {
		t.add_custom(k, v) or {}
	}
	return http.Response{
		status_code: p.status
		header:      h
		trailers:    t
		body:        p.body.bytestr()
	}
}

// grpc_ok_peer replies like a gRPC server; HTTP/1.1 has no trailers, so
// there the status rides in the headers.
fn grpc_ok_peer(h2 bool) Peer {
	mut h := {
		'content-type': 'application/grpc+proto'
	}
	mut t := map[string]string{}
	if h2 {
		t['grpc-status'] = '0'
	} else {
		h['grpc-status'] = '0'
	}
	return Peer{
		header:  h
		trailer: t
		body:    encode_frame('pong'.bytes(), false)
	}
}

struct TestServer {
mut:
	srv &http.Server
	th  thread
pub:
	url string
}

fn serve(p Peer, tls bool, h2 bool) TestServer {
	port := free_port()
	mut srv := &http.Server{
		addr:                   '127.0.0.1:${port}'
		handler:                p
		enable_http2:           h2
		cert:                   if tls { test_cert } else { '' }
		cert_key:               if tls { test_key } else { '' }
		in_memory_verification: true
		worker_num:             2
		show_startup_message:   false
	}
	th := spawn srv.listen_and_serve()
	srv.wait_till_running() or { panic(err) }
	scheme := if tls { 'https' } else { 'http' }
	return TestServer{
		srv: srv
		th:  th
		url: '${scheme}://127.0.0.1:${port}'
	}
}

fn (mut s TestServer) stop() {
	s.srv.close()
	s.th.wait()
}

fn free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	l.close() or {}
	return port
}

// trusted_ca writes the test cert where ca_file can read it.
fn trusted_ca() string {
	path := os.join_path(os.vtmp_dir(), 'grpc_client_test_ca_${os.getpid()}.pem')
	os.write_file(path, test_cert) or { panic(err) }
	return path
}

fn testsuite_end() {
	http.close_idle_connections()
	os.rm(os.join_path(os.vtmp_dir(), 'grpc_client_test_ca_${os.getpid()}.pem')) or {}
}

fn test_tls_certificate_is_validated() {
	mut s := serve(grpc_ok_peer(true), true, true)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
	}
	if _ := c.unary('/t.T/M', 'ping'.bytes()) {
		assert false, 'a certificate no CA vouches for was accepted'
	}
	c.options = [ca_file(trusted_ca())]
	got := c.unary('/t.T/M', 'ping'.bytes()) or { panic(err) }
	assert got.payload == 'pong'.bytes()
	// a configured client cert that cannot be loaded fails rather than being dropped
	if _ := c.unary('/t.T/M', 'ping'.bytes(), client_cert('/nonexistent.pem', '/nonexistent.key')) {
		assert false, 'client_cert was ignored'
	}
}

fn test_redirect_not_followed() {
	sinkp := grpc_ok_peer(false)
	mut sink := serve(sinkp, false, false)
	mut s := serve(Peer{
		status: 307
		header: {
			'location': '${sink.url}/t.T/M'
		}
	}, true, true)
	defer {
		s.stop()
		sink.stop()
	}
	mut c := Client{
		base_url: s.url
		options:  [ca_file(trusted_ca())]
	}
	if _ := c.unary('/t.T/M', 'secret'.bytes(), header('x-api-key', 'k')) {
		assert false, 'redirected call reported success'
	}
	assert sinkp.hits.len == 0, 'body and metadata followed the redirect'
}

fn test_failed_call_not_replayed() {
	// more fields than net.http's Header holds fail the call after the
	// handler ran — a failure the transport must not answer by resending
	mut many := map[string]string{}
	for i in 0 .. 30 {
		many['x-f${i}'] = 'v'
	}
	p := Peer{
		header:  many
		trailer: many
	}
	mut s := serve(p, true, true)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
		options:  [ca_file(trusted_ca())]
	}
	c.unary('/t.T/M', 'put'.bytes()) or {}
	assert p.hits.len == 1
}

fn test_call_metadata_not_aliased() {
	mut c := Client{}
	c.metadata['x-k'] << 'D' // leaves spare capacity a shallow copy would share
	a := c.call_config([header('x-k', 'A')])
	b := c.call_config([header('x-k', 'B')])
	assert a.metadata['x-k'] == ['D', 'A']
	assert b.metadata['x-k'] == ['D', 'B']
	assert c.metadata['x-k'] == ['D']
}

fn test_http1_reply_rejected() {
	mut s := serve(grpc_ok_peer(false), true, false)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
		options:  [ca_file(trusted_ca())]
	}
	if _ := c.unary('/t.T/M', 'ping'.bytes()) {
		assert false, 'HTTP/1.1 reply accepted as gRPC'
	}
}

fn test_cleartext_base_url_refused() {
	p := grpc_ok_peer(false)
	mut s := serve(p, false, false)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
	}
	if _ := c.unary('/t.T/M', 'secret'.bytes(), header('authorization', 'Bearer t')) {
		assert false, 'cleartext call succeeded'
	}
	assert p.hits.len == 0, 'metadata and body went out in cleartext'
}

fn test_compressed_reply_rejected() {
	// net.http inflates any content-encoding, unbounded, before grpc.v runs;
	// gRPC never uses it
	p := Peer{
		header:  {
			'content-type':     'application/grpc+proto'
			'content-encoding': 'gzip'
		}
		trailer: {
			'grpc-status': '0'
		}
		body:    gzip.compress(encode_frame('pong'.bytes(), false)) or { panic(err) }
	}
	mut s := serve(p, true, true)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
		options:  [ca_file(trusted_ca())]
	}
	if _ := c.unary('/t.T/M', 'ping'.bytes()) {
		assert false, 'gzip reply accepted'
	}
	h := hdr({
		'content-type':     'application/grpc+proto'
		'grpc-status':      '0'
		'content-encoding': 'br'
	})
	expect_status(200, h, encode_frame('a'.bytes(), false), .internal, '')
}

fn test_response_capped_while_receiving() {
	mut body := encode_frame([]u8{len: int(max_frame_len)}, false)
	body << encode_frame('x'.bytes(), false)
	mut s := serve(Peer{
		header:  {
			'content-type': 'application/grpc+proto'
		}
		trailer: {
			'grpc-status': '0'
		}
		body:    body
	}, true, true)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
		options:  [ca_file(trusted_ca())]
	}
	if _ := c.server_stream('/t.T/M', 'ping'.bytes()) {
		assert false, 'oversized response accepted'
	} else {
		assert err is StatusError
		assert (err as StatusError).status.code == .resource_exhausted
	}
}

fn test_grpc_status_must_be_single() {
	// a leading grpc-status: 0 must not mask the trailer's failure
	mut h := hdr(ok_hdr)
	h.add_custom('grpc-status', '13') or { panic(err) }
	expect_status(200, h, encode_frame('a'.bytes(), false), .internal, '')
}

fn test_deadline_bounds_whole_call() {
	// accepts TCP, never answers the TLS handshake
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	defer {
		l.close() or {}
	}
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	mut c := Client{
		base_url: 'https://127.0.0.1:${port}'
	}
	start := time.now()
	if _ := c.unary('/t.T/M', 'ping'.bytes(), timeout(300 * time.millisecond)) {
		assert false, 'silent peer answered'
	} else {
		assert err is StatusError
		assert (err as StatusError).status.code == .deadline_exceeded
	}
	assert time.since(start) < 2 * time.second
}

fn test_metadata_cannot_override_authority() {
	p := grpc_ok_peer(true)
	mut s := serve(p, true, true)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
		options:  [ca_file(trusted_ca())]
	}
	c.unary('/t.T/M', 'ping'.bytes(), header('host', 'evil.example')) or { panic(err) }
	assert <-p.hits == s.url.all_after('https://')
}

fn test_path_cannot_change_origin() {
	other := grpc_ok_peer(true)
	mut s := serve(other, true, true)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: 'https://127.0.0.1:${free_port()}'
		options:  [ca_file(trusted_ca())]
	}
	if _ := c.unary('@${s.url.all_after('https://')}/t.T/M', 'ping'.bytes()) {
		assert false, 'call went to another origin'
	}
	assert other.hits.len == 0
}

fn test_peer_text_sanitized() {
	// a hostile grpc-message must not carry terminal escapes or invalid UTF-8
	h := hdr({
		'content-type': 'application/grpc+proto'
		'grpc-status':  '3'
		'grpc-message': '%1B%5B31mX%00%FF'
	})
	if _ := parse_unary_response(200, h, []) {
		assert false, 'error status read as OK'
	} else {
		msg := (err as StatusError).status.message
		assert utf8.validate_str(msg)
		assert !msg.bytes().any(it < 0x20 || it == 0x7f), msg.bytes().hex()
	}
	msg := transport_error(error('peer said \x1b[2J'), false).status.message
	assert !msg.contains('\x1b')
}

fn failed_with_details_bin(bin string) Status {
	h := hdr({
		'content-type':            'application/grpc+proto'
		'grpc-status':             '9'
		'grpc-message':            'no'
		'grpc-status-details-bin': bin
	})
	if _ := parse_unary_response(200, h, []) {
		assert false, 'error status read as OK'
	} else {
		return (err as StatusError).status
	}
	return Status{}
}

fn test_error_details_reach_the_caller() {
	// what GrpcServer writes comes back as it was given, padded or not
	st := Status{
		code:    .failed_precondition
		message: 'no'
		details: [
			ErrorDetail{
				type_name: 'google.rpc.ErrorInfo'
				value:     [u8(1), 2, 3]
			},
			ErrorDetail{
				type_name: 'example.com/my.Detail'
			},
		]
	}
	for bin in [encode_bin_header(encode_rpc_status(st)), base64.encode(encode_rpc_status(st))] {
		got := failed_with_details_bin(bin)
		assert got.code == st.code && got.message == st.message
		assert got.details == st.details, bin
	}
}

fn test_bad_error_details_are_dropped() {
	// the trailers alone decide the outcome; details that cannot be trusted are left out
	good := encode_bin_header(encode_rpc_status(Status{
		code:    .failed_precondition
		details: [ErrorDetail{
			type_name: 'a.B'
			value:     [u8(7)]
		}]
	}))
	other_status := encode_bin_header(encode_rpc_status(Status{
		code:    .not_found
		details: [ErrorDetail{
			type_name: 'a.B'
		}]
	}))
	assert failed_with_details_bin(good).details.len == 1
	for bin in ['!!!', good + ',' + good, good[..good.len - 2], other_status,
		'A'.repeat(max_details_bin + 4)] {
		got := failed_with_details_bin(bin)
		assert got.code == .failed_precondition && got.message == 'no', bin#[..40]
		assert got.details.len == 0, bin#[..40]
	}
	// a type name is peer text
	esc := failed_with_details_bin(encode_bin_header(encode_rpc_status(Status{
		code:    .failed_precondition
		details: [ErrorDetail{
			type_name: 'a.B\x1b[2J'
		}]
	})))
	assert esc.details.len == 1 && !esc.details[0].type_name.contains('\x1b')
}

fn test_grpc_status_beats_http_status() {
	// the HTTP status maps only a reply that carries no grpc-status
	h := hdr({
		'content-type': 'application/grpc+proto'
		'grpc-status':  '7'
	})
	expect_status(503, h, [], .permission_denied, '')
	bad := hdr({
		'content-type': 'application/grpc+proto'
		'grpc-status':  'abc'
	})
	expect_status(503, bad, [], .unknown, '')
}

fn test_expired_deadline_not_sent() {
	p := grpc_ok_peer(true)
	mut s := serve(p, true, true)
	defer {
		s.stop()
	}
	mut c := Client{
		base_url: s.url
		options:  [ca_file(trusted_ca())]
	}
	for d in [time.Duration(0), -time.second] {
		if _ := c.unary('/t.T/M', 'ping'.bytes(), timeout(d)) {
			assert false, 'expired deadline ${d} sent'
		} else {
			assert err is StatusError
			assert (err as StatusError).status.code == .deadline_exceeded
		}
	}
	assert p.hits.len == 0
}

fn test_other_grpc_codec_is_refused() {
	// +json would otherwise reach the proto decoder
	json_hdr := hdr({
		'content-type': 'application/grpc+json'
		'grpc-status':  '0'
	})
	expect_status(200, json_hdr, encode_frame('{}'.bytes(), false), .internal, 'codec')
}

fn test_client_errors_are_status_errors() {
	mut bad_flag := encode_frame('a'.bytes(), false)
	bad_flag << [u8(9), 0, 0, 0, 0]
	expect_status(200, hdr(ok_hdr), bad_flag, .internal, '')
	expect_status(200, hdr(ok_hdr), [u8(0), 0, 0], .internal, '')
	expect_status(200, hdr(ok_hdr), [u8(0), 0x7f, 0xff, 0xff, 0xff], .resource_exhausted, '')
	// a metadata value the transport refuses, caught before any I/O
	mut c := Client{
		base_url: 'https://127.0.0.1:1'
	}
	if _ := c.unary('/t.T/M', []u8{}, header('x-k', 'a\r\nb')) {
		assert false, 'CR LF in metadata accepted'
	} else {
		assert err is StatusError
		assert (err as StatusError).status.code == .internal
	}
}
