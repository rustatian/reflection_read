package media_test

import (
	"bytes"
	"errors"
	"io"
	"net"
	"slices"
	"sync"
	"testing"
	"uuid"

	"google.golang.org/api/option"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protowire"

	"github.com/rustatian/reflection_read/backend/internal/media"
)

type storedCoverObject struct {
	bucket       string
	name         string
	contentType  string
	cacheControl string
	data         []byte
}

type fakeCatalogWriteServer struct {
	mu       sync.Mutex
	writes   []storedCoverObject
	writeErr error
}

func newFakeCatalogWriteServer(t *testing.T) (*fakeCatalogWriteServer, string) {
	t.Helper()

	fake := &fakeCatalogWriteServer{}

	var lc net.ListenConfig
	lis, err := lc.Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen fake catalog gcs grpc: %v", err)
	}

	srv := grpc.NewServer(grpc.ForceServerCodec(rawBytesCodec{}))
	srv.RegisterService(&grpc.ServiceDesc{
		ServiceName: "google.storage.v2.Storage",
		HandlerType: (*any)(nil),
		Streams: []grpc.StreamDesc{
			{
				StreamName:    "BidiWriteObject",
				ServerStreams: true,
				ClientStreams: true,
				Handler: func(_ any, stream grpc.ServerStream) error {
					return fake.handleBidiWriteObject(stream)
				},
			},
		},
	}, fake)

	go func() {
		_ = srv.Serve(lis)
	}()
	t.Cleanup(srv.Stop)

	return fake, lis.Addr().String()
}

func (f *fakeCatalogWriteServer) handleBidiWriteObject(stream grpc.ServerStream) error {
	var (
		obj  storedCoverObject
		body []byte
	)

	for {
		var req rawProtoFrame
		err := stream.RecvMsg(&req)
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}

		data := req.data
		var finishWrite bool
		for len(data) > 0 {
			num, typ, n := protowire.ConsumeTag(data)
			if n < 0 {
				return status.Error(codes.InvalidArgument, "bad bidi write tag")
			}
			data = data[n:]
			var m int
			switch {
			case num == 2 && typ == protowire.BytesType:
				var spec []byte
				spec, m = protowire.ConsumeBytes(data)
				if m >= 0 {
					parseWriteObjectSpec(spec, &obj)
				}
			case num == 4 && typ == protowire.BytesType:
				var chunk []byte
				chunk, m = protowire.ConsumeBytes(data)
				if m >= 0 {
					body = append(body, parseChecksummedData(chunk)...)
				}
			case num == 9 && typ == protowire.VarintType:
				var v uint64
				v, m = protowire.ConsumeVarint(data)
				finishWrite = v != 0
			default:
				m = protowire.ConsumeFieldValue(num, typ, data)
			}
			if m < 0 {
				return status.Error(codes.InvalidArgument, "bad bidi write field")
			}
			data = data[m:]
		}

		if finishWrite {
			f.mu.Lock()
			writeErr := f.writeErr
			if writeErr == nil {
				obj.data = bytes.Clone(body)
				f.writes = append(f.writes, obj)
			}
			f.mu.Unlock()
			if writeErr != nil {
				return writeErr
			}

			var resObj []byte
			resObj = protowire.AppendTag(resObj, 1, protowire.BytesType)
			resObj = protowire.AppendString(resObj, obj.name)
			resObj = protowire.AppendTag(resObj, 2, protowire.BytesType)
			resObj = protowire.AppendString(resObj, obj.bucket)
			resObj = protowire.AppendTag(resObj, 6, protowire.VarintType)
			resObj = protowire.AppendVarint(resObj, uint64(len(body)))
			resObj = protowire.AppendTag(resObj, 9, protowire.BytesType)
			resObj = protowire.AppendString(resObj, obj.cacheControl)
			resObj = protowire.AppendTag(resObj, 13, protowire.BytesType)
			resObj = protowire.AppendString(resObj, obj.contentType)

			var resp []byte
			resp = protowire.AppendTag(resp, 2, protowire.BytesType)
			resp = protowire.AppendBytes(resp, resObj)
			return stream.SendMsg(&rawProtoFrame{data: resp})
		}
	}

	return nil
}

func parseWriteObjectSpec(spec []byte, dst *storedCoverObject) {
	for len(spec) > 0 {
		num, typ, n := protowire.ConsumeTag(spec)
		if n < 0 {
			return
		}
		spec = spec[n:]
		if num == 1 && typ == protowire.BytesType {
			res, m := protowire.ConsumeBytes(spec)
			if m < 0 {
				return
			}
			parseObjectMeta(res, dst)
			spec = spec[m:]
			continue
		}
		m := protowire.ConsumeFieldValue(num, typ, spec)
		if m < 0 {
			return
		}
		spec = spec[m:]
	}
}

func parseObjectMeta(raw []byte, dst *storedCoverObject) {
	for len(raw) > 0 {
		num, typ, n := protowire.ConsumeTag(raw)
		if n < 0 {
			return
		}
		raw = raw[n:]
		var m int
		switch {
		case num == 1 && typ == protowire.BytesType:
			dst.name, m = protowire.ConsumeString(raw)
		case num == 2 && typ == protowire.BytesType:
			dst.bucket, m = protowire.ConsumeString(raw)
		case num == 9 && typ == protowire.BytesType:
			dst.cacheControl, m = protowire.ConsumeString(raw)
		case num == 13 && typ == protowire.BytesType:
			dst.contentType, m = protowire.ConsumeString(raw)
		default:
			m = protowire.ConsumeFieldValue(num, typ, raw)
		}
		if m < 0 {
			return
		}
		raw = raw[m:]
	}
}

func parseChecksummedData(raw []byte) []byte {
	for len(raw) > 0 {
		num, typ, n := protowire.ConsumeTag(raw)
		if n < 0 {
			return nil
		}
		raw = raw[n:]
		if num == 1 && typ == protowire.BytesType {
			b, m := protowire.ConsumeBytes(raw)
			if m < 0 {
				return nil
			}
			return b
		}
		m := protowire.ConsumeFieldValue(num, typ, raw)
		if m < 0 {
			return nil
		}
		raw = raw[m:]
	}
	return nil
}

func TestCatalogStoreWriteImmutableObject(t *testing.T) {
	t.Parallel()

	newStore := func(t *testing.T, endpoint string) *media.CatalogStore {
		t.Helper()
		store, err := media.NewCatalogStore(t.Context(), &media.CatalogStoreConfig{
			Bucket: "reflection-read-catalog-covers",
			ClientOptions: []option.ClientOption{
				option.WithEndpoint(endpoint),
				option.WithoutAuthentication(),
				option.WithGRPCDialOption(grpc.WithTransportCredentials(insecure.NewCredentials())),
			},
		})
		if err != nil {
			t.Fatalf("NewCatalogStore: %v", err)
		}
		t.Cleanup(func() { _ = store.Close() })
		return store
	}

	t.Run("writes cover object over gRPC with immutable Cache-Control and returns public URL", func(t *testing.T) {
		t.Parallel()

		fake, endpoint := newFakeCatalogWriteServer(t)
		store := newStore(t, endpoint)

		key := "covers/" + uuid.NewV7().String() + ".jpg"
		payload := []byte{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F'}
		if err := store.WriteImmutableObject(t.Context(), key, "image/jpeg", payload); err != nil {
			t.Fatalf("WriteImmutableObject: %v", err)
		}

		fake.mu.Lock()
		writes := slices.Clone(fake.writes)
		fake.mu.Unlock()
		if len(writes) != 1 {
			t.Fatalf("write count = %d, want 1", len(writes))
		}
		got := writes[0]
		if got.bucket != "projects/_/buckets/reflection-read-catalog-covers" {
			t.Fatalf("bucket = %q, want projects/_/buckets/reflection-read-catalog-covers", got.bucket)
		}
		if got.name != key {
			t.Fatalf("name = %q, want %q", got.name, key)
		}
		if got.contentType != "image/jpeg" {
			t.Fatalf("contentType = %q, want image/jpeg", got.contentType)
		}
		if got.cacheControl != media.ImmutableCoverCacheControl {
			t.Fatalf("cacheControl = %q, want %q", got.cacheControl, media.ImmutableCoverCacheControl)
		}
		if !bytes.Equal(got.data, payload) {
			t.Fatalf("written bytes mismatch: got %x, want %x", got.data, payload)
		}

		wantURL := "https://storage.googleapis.com/reflection-read-catalog-covers/" + key
		if gotURL := store.PublicURL(key); gotURL != wantURL {
			t.Fatalf("PublicURL = %q, want %q", gotURL, wantURL)
		}
	})

	t.Run("propagates gRPC write errors", func(t *testing.T) {
		t.Parallel()

		fake, endpoint := newFakeCatalogWriteServer(t)
		fake.writeErr = status.Error(codes.PermissionDenied, "denied")
		store := newStore(t, endpoint)

		key := "covers/" + uuid.NewV7().String() + ".jpg"
		if err := store.WriteImmutableObject(t.Context(), key, "image/jpeg", []byte("abc")); err == nil {
			t.Fatal("expected error on gRPC PermissionDenied, got nil")
		}
	})

	invalidCases := []struct {
		name        string
		key         string
		contentType string
		data        []byte
	}{
		{name: "rejects empty key", key: "", contentType: "image/jpeg", data: []byte("abc")},
		{name: "rejects non-covers prefix", key: "users/a/avatars/b.jpg", contentType: "image/jpeg", data: []byte("abc")},
		{name: "rejects nested subpath", key: "covers/sub/a.jpg", contentType: "image/jpeg", data: []byte("abc")},
		{name: "rejects path traversal", key: "covers/../a.jpg", contentType: "image/jpeg", data: []byte("abc")},
		{name: "rejects dot-only filename", key: "covers/.jpg", contentType: "image/jpeg", data: []byte("abc")},
		{name: "rejects empty content type", key: "covers/a.jpg", contentType: "", data: []byte("abc")},
		{name: "rejects empty payload", key: "covers/a.jpg", contentType: "image/jpeg", data: nil},
	}

	for _, tc := range invalidCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			fake, endpoint := newFakeCatalogWriteServer(t)
			store := newStore(t, endpoint)

			if err := store.WriteImmutableObject(t.Context(), tc.key, tc.contentType, tc.data); err == nil {
				t.Fatalf("%s: expected error, got nil", tc.name)
			}
			fake.mu.Lock()
			n := len(fake.writes)
			fake.mu.Unlock()
			if n != 0 {
				t.Fatalf("%s: expected 0 gRPC writes, got %d", tc.name, n)
			}
		})
	}
}
