module main

import grpc
import leveldb
import os

fn test_concurrent_writes_survive_reopen() ! {
	dir := os.join_path(os.temp_dir(), 'kvd_concurrent_${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut s := &Store{ db: leveldb.open(dir, leveldb.Options{})! }
	mut threads := []thread{}
	for worker in 0 .. 8 {
		threads << spawn write_keys(mut s, worker)
	}
	threads.wait()
	s.db.close()!
	mut db := leveldb.open(dir, leveldb.Options{})!
	defer { db.close() or {} }
	for worker in 0 .. 8 {
		for i in 0 .. 500 {
			hit := db.get('${worker}/${i}'.bytes(), leveldb.ReadOptions{})!
			assert hit.found && hit.value == 'value'.bytes()
		}
	}
}

fn write_keys(mut s Store, worker int) {
	mut ctx := grpc.ServerContext{}
	for i in 0 .. 500 {
		s.put(mut ctx, PutRequest{ key: '${worker}/${i}'.bytes(), value: 'value'.bytes() }) or { panic(err) }
	}
}

fn test_range_bounds_response_bytes() ! {
	dir := os.join_path(os.temp_dir(), 'kvd_range_${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut s := Store{ db: leveldb.open(dir, leveldb.Options{})! }
	defer { s.db.close() or {} }
	mut ctx := grpc.ServerContext{}
	for key in ['a', 'b', 'c'] {
		s.put(mut ctx, PutRequest{ key: key.bytes(), value: []u8{len: 700_000, init: 1} })!
	}
	r := s.range(mut ctx, RangeRequest{ limit: 3 })!
	mut size := 0
	for kv in r.kvs { size += kv.key.len + kv.value.len }
	assert size <= 2 * 1024 * 1024
	assert r.more
}

fn test_put_rejects_oversized_value() ! {
	dir := os.join_path(os.temp_dir(), 'kvd_limit_${os.getpid()}')
	defer { os.rmdir_all(dir) or {} }
	mut s := Store{ db: leveldb.open(dir, leveldb.Options{})! }
	defer { s.db.close() or {} }
	mut ctx := grpc.ServerContext{}
	s.put(mut ctx, PutRequest{ key: 'key'.bytes(), value: []u8{len: 1024 * 1024 + 1} }) or { return }
	assert false
}
