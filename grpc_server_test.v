module grpc

import net.http
import time
import encoding.base64
import protobuf

// A hand-rolled GrpcService so the server can be driven without generated
// stubs: /echo.Echo/Ok echoes every request message back and stamps leading +
// trailing metadata; /echo.Echo/Fan turns one request into three responses
// (server-streaming shape); /echo.Echo/Boom fails with a unicode message;
// /echo.Echo/Detail fails with a typed error detail attached; anything else is
// a routing miss.
struct EchoSvc {}

fn (mut e EchoSvc) grpc_call(path string, reqs [][]u8, mut ctx ServerContext) !([][]u8, bool) {
	match path {
		'/echo.Echo/Panic' { panic('handler panic') }
		'/echo.Echo/Slow' {
			time.sleep(15 * time.millisecond)
			return reqs, true
		}
		'/echo.Echo/Ok' {
			ctx.set_header('x-lead', 'L')
			ctx.set_trailer('x-trail', 'T')
			return reqs, true
		}
		'/echo.Echo/Fan' {
			return [reqs[0], reqs[0], reqs[0]], true
		}
		'/echo.Echo/Boom' {
			return StatusError{
				status: Status{
					code:    .invalid_argument
					message: 'nope 🚀'
				}
			}
		}
		'/echo.Echo/Detail' {
			return StatusError{
				status: Status{
					code:    .failed_precondition
					message: 'needs a detail'
					details: [
						ErrorDetail{
							type_name: 'google.rpc.ErrorInfo'
							value:     [u8(1), 2, 3, 4]
						},
					]
				}
			}
		}
		else {
			return [][]u8{}, false
		}
	}
}

fn grpc_request_multi(path string, payloads [][]u8) http.Request {
	mut h := http.new_header()
	h.add(.content_type, 'application/grpc+proto')
	mut body := []u8{}
	for p in payloads {
		body << encode_frame(p, false)
	}
	return http.Request{
		version: .v2_0
		method:  .post
		url:     path
		header:  h
		data:    body.bytestr()
	}
}

fn grpc_request(path string, payload []u8) http.Request {
	return grpc_request_multi(path, [payload])
}

fn new_test_server() GrpcServer {
	mut s := GrpcServer{}
	s.mount(EchoSvc{})
	return s
}

fn test_grpc_ok_frames_reply_and_sets_status_trailer() {
	mut s := new_test_server()
	msg := 'hello world'.bytes()
	resp := s.handle(grpc_request('/echo.Echo/Ok', msg))

	assert resp.status_code == 200
	ct := resp.header.get(.content_type) or { '' }
	assert ct.starts_with('application/grpc')
	// body is exactly one uncompressed frame carrying the echoed payload
	frames := decode_frames(resp.body.bytes()) or { panic(err) }
	assert frames.len == 1
	assert !frames[0].compressed
	assert frames[0].payload == msg
	// grpc-status: 0 rides in the trailers
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '0'
}

fn test_grpc_metadata_leading_vs_trailing() {
	mut s := new_test_server()
	resp := s.handle(grpc_request('/echo.Echo/Ok', 'x'.bytes()))
	// set_header -> leading response header; set_trailer -> real h2 trailer
	assert (resp.header.get_custom('x-lead') or { '' }) == 'L'
	assert (resp.trailers.get_custom('x-trail') or { '' }) == 'T'
}

fn test_grpc_server_streaming_fans_out_frames() {
	mut s := new_test_server()
	msg := 'tick'.bytes()
	resp := s.handle(grpc_request('/echo.Echo/Fan', msg))
	assert resp.status_code == 200
	// one request -> three response frames, then grpc-status: 0
	frames := decode_frames(resp.body.bytes()) or { panic(err) }
	assert frames.len == 3
	for f in frames {
		assert f.payload == msg
	}
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '0'
}

fn test_grpc_client_streaming_reads_every_request_frame() {
	mut s := new_test_server()
	payloads := ['a'.bytes(), 'bb'.bytes(), 'ccc'.bytes()]
	resp := s.handle(grpc_request_multi('/echo.Echo/Ok', payloads))
	// server saw all three request messages (Ok echoes them straight back)
	frames := decode_frames(resp.body.bytes()) or { panic(err) }
	assert frames.len == 3
	assert frames[0].payload == 'a'.bytes()
	assert frames[2].payload == 'ccc'.bytes()
}

fn test_grpc_error_is_trailers_only_with_encoded_message() {
	mut s := new_test_server()
	resp := s.handle(grpc_request('/echo.Echo/Boom', 'x'.bytes()))

	assert resp.status_code == 200 // gRPC failures are still HTTP 200
	assert resp.body == '' // no body -> Trailers-Only fold
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '3' // invalid_argument
	// unicode message round-trips through percent-encoding
	enc := resp.trailers.get_custom('grpc-message') or { '' }
	assert percent_decode(enc) == 'nope 🚀'
}

fn test_grpc_unknown_procedure_is_unimplemented() {
	mut s := new_test_server()
	resp := s.handle(grpc_request('/echo.Echo/Missing', 'x'.bytes()))
	assert resp.status_code == 200
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '12' // unimplemented
}

fn grpc_request_with(path string, content_type string, extra map[string]string, body []u8) http.Request {
	mut h := http.new_header()
	h.add(.content_type, content_type)
	for k, v in extra {
		h.add_custom(k, v) or { panic(err) }
	}
	return http.Request{
		version: .v2_0
		method:  .post
		url:     path
		header:  h
		data:    body.bytestr()
	}
}

fn test_grpc_error_details_ride_in_status_details_bin() {
	mut s := new_test_server()
	resp := s.handle(grpc_request('/echo.Echo/Detail', 'x'.bytes()))
	assert resp.body == ''
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '9' // failed_precondition
	// the trailer is unpadded base64 of a google.rpc.Status
	bin := resp.trailers.get_custom('grpc-status-details-bin') or { '' }
	assert bin != ''
	assert !bin.contains('=')
	mut padded := bin
	for padded.len % 4 != 0 {
		padded += '='
	}
	mut d := protobuf.Decoder{
		buf: base64.decode(padded)
	}
	mut code := 0
	mut message := ''
	mut type_url := ''
	mut value := []u8{}
	for d.more() {
		field, wt := d.read_tag() or { panic(err) }
		match field {
			1 {
				code = d.read_int32() or { panic(err) }
			}
			2 {
				message = d.read_string() or { panic(err) }
			}
			3 {
				mut any := protobuf.Decoder{
					buf: d.read_bytes() or { panic(err) }
				}
				for any.more() {
					af, awt := any.read_tag() or { panic(err) }
					match af {
						1 { type_url = any.read_string() or { panic(err) } }
						2 { value = any.read_bytes() or { panic(err) } }
						else { any.skip(awt) or { panic(err) } }
					}
				}
			}
			else {
				d.skip(wt) or { panic(err) }
			}
		}
	}
	assert code == 9
	assert message == 'needs a detail'
	assert type_url == 'type.googleapis.com/google.rpc.ErrorInfo'
	assert value == [u8(1), 2, 3, 4]
}

fn test_grpc_error_without_details_has_no_details_bin() {
	mut s := new_test_server()
	resp := s.handle(grpc_request('/echo.Echo/Boom', 'x'.bytes()))
	assert (resp.trailers.get_custom('grpc-status-details-bin') or { 'absent' }) == 'absent'
}

fn test_grpc_non_grpc_content_type_is_http_415() {
	mut s := new_test_server()
	resp := s.handle(grpc_request_with('/echo.Echo/Ok', 'application/json', {},
		encode_frame('x'.bytes(), false)))
	// the spec's answer to a non-gRPC request: a plain HTTP error, no trailers
	assert resp.status_code == 415
	assert (resp.trailers.get_custom('grpc-status') or { 'absent' }) == 'absent'
}

fn test_grpc_unknown_codec_is_unimplemented() {
	mut s := new_test_server()
	for ct in ['application/grpc+json', 'application/grpc+flatbuffers'] {
		resp := s.handle(grpc_request_with('/echo.Echo/Ok', ct, {}, encode_frame('x'.bytes(),
			false)))
		assert resp.status_code == 200
		assert (resp.trailers.get_custom('grpc-status') or { '' }) == '12' // unimplemented
	}
	// bare application/grpc and an explicit +proto both mean proto
	for ct in ['application/grpc', 'application/grpc+proto'] {
		resp := s.handle(grpc_request_with('/echo.Echo/Ok', ct, {}, encode_frame('x'.bytes(),
			false)))
		assert (resp.trailers.get_custom('grpc-status') or { '' }) == '0'
	}
}

fn test_grpc_unknown_compression_is_unimplemented_and_names_identity() {
	mut s := new_test_server()
	resp := s.handle(grpc_request_with('/echo.Echo/Ok', 'application/grpc', {
		'grpc-encoding': 'gzip'
	}, encode_frame('x'.bytes(), false)))
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '12' // unimplemented
	assert (resp.header.get_custom('grpc-accept-encoding') or { '' }) == 'identity'
	// identity, stated outright, is what we speak
	ok := s.handle(grpc_request_with('/echo.Echo/Ok', 'application/grpc', {
		'grpc-encoding': 'identity'
	}, encode_frame('x'.bytes(), false)))
	assert (ok.trailers.get_custom('grpc-status') or { '' }) == '0'
}

fn test_grpc_compressed_flag_under_identity_is_internal() {
	mut s := new_test_server()
	resp := s.handle(grpc_request_with('/echo.Echo/Ok', 'application/grpc', {},
		encode_frame('x'.bytes(), true)))
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '13' // internal
}

fn test_grpc_receive_limit_checks_each_message() {
	mut s := new_test_server()
	s.max_receive_bytes = 2
	// the third message is over the limit, so the whole call is refused
	over := s.handle(grpc_request_multi('/echo.Echo/Ok', ['a'.bytes(), 'bb'.bytes(), 'ccc'.bytes()]))
	assert over.status_code == 200
	assert over.body == ''
	assert (over.trailers.get_custom('grpc-status') or { '' }) == '8' // resource_exhausted
	// every message within the limit is served
	ok := s.handle(grpc_request_multi('/echo.Echo/Ok', ['a'.bytes(), 'bb'.bytes()]))
	assert (ok.trailers.get_custom('grpc-status') or { '' }) == '0'
}

fn test_grpc_http1_is_rejected_before_dispatch() {
	mut s := new_test_server()
	mut req := grpc_request('/echo.Echo/Ok', 'x'.bytes())
	req.version = .v1_1
	resp := s.handle(req)
	assert resp.status_code == 505
}

fn test_grpc_incomplete_tls_configuration_fails() {
	for cert in [true, false] {
		mut s := GrpcServer{
			addr:     'invalid address'
			cert:     if cert { 'missing.pem' } else { '' }
			cert_key: if cert { '' } else { 'missing.pem' }
		}
		if _ := s.listen_and_serve() {
			assert false
		}
	}
}

fn test_grpc_default_receive_limit_is_bounded() {
	mut s := new_test_server()
	resp := s.handle(grpc_request('/echo.Echo/Ok', []u8{len: 4 * 1024 * 1024 + 1}))
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '8'
}

fn test_grpc_receive_limit_above_transport_ceiling_fails_startup() {
	mut s := GrpcServer{
		addr:              '127.0.0.1:0'
		max_receive_bytes: 16 * 1024 * 1024
	}
	if _ := s.http_server() {
		assert false
	}
}

fn test_grpc_oversized_frame_is_resource_exhausted() {
	mut s := new_test_server()
	resp := s.handle(grpc_request_with('/echo.Echo/Ok', 'application/grpc', {}, [
		u8(0),
		0xff,
		0,
		0,
		0,
	]))
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '8'
}

fn test_grpc_response_metadata_cannot_override_transport() {
	mut ctx := ServerContext{}
	for k in ['grpc-status', 'grpc-message', 'grpc-status-details-bin', 'content-type', 'grpc-encoding',
		'grpc-accept-encoding', ':authority', 'content-length', 'connection'] {
		ctx.set_header(k, 'bad')
		ctx.set_trailer(k, 'bad')
	}
	resp := grpc_error(Status{ code: .not_found }, ctx)
	assert resp.header.keys() == ['Content-Type']
	assert resp.trailers.custom_values('grpc-status') == ['5']
	assert resp.trailers.keys().len == 1
}

fn test_binary_metadata_is_encoded_and_decoded() {
	mut ctx := ServerContext{}
	ctx.set_header('x-bin', '\x00\xff')
	ctx.set_trailer('y-bin', '\x00\xff')
	resp := grpc_ok([[]u8{}], ctx)
	assert (resp.header.get_custom('x-bin') or { '' }) == 'AP8'
	assert (resp.trailers.get_custom('y-bin') or { '' }) == 'AP8'
	mut h := http.new_header()
	h.add_custom('x-bin', 'AP8=,YQ')!
	assert request_metadata(h)['x-bin'] == ['\x00\xff', 'a']
}

fn test_grpc_authority_must_agree_with_host() {
	mut s := new_test_server()
	mut req := grpc_request('/echo.Echo/Ok', 'x'.bytes())
	req.host = 'tenant-a.example'
	req.header.add(.host, 'tenant-b.example')
	resp := s.handle(req)
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '3'
}

fn test_grpc_error_message_and_details_are_valid_utf8() {
	bad := Status{ code: .internal, message: '\xff' }
	resp := grpc_error(bad, ServerContext{})
	assert percent_decode(resp.trailers.get_custom('grpc-message') or { '' }) == '�'
	mut d := protobuf.Decoder{ buf: encode_rpc_status(bad) }
	for d.more() {
		field, wt := d.read_tag()!
		if field == 2 {
			assert d.read_string()! == '�'
		} else {
			d.skip(wt)!
		}
	}
}

fn test_grpc_detail_type_url_is_not_prefixed_twice() {
	mut d := protobuf.Decoder{
		buf: encode_rpc_status(Status{
			code:    .internal
			details: [ErrorDetail{ type_name: 'example.com/test.Detail' }]
		})
	}
	for d.more() {
		field, wt := d.read_tag()!
		if field == 3 {
			mut any := protobuf.Decoder{ buf: d.read_bytes()! }
			_, _ := any.read_tag()!
			assert any.read_string()! == 'example.com/test.Detail'
		} else {
			d.skip(wt)!
		}
	}
}

fn test_grpc_handler_panic_is_internal() {
	mut s := new_test_server()
	resp := s.handle(grpc_request('/echo.Echo/Panic', []u8{}))
	assert (resp.trailers.get_custom('grpc-status') or { '' }) == '13'
	assert s.handle(grpc_request('/echo.Echo/Ok', []u8{})).body.len == frame_header_len
}

fn test_grpc_deadline_prevents_dispatch_and_rejects_late_results() {
	mut s := new_test_server()
	for timeout in ['0n', '1m'] {
		path := if timeout == '0n' { '/echo.Echo/Panic' } else { '/echo.Echo/Slow' }
		resp := s.handle(grpc_request_with(path, 'application/grpc', {
			'grpc-timeout': timeout
		}, encode_frame([]u8{}, false)))
		assert (resp.trailers.get_custom('grpc-status') or { '' }) == '4'
	}
}
