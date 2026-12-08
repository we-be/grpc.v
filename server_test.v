module grpc

import net.http
import net
import time

// echoes the body back for one path, errors for another
struct FakeService {
mut:
	last_codec Codec
}

fn (mut s FakeService) call(path string, codec Codec, body []u8, mut ctx ServerContext) !([]u8, bool) {
	s.last_codec = codec
	match path {
		'/t.Echo/Panic' { panic('handler panic') }
		'/t.Echo/Slow' {
			time.sleep(15 * time.millisecond)
			return body, true
		}
		'/t.Echo/Do' {
			return body, true
		}
		'/t.Echo/Peer' {
			return ctx.header('remote-addr').bytes(), true
		}
		'/t.Echo/Meta' {
			// echo a request header into a response header + trailer, so
			// tests can exercise the ServerContext round-trip without a socket
			ctx.set_header('x-out', ctx.header('x-in'))
			ctx.set_trailer('x-tr', ctx.header('x-in'))
			return body, true
		}
		'/t.Echo/Detail' {
			return StatusError{
				status: Status{
					code:    .failed_precondition
					message: 'needs detail'
					details: [
						ErrorDetail{
							type_name: 'test.Detail'
							value:     [u8(1), 2, 3]
						},
					]
				}
			}
		}
		'/t.Echo/Boom' {
			return StatusError{
				status: Status{
					code:    .not_found
					message: 'nope'
				}
			}
		}
		'/t.Echo/Stop' {
			return StatusError{
				status: Status{
					code: .cancelled
				}
			}
		}
		'/t.Echo/Fail' {
			// a plain (non-StatusError) failure, e.g. a body that failed to decode
			return error('handler blew up')
		}
		else {
			return []u8{}, false
		}
	}
}

fn post(mut s ConnectServer, path string, ct string, body string) http.Response {
	mut h := http.new_header()
	h.add(.content_length, body.len.str())
	if ct != '' {
		h.add(.content_type, ct)
	}
	return s.handle(http.Request{
		method: .post
		url:    path
		data:   body
		header: h
	})
}

fn server() ConnectServer {
	mut s := ConnectServer{}
	s.mount(FakeService{})
	return s
}

fn test_proto_roundtrip() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Do', 'application/proto', 'payload')
	assert resp.status_code == 200
	assert resp.body == 'payload'
	assert resp.header.get(.content_type) or { '' } == 'application/proto'
}

fn test_json_codec_selected() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Do', 'application/json; charset=utf-8', '{"a":1}')
	assert resp.status_code == 200
	assert resp.header.get(.content_type) or { '' } == 'application/json'
}

fn test_status_error_mapping() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Boom', 'application/proto', '')
	assert resp.status_code == 404
	assert resp.body.contains('"code":"not_found"')
	assert resp.body.contains('"message":"nope"')
	assert resp.header.get(.content_type) or { '' } == 'application/json'
}

fn test_canceled_spelling_and_499() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Stop', 'application/proto', '')
	assert resp.status_code == 499
	assert resp.body.contains('"code":"canceled"')
}

fn test_unknown_procedure() {
	mut s := server()
	resp := post(mut s, '/t.Other/Nope', 'application/proto', '')
	// Connect maps a routing miss to HTTP 404 with the unimplemented code
	assert resp.status_code == 404
	assert resp.body.contains('unimplemented')
}

fn test_non_post_rejected() {
	mut s := server()
	resp := s.handle(http.Request{
		method: .get
		url:    '/t.Echo/Do'
	})
	assert resp.status_code == 405
}

fn test_unsupported_codec() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Do', 'text/xml', '<x/>')
	assert resp.status_code == 415
}

fn test_compression_refused() {
	mut s := server()
	mut h := http.new_header()
	h.add(.content_type, 'application/proto')
	h.add(.content_length, '0')
	h.add(.content_encoding, 'gzip')
	resp := s.handle(http.Request{
		method: .post
		url:    '/t.Echo/Do'
		data:   'x'
		header: h
	})
	assert resp.status_code == 501
	assert (resp.header.get(.accept_encoding) or { '' }) == 'identity'
}

fn test_non_status_error_becomes_internal() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Fail', 'application/proto', '')
	assert resp.status_code == 500
	assert resp.body.contains('"code":"internal"')
	assert resp.body.contains('handler blew up')
}

fn test_missing_content_type_rejected() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Do', '', 'x')
	assert resp.status_code == 415
}

fn test_identity_encoding_allowed() {
	mut s := server()
	mut h := http.new_header()
	h.add(.content_type, 'application/proto')
	h.add(.content_length, '0')
	h.add(.content_encoding, 'identity')
	resp := s.handle(http.Request{
		method: .post
		url:    '/t.Echo/Do'
		data:   'ok'
		header: h
	})
	assert resp.status_code == 200
	assert resp.body == 'ok'
}

fn test_query_string_stripped_from_path() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Do?trace=1', 'application/proto', 'q')
	assert resp.status_code == 200
	assert resp.body == 'q'
}

// pins the full Connect error-code table (connectrpc.com/docs/protocol#error-codes)
// to both the HTTP status and the wire code name, for every gRPC code — the
// interop only exercises one, so these guard the other 16 without a socket.
fn test_connect_error_code_table() {
	cases := [
		Code.cancelled,
		.unknown,
		.invalid_argument,
		.deadline_exceeded,
		.not_found,
		.already_exists,
		.permission_denied,
		.resource_exhausted,
		.failed_precondition,
		.aborted,
		.out_of_range,
		.unimplemented,
		.internal,
		.unavailable,
		.data_loss,
		.unauthenticated,
	]
	want_status := {
		Code.cancelled:       499
		.unknown:             500
		.invalid_argument:    400
		.deadline_exceeded:   504
		.not_found:           404
		.already_exists:      409
		.permission_denied:   403
		.resource_exhausted:  429
		.failed_precondition: 400
		.aborted:             409
		.out_of_range:        400
		.unimplemented:       501
		.internal:            500
		.unavailable:         503
		.data_loss:           500
		.unauthenticated:     401
	}
	for c in cases {
		resp := connect_error_response(c, 'x', ServerContext{})
		assert resp.status_code == want_status[c], '${c}: got HTTP ${resp.status_code}'
		// cancelled is the one code whose wire name diverges from the enum (US spelling)
		name := if c == .cancelled { 'canceled' } else { c.str() }
		assert resp.body.contains('"code":"${name}"'), '${c}: body ${resp.body}'
	}
}

fn test_response_metadata_roundtrip() {
	mut s := server()
	mut h := http.new_header()
	h.add(.content_type, 'application/proto')
	h.add(.content_length, '0')
	h.add_custom('x-in', 'hello') or {}
	resp := s.handle(http.Request{
		method: .post
		url:    '/t.Echo/Meta'
		data:   'body'
		header: h
	})
	assert resp.status_code == 200
	// leading metadata is a plain response header
	assert resp.header.get_custom('x-out', exact: true) or { '' } == 'hello'
	// trailing metadata rides as a Trailer--prefixed response header
	assert resp.header.get_custom('trailer-x-tr', exact: true) or { '' } == 'hello'
}

fn test_error_details_serialized() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Detail', 'application/proto', '')
	assert resp.status_code == 400
	assert resp.body.contains('"code":"failed_precondition"')
	assert resp.body.contains('"type":"test.Detail"')
	// base64 of [1, 2, 3] is AQID
	assert resp.body.contains('"value":"AQID"')
}

fn test_receive_limit_rejects_oversized_body() {
	mut s := server()
	s.max_receive_bytes = 4
	over := post(mut s, '/t.Echo/Do', 'application/proto', 'toolong')
	assert over.status_code == 429
	assert over.body.contains('"code":"resource_exhausted"')
	assert over.body.contains('message size 7 is larger than configured max 4')
	// exactly at the limit still reaches the handler
	at := post(mut s, '/t.Echo/Do', 'application/proto', 'four')
	assert at.status_code == 200
	assert at.body == 'four'
}

fn test_receive_limit_zero_is_unlimited() {
	mut s := server()
	big := 'x'.repeat(1 << 16)
	resp := post(mut s, '/t.Echo/Do', 'application/proto', big)
	assert resp.status_code == 200
	assert resp.body.len == big.len
}

fn test_connect_default_receive_limit_is_bounded() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Do', 'application/proto', 'x'.repeat(4 * 1024 * 1024 + 1))
	assert resp.status_code == 429
}

fn test_servers_report_bind_failure() {
	mut occupied := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { occupied.close() or {} }
	addr := occupied.addr()!.str()
	mut gs := GrpcServer{ addr: addr }
	if _ := gs.listen_and_serve() {
		assert false
	}
	mut cs := ConnectServer{ addr: addr }
	if _ := cs.listen_and_serve() {
		assert false
	}
}

fn assert_body_head_rejected(mut srv http.Server, size string) ! {
	spawn srv.listen_and_serve()
	srv.wait_till_running()!
	defer { srv.close() }
	mut conn := net.dial_tcp(srv.addr)!
	defer { conn.close() or {} }
	conn.set_read_timeout(2 * time.second)
	conn.write_string('POST /t.Echo/Do HTTP/1.1\r\nHost: localhost\r\nContent-Length: ${size}\r\n\r\n')!
	mut buf := []u8{len: 256}
	n := conn.read(mut buf)!
	assert buf[..n].bytestr().starts_with('HTTP/1.1 413 ')
}

fn test_http1_body_limits_reject_declared_length_before_reading() {
	for size in ['65', '2147483647'] {
		mut cs := ConnectServer{
			addr:                 '127.0.0.1:0'
			max_receive_bytes:    32
			worker_num:           1
			show_startup_message: false
		}
		mut ch := cs.http_server()!
		assert ch.max_http1_request_body_size == 64
		assert_body_head_rejected(mut ch, size)!
		mut gs := GrpcServer{
			addr:                 '127.0.0.1:0'
			max_receive_bytes:    59
			worker_num:           1
			show_startup_message: false
		}
		mut gh := gs.http_server()!
		assert gh.max_http1_request_body_size == 64
		assert_body_head_rejected(mut gh, size)!
	}
}

fn test_connect_tls_configuration_is_forwarded_and_requires_a_pair() {
	mut s := ConnectServer{
		addr:                   '127.0.0.1:0'
		cert:                   'certificate PEM'
		cert_key:               'private key PEM'
		in_memory_verification: true
	}
	h := s.http_server()!
	assert h.cert == s.cert
	assert h.cert_key == s.cert_key
	assert h.in_memory_verification
	s.cert_key = ''
	if _ := s.http_server() {
		assert false
	}
}

fn test_request_metadata_preserves_mixed_case_values() {
	mut h := http.new_header()
	h.add_custom('X-Tok', 'a')!
	h.add_custom('x-tok', 'b')!
	assert request_metadata(h)['x-tok'] == ['a', 'b']
}

fn test_connect_response_metadata_cannot_change_framing() {
	mut ctx := ServerContext{}
	for k in ['content-length', 'content-type', 'transfer-encoding', 'connection', 'trailer-x',
		'connect-protocol-version'] {
		ctx.set_header(k, 'bad')
		ctx.set_trailer(k, 'bad')
	}
	mut resp := http.Response{}
	apply_metadata(mut resp, ctx)
	assert resp.header.keys() == ['trailer-trailer-x']
}

fn test_handler_error_with_ok_status_is_unknown() {
	status := Status{ code: .ok }
	cs := connect_error(status, ServerContext{})
	assert cs.body.contains('"code":"unknown"')
	gs := grpc_error(status, ServerContext{})
	assert (gs.trailers.get_custom('grpc-status') or { '' }) == '2'
}

fn test_connect_loopback_rejects_rebound_and_missing_hosts() {
	mut s := server()
	s.addr = '127.0.0.1:8123'
	for host in ['attacker.example:8123', '', 'localhost:9999'] {
		mut h := http.new_header()
		h.add(.content_type, 'application/proto')
		h.add(.content_length, '0')
		resp := s.handle(http.Request{ method: .post, host: host, url: '/t.Echo/Do', header: h })
		assert resp.status_code == 421
	}
}

fn test_request_peer_survives_a_full_header_table() {
	mut h := http.new_header()
	h.add(.content_type, 'application/proto')
	h.add(.content_length, '0')
	for i in 0 .. 48 { h.add_custom('x-${i}', 'v')! }
	mut s := server()
	resp := s.handle(http.Request{ method: .post, url: '/t.Echo/Peer', remote_addr: '127.0.0.1:4242', header: h })
	assert resp.body == '127.0.0.1:4242'
}

fn test_connect_loopback_and_explicit_hosts_are_accepted() {
	mut s := server()
	s.addr = '127.0.0.1:8123'
	for host in ['localhost:8123', '127.0.0.1:8123', '[::1]:8123'] {
		assert s.accepts_host(host)
	}
	s.allowed_hosts = ['service.example:8123']
	assert s.accepts_host('SERVICE.EXAMPLE:8123')
	assert !s.accepts_host('localhost:8123')
	ctx := server_context(http.Request{ remote_addr: '127.0.0.1:1234', host: 'service.example:8123' })
	assert ctx.peer == '127.0.0.1:1234'
	assert ctx.authority == 'service.example:8123'
}

fn test_connect_head_has_no_body_and_advertises_post() {
	mut s := server()
	s.addr = '127.0.0.1:8123'
	resp := s.handle(http.Request{ method: .head, host: 'unrecognized.example:8123', url: '/t.Echo/Do' })
	assert resp.status_code == 405
	assert resp.body == ''
	assert (resp.header.get(.content_length) or { '' }) == '0'
	assert (resp.header.get(.allow) or { '' }) == 'POST'
}

fn test_connect_media_types_require_exact_names_and_utf8() {
	mut s := server()
	for ct in ['application/jsonx', 'application/protobuf', 'application/json; charset=latin1'] {
		assert post(mut s, '/t.Echo/Do', ct, '{}').status_code == 415
	}
	assert post(mut s, '/t.Echo/Do', 'Application/JSON; charset="UTF-8"', '{}').status_code == 200
}

fn test_connect_protocol_version_is_validated() {
	mut s := server()
	mut h := http.new_header()
	h.add(.content_type, 'application/proto')
	h.add(.content_length, '0')
	h.add_custom('connect-protocol-version', '2')!
	resp := s.handle(http.Request{ method: .post, url: '/t.Echo/Do', header: h })
	assert resp.status_code == 400
}

fn test_connect_routes_absolute_request_targets() {
	mut s := server()
	resp := post(mut s, 'http://localhost/t.Echo/Do?trace=1', 'application/proto', 'payload')
	assert resp.status_code == 200
	assert resp.body == 'payload'
}

fn test_connect_rejects_structural_amplification_before_json_codec() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Do', 'application/json', '[' + '0,'.repeat(65537) + '0]')
	assert resp.status_code == 429
}

fn test_connect_rejects_missing_or_ambiguous_body_framing() {
	mut s := server()
	for lengths in [[]string{}, ['+1'], ['1', '1']] {
		mut h := http.new_header()
		h.add(.content_type, 'application/proto')
		for length in lengths { h.add(.content_length, length) }
		resp := s.handle(http.Request{ method: .post, url: '/t.Echo/Do', header: h })
		assert resp.status_code == 400
		assert (resp.header.get(.connection) or { '' }) == 'close'
	}
}

fn test_json_structural_guard_ignores_string_contents() {
	assert json_structurals_within_limit('{"s":"[,\\\"{:"}', 2)
	assert !json_structurals_within_limit('[0,0,0]', 2)
}

fn test_connect_errors_have_bounded_valid_text() {
	resp := connect_error(Status{ code: .internal, message: '\xff\x1b' + 'x'.repeat(10000) }, ServerContext{})
	assert !resp.body.contains('\xff')
	assert !resp.body.contains('\\u001b')
	assert resp.body.len < 9000
	mut s := server()
	unsupported := post(mut s, '/t.Echo/Do', 'text/html', '')
	assert (unsupported.header.get(.x_content_type_options) or { '' }) == 'nosniff'
	assert !unsupported.body.contains('text/html')
}

fn test_connect_handler_panic_is_internal() {
	mut s := server()
	resp := post(mut s, '/t.Echo/Panic', 'application/proto', '')
	assert resp.status_code == 500
	assert resp.body.contains('"code":"internal"')
	assert post(mut s, '/t.Echo/Do', 'application/proto', 'ok').status_code == 200
}

fn test_connect_deadline_prevents_dispatch_and_rejects_late_results() {
	mut s := server()
	for ms in ['0', '1'] {
		mut h := http.new_header()
		h.add(.content_type, 'application/proto')
		h.add(.content_length, '0')
		h.add_custom('connect-timeout-ms', ms)!
		path := if ms == '0' { '/t.Echo/Panic' } else { '/t.Echo/Slow' }
		resp := s.handle(http.Request{ method: .post, url: path, header: h })
		assert resp.status_code == 504
	}
}

fn test_server_deadline_parsing_is_bounded_and_visible_to_handlers() {
	assert parse_server_timeout('99999999H', true)! > 0
	assert parse_server_timeout('1u', true)! == time.microsecond
	assert parse_server_timeout('9999999999', false)! > 0
	if _ := parse_server_timeout('1x', true) {
		assert false
	}
	if _ := parse_server_timeout('nope', false) {
		assert false
	}
	ctx := ServerContext{ deadline: time.now().add(-time.second) }
	assert ctx.deadline_exceeded()
	if _ := ctx.check_deadline() {
		assert false
	}
}

fn test_error_text_preserves_valid_whitespace() {
	assert safe_status_message('line\r\n\t☻') == 'line\r\n\t☻'
}

fn test_servers_preserve_implicit_ephemeral_listen_address() {
	mut cs := ConnectServer{}
	mut ch := cs.http_server()!
	ch.listener.close()!
	mut gs := GrpcServer{}
	mut gh := gs.http_server()!
	gh.listener.close()!
}

fn test_connect_media_parameters_support_quoted_delimiters() {
	mut s := server()
	assert post(mut s, '/t.Echo/Do', 'application/json; note="a;b"; charset=utf-8', '{}').status_code == 200
	assert post(mut s, '/t.Echo/Do', 'application/json; charset="utf-8"; charset=UTF-8', '{}').status_code == 200
	assert post(mut s, '/t.Echo/Do', 'application/json; charset=utf-8 junk', '{}').status_code == 415
}
