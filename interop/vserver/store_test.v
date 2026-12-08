module main

import grpc

fn test_store_bounds_scan() ! {
	mut s := Store{}
	mut ctx := grpc.ServerContext{}
	for i in 0 .. 1001 {
		s.put(mut ctx, PutRequest{ key: 'key${i}', value: [u8(1)] })!
	}
	s.scan(mut ctx, GetRequest{}) or { return }
	assert false
}

fn test_store_rejects_invalid_status_key() {
	mut s := Store{}
	mut ctx := grpc.ServerContext{}
	s.get(mut ctx, GetRequest{ key: 'code:not-a-number' }) or {
		assert err is grpc.StatusError
		if err is grpc.StatusError {
			assert err.status.code == .invalid_argument
		}
		return
	}
	assert false
}
