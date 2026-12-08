// registry: a native gRPC server (h2c) storing a tree of service nodes in
// memory. The point of this example is breadth — it exercises protobuf.v's
// WKTs, maps, Any, an allow_alias enum, and both flavors of recursion through
// a single generated service. registry_test.v drives the same handler.
//
//   v run examples/registry            # serves on 127.0.0.1:8383
//
// Any gRPC client reaches it over cleartext HTTP/2 (grpc-go with insecure
// credentials, grpcurl -plaintext); curl and JSON need a ConnectServer.
module main

import os
import grpc
import sync

struct Store {
mut:
	// Handlers run concurrently; keep admission and replacement atomic.
	mu           &sync.Mutex = &sync.Mutex{}
	trees        map[string]Node // keyed by root node name
	stored_bytes int
}

// count returns the size of a subtree (the node plus all descendants).
fn count(n Node) int {
	mut c := 1
	for ch in n.children {
		c += count(ch)
	}
	return c
}

fn (mut s Store) put(mut ctx grpc.ServerContext, req PutRequest) !PutResponse {
	root := req.root or {
		return grpc.StatusError{
			status: grpc.Status{
				code:    .invalid_argument
				message: 'root node required'
			}
		}
	}

	if root.name == '' {
		return grpc.StatusError{
			status: grpc.Status{
				code:    .invalid_argument
				message: 'root name must not be empty'
			}
		}
	}
	s.mu.lock()
	defer { s.mu.unlock() }
	validate_tree(root, 0)!
	size := root.encode().len
	old := if n := s.trees[root.name] { n.encode().len } else { 0 }
	if (root.name !in s.trees && s.trees.len >= 256) || s.stored_bytes - old + size > 16 * 1024 * 1024 {
		return grpc.StatusError{ status: grpc.Status{ code: .resource_exhausted, message: 'demo store is full' } }
	}
	s.stored_bytes += size - old
	s.trees[root.name] = root
	return PutResponse{
		nodes: count(root)
	}
}

fn (mut s Store) get(mut ctx grpc.ServerContext, req GetRequest) !GetResponse {
	s.mu.lock()
	defer { s.mu.unlock() }
	if n := s.trees[req.path] {
		return GetResponse{
			node:  n
			found: true
		}
	}
	return GetResponse{}
}

fn validate_tree(n Node, depth int) ! {
	if depth >= 64 || n.children.len > 4096 {
		return grpc.StatusError{ status: grpc.Status{ code: .resource_exhausted, message: 'demo tree limit exceeded' } }
	}
	for child in n.children { validate_tree(child, depth + 1)! }
	if leader := n.leader { validate_tree(leader, depth + 1)! }
}

fn main() {
	addr := if os.args.len > 1 { os.args[1] } else { '127.0.0.1:8383' }
	mut srv := grpc.GrpcServer{
		addr:              addr
		max_receive_bytes: 2 * 1024 * 1024
	}
	srv.mount(RegistryService{
		h: Store{}
	})
	println('registry serving on ${addr}')
	srv.listen_and_serve() or { panic(err) }
}
