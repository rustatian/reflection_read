package media_test

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"errors"
	"maps"
	"net"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
	"uuid"

	"google.golang.org/api/option"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/encoding"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protowire"

	"github.com/rustatian/reflection_read/backend/internal/media"
)

type rawProtoFrame struct {
	data []byte
}

// rawBytesCodec lets the in-process fake google.storage.v2.Storage server
// speak standard protobuf wire bytes without importing internal storagepb packages.
type rawBytesCodec struct{}

func (rawBytesCodec) Name() string { return "proto" }

func (rawBytesCodec) Marshal(v any) ([]byte, error) {
	frame, ok := v.(*rawProtoFrame)
	if !ok {
		return nil, errors.New("unexpected marshal type")
	}
	return frame.data, nil
}

func (rawBytesCodec) Unmarshal(data []byte, v any) error {
	frame, ok := v.(*rawProtoFrame)
	if !ok {
		return errors.New("unexpected unmarshal type")
	}
	frame.data = slices.Clone(data)
	return nil
}

var _ encoding.Codec = rawBytesCodec{}

type fakeGCSStorageServer struct {
	mu          sync.Mutex
	objects     map[string]map[string]int64 // bucketResource -> objectName -> size bytes
	listCalls   int
	deleteCalls int
	getCalls    int
	pageSizeCap int
	deleteErr   map[string]error
	getErr      map[string]error
	listErr     error
}

func newFakeGCSStorageServer(t *testing.T, bucketName string, initialObjects []string) (*fakeGCSStorageServer, string) {
	t.Helper()

	bucketRes := "projects/_/buckets/" + bucketName
	objs := make(map[string]int64, len(initialObjects))
	for _, name := range initialObjects {
		objs[name] = 1024
	}

	fake := &fakeGCSStorageServer{
		objects:     map[string]map[string]int64{bucketRes: objs},
		pageSizeCap: 2,
		deleteErr:   make(map[string]error),
		getErr:      make(map[string]error),
	}

	var lc net.ListenConfig
	lis, err := lc.Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen fake gcs grpc: %v", err)
	}

	srv := grpc.NewServer(grpc.ForceServerCodec(rawBytesCodec{}))
	srv.RegisterService(&grpc.ServiceDesc{
		ServiceName: "google.storage.v2.Storage",
		HandlerType: (*any)(nil),
		Methods: []grpc.MethodDesc{
			{
				MethodName: "ListObjects",
				Handler: func(_ any, ctx context.Context, dec func(any) error, _ grpc.UnaryServerInterceptor) (any, error) {
					var req rawProtoFrame
					if err := dec(&req); err != nil {
						return nil, err
					}
					return fake.handleListObjects(ctx, req.data)
				},
			},
			{
				MethodName: "DeleteObject",
				Handler: func(_ any, ctx context.Context, dec func(any) error, _ grpc.UnaryServerInterceptor) (any, error) {
					var req rawProtoFrame
					if err := dec(&req); err != nil {
						return nil, err
					}
					return fake.handleDeleteObject(ctx, req.data)
				},
			},
			{
				MethodName: "GetObject",
				Handler: func(_ any, ctx context.Context, dec func(any) error, _ grpc.UnaryServerInterceptor) (any, error) {
					var req rawProtoFrame
					if err := dec(&req); err != nil {
						return nil, err
					}
					return fake.handleGetObject(ctx, req.data)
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

func (f *fakeGCSStorageServer) handleListObjects(_ context.Context, data []byte) (*rawProtoFrame, error) {
	var parent, pageToken, prefix string
	for len(data) > 0 {
		num, typ, n := protowire.ConsumeTag(data)
		if n < 0 {
			return nil, status.Error(codes.InvalidArgument, "bad list request tag")
		}
		data = data[n:]
		var m int
		switch {
		case num == 1 && typ == protowire.BytesType:
			parent, m = protowire.ConsumeString(data)
		case num == 3 && typ == protowire.BytesType:
			pageToken, m = protowire.ConsumeString(data)
		case num == 6 && typ == protowire.BytesType:
			prefix, m = protowire.ConsumeString(data)
		default:
			m = protowire.ConsumeFieldValue(num, typ, data)
		}
		if m < 0 {
			return nil, status.Error(codes.InvalidArgument, "bad list request field")
		}
		data = data[m:]
	}

	f.mu.Lock()
	defer f.mu.Unlock()
	f.listCalls++

	if f.listErr != nil {
		return nil, f.listErr
	}

	var matched []string
	for name := range f.objects[parent] {
		if strings.HasPrefix(name, prefix) {
			matched = append(matched, name)
		}
	}
	slices.Sort(matched)

	start := 0
	if pageToken != "" {
		if idx := slices.Index(matched, pageToken); idx >= 0 {
			start = idx
		} else {
			start = len(matched)
		}
	}

	end := min(start+f.pageSizeCap, len(matched))
	page := matched[start:end]

	var resp []byte
	for _, name := range page {
		var obj []byte
		obj = protowire.AppendTag(obj, 1, protowire.BytesType)
		obj = protowire.AppendString(obj, name)
		obj = protowire.AppendTag(obj, 2, protowire.BytesType)
		obj = protowire.AppendString(obj, parent)

		resp = protowire.AppendTag(resp, 1, protowire.BytesType)
		resp = protowire.AppendBytes(resp, obj)
	}
	if end < len(matched) {
		resp = protowire.AppendTag(resp, 3, protowire.BytesType)
		resp = protowire.AppendString(resp, matched[end])
	}

	return &rawProtoFrame{data: resp}, nil
}

func (f *fakeGCSStorageServer) handleDeleteObject(_ context.Context, data []byte) (*rawProtoFrame, error) {
	var bucket, object string
	for len(data) > 0 {
		num, typ, n := protowire.ConsumeTag(data)
		if n < 0 {
			return nil, status.Error(codes.InvalidArgument, "bad delete request tag")
		}
		data = data[n:]
		var m int
		switch {
		case num == 1 && typ == protowire.BytesType:
			bucket, m = protowire.ConsumeString(data)
		case num == 2 && typ == protowire.BytesType:
			object, m = protowire.ConsumeString(data)
		default:
			m = protowire.ConsumeFieldValue(num, typ, data)
		}
		if m < 0 {
			return nil, status.Error(codes.InvalidArgument, "bad delete request field")
		}
		data = data[m:]
	}

	f.mu.Lock()
	defer f.mu.Unlock()
	f.deleteCalls++

	if err := f.deleteErr[object]; err != nil {
		return nil, err
	}
	bucketObjs := f.objects[bucket]
	if _, exists := bucketObjs[object]; !exists {
		return nil, status.Error(codes.NotFound, "object not found")
	}
	delete(bucketObjs, object)
	return &rawProtoFrame{}, nil
}

func (f *fakeGCSStorageServer) handleGetObject(_ context.Context, data []byte) (*rawProtoFrame, error) {
	var bucket, object string
	for len(data) > 0 {
		num, typ, n := protowire.ConsumeTag(data)
		if n < 0 {
			return nil, status.Error(codes.InvalidArgument, "bad get request tag")
		}
		data = data[n:]
		var m int
		switch {
		case num == 1 && typ == protowire.BytesType:
			bucket, m = protowire.ConsumeString(data)
		case num == 2 && typ == protowire.BytesType:
			object, m = protowire.ConsumeString(data)
		default:
			m = protowire.ConsumeFieldValue(num, typ, data)
		}
		if m < 0 {
			return nil, status.Error(codes.InvalidArgument, "bad get request field")
		}
		data = data[m:]
	}

	f.mu.Lock()
	defer f.mu.Unlock()
	f.getCalls++

	if err := f.getErr[object]; err != nil {
		return nil, err
	}
	size, exists := f.objects[bucket][object]
	if !exists {
		return nil, status.Error(codes.NotFound, "object not found")
	}

	var obj []byte
	obj = protowire.AppendTag(obj, 1, protowire.BytesType)
	obj = protowire.AppendString(obj, object)
	obj = protowire.AppendTag(obj, 2, protowire.BytesType)
	obj = protowire.AppendString(obj, bucket)
	obj = protowire.AppendTag(obj, 6, protowire.VarintType)
	obj = protowire.AppendVarint(obj, uint64(size))
	return &rawProtoFrame{data: obj}, nil
}

func (f *fakeGCSStorageServer) remaining(bucketName string) []string {
	f.mu.Lock()
	defer f.mu.Unlock()

	bucketRes := "projects/_/buckets/" + bucketName
	return slices.Sorted(maps.Keys(f.objects[bucketRes]))
}

func testRSASigner(t *testing.T) func(context.Context, []byte) ([]byte, error) {
	t.Helper()

	priv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate rsa key: %v", err)
	}
	return func(_ context.Context, payload []byte) ([]byte, error) {
		sum := sha256.Sum256(payload)
		return rsa.SignPKCS1v15(rand.Reader, priv, crypto.SHA256, sum[:])
	}
}

func newTestGCSStore(t *testing.T, bucketName, endpoint string, now time.Time) *media.GCSStore {
	t.Helper()

	store, err := media.NewGCSStore(t.Context(), &media.GCSStoreConfig{
		Bucket:              bucketName,
		ServiceAccountEmail: "reflection-read-api@reflection-read.iam.gserviceaccount.com",
		SignBytes:           testRSASigner(t),
		ClientOptions: []option.ClientOption{
			option.WithEndpoint(endpoint),
			option.WithoutAuthentication(),
			option.WithGRPCDialOption(grpc.WithTransportCredentials(insecure.NewCredentials())),
		},
		Now: func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewGCSStore: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store
}

func TestGCSStoreSignedURLs(t *testing.T) {
	t.Parallel()

	// storage.SignedURL uses wall-clock UTC internally when computing X-Goog-Expires.
	now := time.Now().UTC().Truncate(time.Second)
	_, endpoint := newFakeGCSStorageServer(t, "reflection-read-user-media", nil)
	store := newTestGCSStore(t, "reflection-read-user-media", endpoint, now)

	t.Run("mints V4 signed PUT URL with content type and byte-range headers", func(t *testing.T) {
		t.Parallel()

		objectKey := "users/" + uuid.NewV7().String() + "/blobs/" + uuid.NewV7().String() + ".enc"
		expiresAt := now.Add(5 * time.Minute)

		signedURL, headers, err := store.SignPutURL(t.Context(), " "+objectKey+" ", " application/octet-stream ", 5*1024*1024, expiresAt)
		if err != nil {
			t.Fatalf("SignPutURL: %v", err)
		}

		parsed, err := url.Parse(signedURL)
		if err != nil {
			t.Fatalf("parse signed PUT url: %v", err)
		}
		if parsed.Path != "/reflection-read-user-media/"+objectKey {
			t.Fatalf("url path = %q, want %q", parsed.Path, "/reflection-read-user-media/"+objectKey)
		}
		q := parsed.Query()
		if got := q.Get("X-Goog-Algorithm"); got != "GOOG4-RSA-SHA256" {
			t.Fatalf("X-Goog-Algorithm = %q, want GOOG4-RSA-SHA256", got)
		}
		exp, err := strconv.Atoi(q.Get("X-Goog-Expires"))
		if err != nil || exp < 290 || exp > 300 {
			t.Fatalf("X-Goog-Expires = %q, want integer in [290, 300]", q.Get("X-Goog-Expires"))
		}
		if !strings.Contains(q.Get("X-Goog-Credential"), "reflection-read-api@reflection-read.iam.gserviceaccount.com") {
			t.Fatalf("X-Goog-Credential = %q, want service account email", q.Get("X-Goog-Credential"))
		}
		signedHeaders := q.Get("X-Goog-SignedHeaders")
		if !strings.Contains(signedHeaders, "content-type") || !strings.Contains(signedHeaders, "x-goog-content-length-range") {
			t.Fatalf("X-Goog-SignedHeaders = %q, want content-type and x-goog-content-length-range", signedHeaders)
		}
		if headers["Content-Type"] != "application/octet-stream" {
			t.Fatalf("headers[Content-Type] = %q, want application/octet-stream", headers["Content-Type"])
		}
		if headers["x-goog-content-length-range"] != "1,5242880" {
			t.Fatalf("headers[x-goog-content-length-range] = %q, want 1,5242880", headers["x-goog-content-length-range"])
		}
	})

	t.Run("mints V4 signed GET URL for encrypted blob download", func(t *testing.T) {
		t.Parallel()

		objectKey := "users/" + uuid.NewV7().String() + "/blobs/" + uuid.NewV7().String() + ".enc"
		expiresAt := now.Add(15 * time.Minute)

		signedURL, err := store.SignGetURL(t.Context(), " "+objectKey+" ", expiresAt)
		if err != nil {
			t.Fatalf("SignGetURL: %v", err)
		}

		parsed, err := url.Parse(signedURL)
		if err != nil {
			t.Fatalf("parse signed GET url: %v", err)
		}
		if parsed.Path != "/reflection-read-user-media/"+objectKey {
			t.Fatalf("url path = %q, want %q", parsed.Path, "/reflection-read-user-media/"+objectKey)
		}
		q := parsed.Query()
		if got := q.Get("X-Goog-Algorithm"); got != "GOOG4-RSA-SHA256" {
			t.Fatalf("X-Goog-Algorithm = %q, want GOOG4-RSA-SHA256", got)
		}
		exp, err := strconv.Atoi(q.Get("X-Goog-Expires"))
		if err != nil || exp < 890 || exp > 900 {
			t.Fatalf("X-Goog-Expires = %q, want integer in [890, 900]", q.Get("X-Goog-Expires"))
		}
	})

	sampleBlobKey := "users/" + uuid.NewV7().String() + "/blobs/" + uuid.NewV7().String() + ".enc"
	validationCases := []struct {
		name string
		call func() error
	}{
		{
			name: "SignPutURL rejects empty object key",
			call: func() error {
				_, _, err := store.SignPutURL(t.Context(), "", "application/octet-stream", 1024, now.Add(time.Minute))
				return err
			},
		},
		{
			name: "SignPutURL rejects empty content type",
			call: func() error {
				_, _, err := store.SignPutURL(t.Context(), sampleBlobKey, "", 1024, now.Add(time.Minute))
				return err
			},
		},
		{
			name: "SignPutURL rejects non-positive maxBytes",
			call: func() error {
				_, _, err := store.SignPutURL(t.Context(), sampleBlobKey, "application/octet-stream", 0, now.Add(time.Minute))
				return err
			},
		},
		{
			name: "SignPutURL rejects non-future expiry",
			call: func() error {
				_, _, err := store.SignPutURL(t.Context(), sampleBlobKey, "application/octet-stream", 1024, now)
				return err
			},
		},
		{
			name: "SignGetURL rejects empty object key",
			call: func() error {
				_, err := store.SignGetURL(t.Context(), "", now.Add(time.Minute))
				return err
			},
		},
		{
			name: "SignGetURL rejects non-future expiry",
			call: func() error {
				_, err := store.SignGetURL(t.Context(), sampleBlobKey, now.Add(-time.Second))
				return err
			},
		},
	}

	for _, tc := range validationCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if err := tc.call(); err == nil {
				t.Fatalf("%s: expected error, got nil", tc.name)
			}
		})
	}
}

func TestGCSStoreDeletePrefix(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 2, 12, 0, 0, 0, time.UTC)
	userA := uuid.NewV7().String()
	userB := uuid.NewV7().String()

	t.Run("lists across pages and deletes only target user objects over gRPC", func(t *testing.T) {
		t.Parallel()

		blobB1 := "users/" + userB + "/blobs/" + uuid.NewV7().String() + ".enc"
		blobB2 := "users/" + userB + "/blobs/" + uuid.NewV7().String() + ".enc"
		initial := []string{
			"users/" + userA + "/blobs/" + uuid.NewV7().String() + ".enc",
			"users/" + userA + "/blobs/" + uuid.NewV7().String() + ".enc",
			"users/" + userA + "/blobs/" + uuid.NewV7().String() + ".enc",
			"users/" + userA + "/blobs/" + uuid.NewV7().String() + ".enc",
			blobB1,
			blobB2,
		}
		fake, endpoint := newFakeGCSStorageServer(t, "reflection-read-user-media", initial)
		store := newTestGCSStore(t, "reflection-read-user-media", endpoint, now)

		if err := store.DeletePrefix(t.Context(), "users/"+userA+"/"); err != nil {
			t.Fatalf("DeletePrefix: %v", err)
		}

		wantRemaining := []string{blobB1, blobB2}
		slices.Sort(wantRemaining)
		if got := fake.remaining("reflection-read-user-media"); !slices.Equal(got, wantRemaining) {
			t.Fatalf("remaining objects = %v, want %v", got, wantRemaining)
		}
		if fake.listCalls < 2 {
			t.Fatalf("expected paginated list calls >= 2, got %d", fake.listCalls)
		}
	})

	t.Run("treats concurrent NotFound during DeleteObject as idempotent success", func(t *testing.T) {
		t.Parallel()

		objKey := "users/" + userA + "/blobs/" + uuid.NewV7().String() + ".enc"
		fake, endpoint := newFakeGCSStorageServer(t, "reflection-read-user-media", []string{objKey})
		fake.deleteErr[objKey] = status.Error(codes.NotFound, "already deleted")
		store := newTestGCSStore(t, "reflection-read-user-media", endpoint, now)

		if err := store.DeletePrefix(t.Context(), "users/"+userA+"/"); err != nil {
			t.Fatalf("DeletePrefix with NotFound race: %v", err)
		}
	})

	t.Run("succeeds cleanly when user prefix has no objects", func(t *testing.T) {
		t.Parallel()

		fake, endpoint := newFakeGCSStorageServer(t, "reflection-read-user-media", []string{"users/" + userB + "/blobs/" + uuid.NewV7().String() + ".enc"})
		store := newTestGCSStore(t, "reflection-read-user-media", endpoint, now)

		if err := store.DeletePrefix(t.Context(), "users/"+userA+"/"); err != nil {
			t.Fatalf("DeletePrefix on empty prefix: %v", err)
		}
		if fake.deleteCalls != 0 {
			t.Fatalf("deleteCalls = %d, want 0", fake.deleteCalls)
		}
	})

	t.Run("propagates gRPC backend failures", func(t *testing.T) {
		t.Parallel()

		objKey := "users/" + userA + "/blobs/" + uuid.NewV7().String() + ".enc"
		fake, endpoint := newFakeGCSStorageServer(t, "reflection-read-user-media", []string{objKey})
		fake.deleteErr[objKey] = status.Error(codes.Unavailable, "transient gcs outage")
		store := newTestGCSStore(t, "reflection-read-user-media", endpoint, now)

		if err := store.DeletePrefix(t.Context(), "users/"+userA+"/"); err == nil {
			t.Fatal("expected error on GCS Unavailable, got nil")
		}
	})

	unsafePrefixCases := []struct {
		name   string
		prefix string
	}{
		{name: "rejects empty prefix", prefix: ""},
		{name: "rejects root slash", prefix: "/"},
		{name: "rejects top-level users prefix", prefix: "users/"},
		{name: "rejects non-users prefix", prefix: "covers/" + userA + "/"},
		{name: "rejects missing trailing slash", prefix: "users/" + userA},
		{name: "rejects nested subpath", prefix: "users/" + userA + "/blobs/"},
		{name: "rejects path traversal", prefix: "users/../"},
	}

	for _, tc := range unsafePrefixCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			fake, endpoint := newFakeGCSStorageServer(t, "reflection-read-user-media", []string{"users/" + userA + "/blobs/" + uuid.NewV7().String() + ".enc"})
			store := newTestGCSStore(t, "reflection-read-user-media", endpoint, now)

			if err := store.DeletePrefix(t.Context(), tc.prefix); err == nil {
				t.Fatalf("DeletePrefix(%q): expected error, got nil", tc.prefix)
			}
			if fake.listCalls != 0 || fake.deleteCalls != 0 {
				t.Fatalf("unsafe prefix %q triggered RPCs (list=%d, delete=%d)", tc.prefix, fake.listCalls, fake.deleteCalls)
			}
		})
	}
}

func TestGCSStoreDeleteObject(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 3, 12, 0, 0, 0, time.UTC)
	bucket := "reflection-read-user-media"
	userID := uuid.NewV7().String()
	validKey := "users/" + userID + "/blobs/" + uuid.NewV7().String() + ".enc"
	missingKey := "users/" + userID + "/blobs/" + uuid.NewV7().String() + ".enc"
	errKey := "users/" + userID + "/blobs/" + uuid.NewV7().String() + ".enc"

	tests := []struct {
		name      string
		objectKey string
		setup     func(*fakeGCSStorageServer)
		wantErr   bool
		wantNoRPC bool
	}{
		{
			name:      "deletes valid encrypted blob object",
			objectKey: validKey,
		},
		{
			name:      "treats NotFound as idempotent success",
			objectKey: missingKey,
		},
		{
			name:      "propagates backend gRPC failure",
			objectKey: errKey,
			setup: func(fake *fakeGCSStorageServer) {
				fake.deleteErr[errKey] = status.Error(codes.Unavailable, "backend down")
			},
			wantErr: true,
		},
		{
			name:      "rejects empty key before RPC",
			objectKey: "",
			wantErr:   true,
			wantNoRPC: true,
		},
		{
			name:      "rejects non-blob subpath before RPC",
			objectKey: "users/" + userID + "/other/" + uuid.NewV7().String() + ".enc",
			wantErr:   true,
			wantNoRPC: true,
		},
		{
			name:      "rejects non-enc extension before RPC",
			objectKey: "users/" + userID + "/blobs/" + uuid.NewV7().String() + ".m4a",
			wantErr:   true,
			wantNoRPC: true,
		},
		{
			name:      "rejects nil user UUID before RPC",
			objectKey: "users/" + uuid.Nil().String() + "/blobs/" + uuid.NewV7().String() + ".enc",
			wantErr:   true,
			wantNoRPC: true,
		},
		{
			name:      "rejects nil blob UUID before RPC",
			objectKey: "users/" + userID + "/blobs/" + uuid.Nil().String() + ".enc",
			wantErr:   true,
			wantNoRPC: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			fake, endpoint := newFakeGCSStorageServer(t, bucket, []string{validKey, errKey})
			if tc.setup != nil {
				tc.setup(fake)
			}
			store := newTestGCSStore(t, bucket, endpoint, now)

			err := store.DeleteObject(t.Context(), tc.objectKey)
			if tc.wantNoRPC && fake.deleteCalls != 0 {
				t.Fatalf("deleteCalls = %d, want 0", fake.deleteCalls)
			}
			if tc.wantErr {
				if err == nil {
					t.Fatalf("DeleteObject(%q) = nil, want error", tc.objectKey)
				}
				return
			}
			if err != nil {
				t.Fatalf("DeleteObject(%q): %v", tc.objectKey, err)
			}
			if slices.Contains(fake.remaining(bucket), tc.objectKey) {
				t.Fatalf("object %q still present after DeleteObject", tc.objectKey)
			}
		})
	}
}

func TestGCSStoreObjectSizeAndBucket(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 3, 12, 0, 0, 0, time.UTC)
	bucket := "reflection-read-user-media"
	userID := uuid.NewV7().String()
	blobKey := "users/" + userID + "/blobs/" + uuid.NewV7().String() + ".enc"
	errKey := "users/" + userID + "/blobs/" + uuid.NewV7().String() + ".enc"

	fake, endpoint := newFakeGCSStorageServer(t, bucket, []string{blobKey, errKey})
	fake.objects["projects/_/buckets/"+bucket][blobKey] = 1572864
	fake.getErr[errKey] = status.Error(codes.PermissionDenied, "permission denied")
	store := newTestGCSStore(t, bucket, endpoint, now)

	if got := store.Bucket(); got != bucket {
		t.Fatalf("Bucket() = %q, want %q", got, bucket)
	}

	tests := []struct {
		name         string
		objectKey    string
		wantSize     int64
		wantErr      error
		wantAny      bool
		wantNoRPC    bool
		notErrTarget error
	}{
		{
			name:      "returns object size from gRPC GetObject attrs",
			objectKey: blobKey,
			wantSize:  1572864,
		},
		{
			name:      "maps missing object to ErrObjectNotFound",
			objectKey: "users/" + userID + "/blobs/" + uuid.NewV7().String() + ".enc",
			wantErr:   media.ErrObjectNotFound,
		},
		{
			name:         "propagates non-NotFound gRPC backend error",
			objectKey:    errKey,
			wantAny:      true,
			notErrTarget: media.ErrObjectNotFound,
		},
		{
			name:      "rejects empty object key before RPC",
			objectKey: "   ",
			wantAny:   true,
			wantNoRPC: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			beforeCalls := fake.getCalls
			size, err := store.ObjectSize(t.Context(), tc.objectKey)
			if tc.wantNoRPC && fake.getCalls != beforeCalls {
				t.Fatalf("getCalls changed from %d to %d on invalid key", beforeCalls, fake.getCalls)
			}
			if tc.wantErr != nil {
				if !errors.Is(err, tc.wantErr) {
					t.Fatalf("err = %v, want %v", err, tc.wantErr)
				}
				return
			}
			if tc.wantAny {
				if err == nil {
					t.Fatal("expected error, got nil")
				}
				if tc.notErrTarget != nil && errors.Is(err, tc.notErrTarget) {
					t.Fatalf("err = %v, must not match %v", err, tc.notErrTarget)
				}
				return
			}
			if err != nil {
				t.Fatalf("ObjectSize(%q): %v", tc.objectKey, err)
			}
			if size != tc.wantSize {
				t.Fatalf("ObjectSize(%q) = %d, want %d", tc.objectKey, size, tc.wantSize)
			}
		})
	}
}
