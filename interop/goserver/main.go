// Reference gRPC server for the live interop test: grpc-go over TLS,
// serving the examples/kv schema. The V client must roundtrip against
// this to prove the wire story (ALPN h2, framing, trailers).
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"

	pb "example.com/kvserver/kv"
)

type server struct {
	pb.UnimplementedKVServer
	mu    sync.Mutex
	store map[string][]byte
}

func (s *server) Get(ctx context.Context, req *pb.GetRequest) (*pb.GetResponse, error) {
	// echo a request-metadata value back as response metadata, so the V
	// client can prove metadata flows both directions
	if md, ok := metadata.FromIncomingContext(ctx); ok {
		if vals := md.Get("x-echo"); len(vals) > 0 {
			grpc.SetHeader(ctx, metadata.Pairs("x-echoed", vals[0]))
		}
	}
	if req.Key == "boom" {
		// unicode message exercises percent-encoding on the wire
		return nil, status.Error(codes.InvalidArgument, "bad key: 🚀 boom")
	}
	// `code:<n>` drives the full error-code table: return code n with a
	// unicode message, so the V client can assert every code round-trips.
	if n, ok := strings.CutPrefix(req.Key, "code:"); ok {
		v, err := strconv.Atoi(n)
		if err != nil || v < 1 || v > 16 {
			return nil, status.Errorf(codes.Internal, "bad code %s", n)
		}
		return nil, status.Errorf(codes.Code(v), "status 🚀 %d", v)
	}
	if req.Key == "slow" {
		// sleep past any sane client deadline so the client's timeout fires
		time.Sleep(2 * time.Second)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	v, ok := s.store[req.Key]
	return &pb.GetResponse{Value: v, Found: ok}, nil
}

func (s *server) Put(_ context.Context, req *pb.PutRequest) (*pb.PutResponse, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, existed := s.store[req.Key]
	s.store[req.Key] = req.Value
	return &pb.PutResponse{Replaced: existed}, nil
}

func (s *server) Scan(req *pb.GetRequest, stream grpc.ServerStreamingServer[pb.GetResponse]) error {
	s.mu.Lock()
	var keys []string
	for k := range s.store {
		if strings.HasPrefix(k, req.Key) {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	var out []*pb.GetResponse
	for _, k := range keys {
		out = append(out, &pb.GetResponse{Found: true, Value: s.store[k]})
	}
	s.mu.Unlock()
	for _, resp := range out {
		if err := stream.Send(resp); err != nil {
			return err
		}
	}
	return nil
}

func (s *server) PutMany(stream grpc.ClientStreamingServer[pb.PutRequest, pb.PutManyResponse]) error {
	var count int32
	for {
		req, err := stream.Recv()
		if err == io.EOF {
			return stream.SendAndClose(&pb.PutManyResponse{Written: count})
		}
		if err != nil {
			return err
		}
		if count >= 1000 {
			return status.Error(codes.ResourceExhausted, "test stream limit")
		}
		if _, err := s.Put(stream.Context(), req); err != nil {
			return err
		}
		count++
	}
}

func main() {
	addr := flag.String("addr", "127.0.0.1:50051", "listen address")
	cert := flag.String("cert", "certs/server.crt", "TLS certificate")
	key := flag.String("key", "certs/server.key", "TLS key")
	flag.Parse()

	creds, err := credentials.NewServerTLSFromFile(*cert, *key)
	if err != nil {
		panic(err)
	}
	lis, err := net.Listen("tcp", *addr)
	if err != nil {
		panic(err)
	}
	s := grpc.NewServer(grpc.Creds(creds))
	pb.RegisterKVServer(s, &server{store: map[string][]byte{}})
	fmt.Println("READY")
	if err := s.Serve(lis); err != nil {
		panic(err)
	}
}
