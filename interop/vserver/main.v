// The V Connect server under test: KVHandler over an in-memory map,
// mounted on grpc.ConnectServer. connect_run.sh drives connect-go
// clients against it in both codecs.
module main

import os
import grpc
import sync

struct Store {
mut:
	// Handlers run concurrently, including buffered streaming handlers.
	mu           &sync.Mutex = &sync.Mutex{}
	m            map[string][]u8
	stored_bytes int
}

fn (mut s Store) get(mut ctx grpc.ServerContext, req GetRequest) !GetResponse {
	s.mu.lock()
	defer { s.mu.unlock() }
	// metadata echo: mirror a request header into BOTH a response header
	// (leading metadata) and a response trailer (trailing metadata), so the
	// client can prove each survives the Connect round-trip.
	echo := ctx.header('x-echo')
	if echo != '' {
		ctx.set_header('x-echo-response', echo)
		ctx.set_trailer('x-echo-trailer', echo)
	}
	if req.key == 'boom' {
		return grpc.StatusError{
			status: grpc.Status{
				code:    .invalid_argument
				message: 'bad key: 🚀 boom'
			}
		}
	}
	// `detail` returns an error carrying a typed detail, to prove Connect
	// error details round-trip.
	if req.key == 'detail' {
		return grpc.StatusError{
			status: grpc.Status{
				code:    .failed_precondition
				message: 'needs a detail 🚀'
				details: [
					grpc.ErrorDetail{
						type_name: 'test.Detail'
						value:     [u8(1), 2, 3, 4]
					},
				]
			}
		}
	}
	// `code:<n>` drives the full error-code table: return gRPC code n with a
	// unicode message, so the client can assert both the code and the
	// percent-encoded grpc-message survive the Connect round-trip.
	if req.key.starts_with('code:') {
		text := req.key['code:'.len..]
		n := text.int()
		if n.str() != text || n < 1 || n > 16 {
			return grpc.StatusError{ status: grpc.Status{ code: .invalid_argument, message: 'invalid test status' } }
		}
		code := grpc.code_from_int(n) or {
			return grpc.StatusError{
				status: grpc.Status{
					code:    .internal
					message: 'bad code ${n}'
				}
			}
		}
		return grpc.StatusError{
			status: grpc.Status{
				code:    code
				message: 'status 🚀 ${n}'
			}
		}
	}
	if v := s.m[req.key] {
		return GetResponse{
			value: v.clone()
			found: true
		}
	}
	return GetResponse{}
}

fn (mut s Store) put(mut ctx grpc.ServerContext, req PutRequest) !PutResponse {
	s.mu.lock()
	defer { s.mu.unlock() }
	s.check_puts([req])!
	replaced := req.key in s.m
	s.stored_bytes += req.key.len + req.value.len - if old := s.m[req.key] {
		req.key.len + old.len
	} else {
		0
	}
	s.m[req.key] = req.value.clone()
	return PutResponse{
		replaced: replaced
	}
}

// scan streams back a GetResponse for every stored key that starts with
// req.key (a prefix scan) — the server-streaming path. Keys are sorted so the
// grpc-go client sees a deterministic order.
fn (mut s Store) scan(mut ctx grpc.ServerContext, req GetRequest) ![]GetResponse {
	s.mu.lock()
	defer { s.mu.unlock() }
	mut keys := s.m.keys()
	keys.sort()
	mut out := []GetResponse{}
	mut size := 0
	for k in keys {
		if k.starts_with(req.key) {
			size += s.m[k].len
			if out.len >= 1000 || size > 2 * 1024 * 1024 { return store_full() }
			out << GetResponse{
				value: s.m[k].clone()
				found: true
			}
		}
	}
	return out
}

// put_many writes every request in the client's stream and reports the count —
// the client-streaming path.
fn (mut s Store) put_many(mut ctx grpc.ServerContext, reqs []PutRequest) !PutManyResponse {
	s.mu.lock()
	defer { s.mu.unlock() }
	s.check_puts(reqs)!
	for req in reqs {
		s.stored_bytes += req.key.len + req.value.len - if old := s.m[req.key] {
			req.key.len + old.len
		} else {
			0
		}
		s.m[req.key] = req.value.clone()
	}
	return PutManyResponse{
		written: reqs.len
	}
}

fn store_full() grpc.StatusError {
	return grpc.StatusError{ status: grpc.Status{ code: .resource_exhausted, message: 'demo store limit exceeded' } }
}

fn (s &Store) check_puts(reqs []PutRequest) ! {
	mut sizes := map[string]int{}
	mut total := s.stored_bytes
	mut entries := s.m.len
	if reqs.len > 1000 { return store_full() }
	for req in reqs {
		if req.key.len > 4096 || req.value.len > 1024 * 1024 { return store_full() }
		old := if req.key in sizes {
			sizes[req.key]
		} else if value := s.m[req.key] {
			req.key.len + value.len
		} else {
			-1
		}
		if old < 0 { entries++ } else { total -= old }
		sizes[req.key] = req.key.len + req.value.len
		total += sizes[req.key]
		if entries > 4096 || total > 16 * 1024 * 1024 { return store_full() }
	}
}

fn main() {
	addr := if os.args.len > 1 { os.args[1] } else { '127.0.0.1:8181' }
	// same KVService, two transports: native gRPC over h2/h2c by default,
	// `connect` for the Connect protocol over HTTP/1.1
	mode := if os.args.len > 2 { os.args[2] } else { 'grpc' }
	if mode == 'connect' {
		mut srv := grpc.ConnectServer{
			addr:              addr
			max_receive_bytes: 2 * 1024 * 1024
		}
		srv.mount(KVService{
			h: Store{}
		})
		println('READY')
		srv.listen_and_serve() or { panic(err) }
	} else {
		mut srv := grpc.GrpcServer{
			addr:              addr
			max_receive_bytes: 2 * 1024 * 1024
		}
		srv.mount(KVService{
			h: Store{}
		})
		println('READY')
		srv.listen_and_serve() or { panic(err) }
	}
}
