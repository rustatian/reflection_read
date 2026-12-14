package deltas_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"sync"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/media"
	"github.com/rustatian/reflection_read/backend/internal/server"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
)

var runMigrations = sync.OnceValue(func() error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	migratorDSN := cmp.Or(os.Getenv("MIGRATOR_DATABASE_URL"), defaultMigratorURL)
	return db.Migrate(ctx, migratorDSN)
})

func openAppPool(t *testing.T) *pgxpool.Pool {
	t.Helper()

	if err := runMigrations(); err != nil {
		t.Fatalf("db.Migrate failed: %v", err)
	}
	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	pool, err := db.Open(t.Context(), appDSN)
	if err != nil {
		t.Fatalf("db.Open failed: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

func newH2CClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetUnencryptedHTTP2(true)
	return &http.Client{
		Transport: &http.Transport{Protocols: protocols},
	}
}

func generateEd25519PEM(t *testing.T) []byte {
	t.Helper()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal ed25519 pkcs8: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

type fakeBlobMediaStore struct {
	mu      sync.Mutex
	objects map[string]int64
	deleted []string
}

func newFakeBlobMediaStore() *fakeBlobMediaStore {
	return &fakeBlobMediaStore{objects: make(map[string]int64)}
}

func (f *fakeBlobMediaStore) put(objectKey string, size int64) {
	f.mu.Lock()
	f.objects[objectKey] = size
	f.mu.Unlock()
}

func (f *fakeBlobMediaStore) SignPutURL(_ context.Context, objectKey, contentType string, maxBytes int64, _ time.Time) (string, map[string]string, error) {
	return "https://storage.googleapis.com/private-bucket/" + objectKey + "?sig=put", map[string]string{
		"Content-Type":                contentType,
		"x-goog-content-length-range": fmt.Sprintf("1,%d", maxBytes),
	}, nil
}

func (f *fakeBlobMediaStore) SignGetURL(_ context.Context, objectKey string, expiresAt time.Time) (string, error) {
	return fmt.Sprintf("https://storage.googleapis.com/private-bucket/%s?sig=get&exp=%d", objectKey, expiresAt.Unix()), nil
}

func (f *fakeBlobMediaStore) ObjectSize(_ context.Context, objectKey string) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	sz, ok := f.objects[objectKey]
	if !ok {
		return 0, media.ErrObjectNotFound
	}
	return sz, nil
}

func (f *fakeBlobMediaStore) DeleteObject(_ context.Context, objectKey string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	delete(f.objects, objectKey)
	f.deleted = append(f.deleted, objectKey)
	return nil
}

type testHarness struct {
	pool    *pgxpool.Pool
	signer  *auth.TokenSigner
	media   *fakeBlobMediaStore
	syncCli reflectionreadv1connect.SyncServiceClient
	nowMu   sync.RWMutex
	now     time.Time
}

func (h *testHarness) currentNow() time.Time {
	h.nowMu.RLock()
	defer h.nowMu.RUnlock()
	return h.now
}

func (h *testHarness) advanceNow(d time.Duration) {
	h.nowMu.Lock()
	h.now = h.now.Add(d)
	h.nowMu.Unlock()
}

func newHarness(t *testing.T, blobQuotaBytes int64) *testHarness {
	t.Helper()

	pool := openAppPool(t)
	h := &testHarness{
		pool:  pool,
		media: newFakeBlobMediaStore(),
		now:   time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC),
	}

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", time.Hour, h.currentNow)
	if err != nil {
		t.Fatalf("new token signer: %v", err)
	}
	h.signer = signer

	syncSvc := deltas.NewService(&deltas.ServiceConfig{
		Pool:           pool,
		Media:          h.media,
		BlobQuotaBytes: blobQuotaBytes,
		Now:            h.currentNow,
	})

	handler := server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		deltas.RegisterConnectRoutes(mux, syncSvc, signer)
	})
	ts := httptest.NewUnstartedServer(handler)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	h.syncCli = reflectionreadv1connect.NewSyncServiceClient(newH2CClient(), ts.URL)
	return h
}

func (h *testHarness) seedUser(t *testing.T) (uuid.UUID, string) {
	return h.seedUserWithEntitlement(t, "pro", "active")
}

func (h *testHarness) seedUserWithEntitlement(t *testing.T, tier, status string) (uuid.UUID, string) {
	t.Helper()

	uid := uuid.NewV7()
	if err := db.WithTenantTx(t.Context(), h.pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(), "INSERT INTO users (id) VALUES ($1)", uid.String()); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(),
			"INSERT INTO entitlements (user_id, tier, status) VALUES ($1, $2, $3)",
			uid.String(), tier, status,
		)
		return err
	}); err != nil {
		t.Fatalf("seed user: %v", err)
	}
	t.Cleanup(func() {
		cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanCtx, h.pool, uid, func(tx pgx.Tx) error {
			_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", uid.String())
			return nil
		})
	})

	tok, err := h.signer.Issue(uid)
	if err != nil {
		t.Fatalf("issue token: %v", err)
	}
	return uid, tok
}

func makeCiphertext(tag byte, size int) []byte {
	buf := bytes.Repeat([]byte{tag}, size)
	buf[0] = 0x01
	return buf
}

func TestPushPullRecordsConflictAndTenantIsolation(t *testing.T) {
	h := newHarness(t, deltas.DefaultBlobQuotaBytes)
	_, tokA := h.seedUser(t)
	_, tokB := h.seedUser(t)

	rec1 := uuid.NewV7().String()
	rec2 := uuid.NewV7().String()
	ct1 := makeCiphertext(0xA1, 96)
	ct2 := makeCiphertext(0xB2, 128)

	// 1. Push two new records for User A.
	pushReq := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{
		Records: []*reflectionreadv1.PushRecordItem{
			{RecordId: rec1, ExpectedVersion: 0, Version: 1, Ciphertext: ct1},
			{RecordId: rec2, ExpectedVersion: 0, Version: 1, Ciphertext: ct2},
		},
	})
	pushReq.Header().Set("Authorization", "Bearer "+tokA)
	pushResp, err := h.syncCli.PushRecords(t.Context(), pushReq)
	if err != nil {
		t.Fatalf("PushRecords: %v", err)
	}
	if len(pushResp.Msg.GetCommitted()) != 2 || len(pushResp.Msg.GetConflicts()) != 0 {
		t.Fatalf("committed=%d conflicts=%d, want 2 and 0", len(pushResp.Msg.GetCommitted()), len(pushResp.Msg.GetConflicts()))
	}
	if pushResp.Msg.GetNextCursor() <= 0 {
		t.Fatalf("next_cursor = %d, want > 0", pushResp.Msg.GetNextCursor())
	}

	// 2. User B must see zero records from User A (FORCE RLS).
	pullB := connect.NewRequest(&reflectionreadv1.PullRecordsRequest{Cursor: 0, Limit: 50})
	pullB.Header().Set("Authorization", "Bearer "+tokB)
	pullBResp, err := h.syncCli.PullRecords(t.Context(), pullB)
	if err != nil {
		t.Fatalf("PullRecords(userB): %v", err)
	}
	if len(pullBResp.Msg.GetRecords()) != 0 {
		t.Fatalf("user B saw %d records from user A, want 0", len(pullBResp.Msg.GetRecords()))
	}

	// 3. Cursor pagination with limit=1 returns rec1 then rec2 strictly ordered by sync_seq.
	page1Req := connect.NewRequest(&reflectionreadv1.PullRecordsRequest{Cursor: 0, Limit: 1})
	page1Req.Header().Set("Authorization", "Bearer "+tokA)
	page1, err := h.syncCli.PullRecords(t.Context(), page1Req)
	if err != nil {
		t.Fatalf("PullRecords page 1: %v", err)
	}
	if !page1.Msg.GetHasMore() || len(page1.Msg.GetRecords()) != 1 || page1.Msg.GetRecords()[0].GetRecordId() != rec1 {
		t.Fatalf("unexpected page 1: hasMore=%v count=%d", page1.Msg.GetHasMore(), len(page1.Msg.GetRecords()))
	}
	if !bytes.Equal(page1.Msg.GetRecords()[0].GetCiphertext(), ct1) {
		t.Fatal("pulled ciphertext for rec1 did not match pushed bytes")
	}

	page2Req := connect.NewRequest(&reflectionreadv1.PullRecordsRequest{Cursor: page1.Msg.GetNextCursor(), Limit: 1})
	page2Req.Header().Set("Authorization", "Bearer "+tokA)
	page2, err := h.syncCli.PullRecords(t.Context(), page2Req)
	if err != nil {
		t.Fatalf("PullRecords page 2: %v", err)
	}
	if page2.Msg.GetHasMore() || len(page2.Msg.GetRecords()) != 1 || page2.Msg.GetRecords()[0].GetRecordId() != rec2 {
		t.Fatalf("unexpected page 2: hasMore=%v count=%d", page2.Msg.GetHasMore(), len(page2.Msg.GetRecords()))
	}

	// 4. Optimistic concurrency conflict: pushing rec1 with expected_version=0 returns authoritative server record (version=1).
	conflictReq := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{
		Records: []*reflectionreadv1.PushRecordItem{
			{RecordId: rec1, ExpectedVersion: 0, Version: 1, Ciphertext: makeCiphertext(0xCC, 80)},
		},
	})
	conflictReq.Header().Set("Authorization", "Bearer "+tokA)
	conflictResp, err := h.syncCli.PushRecords(t.Context(), conflictReq)
	if err != nil {
		t.Fatalf("PushRecords conflict: %v", err)
	}
	if len(conflictResp.Msg.GetCommitted()) != 0 || len(conflictResp.Msg.GetConflicts()) != 1 {
		t.Fatalf("committed=%d conflicts=%d, want 0 and 1", len(conflictResp.Msg.GetCommitted()), len(conflictResp.Msg.GetConflicts()))
	}
	srvRec := conflictResp.Msg.GetConflicts()[0].GetServerRecord()
	if srvRec.GetVersion() != 1 || !bytes.Equal(srvRec.GetCiphertext(), ct1) {
		t.Fatalf("conflict server record version=%d, want 1 with original ciphertext", srvRec.GetVersion())
	}
	if conflictResp.Msg.GetNextCursor() < pushResp.Msg.GetNextCursor() {
		t.Fatalf("conflict-only next_cursor = %d, want >= %d", conflictResp.Msg.GetNextCursor(), pushResp.Msg.GetNextCursor())
	}

	// 5. Updating rec1 to version=2 with deleted=true commits a tombstone with deleted_at set.
	ct1Deleted := makeCiphertext(0xDD, 80)
	delReq := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{
		Records: []*reflectionreadv1.PushRecordItem{
			{RecordId: rec1, ExpectedVersion: 1, Version: 2, Ciphertext: ct1Deleted, Deleted: true},
		},
	})
	delReq.Header().Set("Authorization", "Bearer "+tokA)
	delResp, err := h.syncCli.PushRecords(t.Context(), delReq)
	if err != nil {
		t.Fatalf("PushRecords tombstone: %v", err)
	}
	if len(delResp.Msg.GetCommitted()) != 1 || delResp.Msg.GetCommitted()[0].GetDeletedAt() == nil || delResp.Msg.GetCommitted()[0].GetVersion() != 2 {
		t.Fatalf("expected version 2 tombstone with deleted_at set: %+v", delResp.Msg.GetCommitted())
	}
}

func TestEncryptedBlobLifecycleAndQuota(t *testing.T) {
	h := newHarness(t, 1024)
	uid, tok := h.seedUser(t)

	blob1 := uuid.NewV7().String()
	blob2 := uuid.NewV7().String()

	// 1. InitBlobUpload mints V4 Signed PUT URL locked to application/octet-stream and exact size.
	initReq := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{
		BlobId:    blob1,
		SizeBytes: 600,
	})
	initReq.Header().Set("Authorization", "Bearer "+tok)
	initResp, err := h.syncCli.InitBlobUpload(t.Context(), initReq)
	if err != nil {
		t.Fatalf("InitBlobUpload(blob1): %v", err)
	}
	wantKey := fmt.Sprintf("users/%s/blobs/%s.enc", uid.String(), blob1)
	if initResp.Msg.GetUpload().GetObjectKey() != wantKey {
		t.Fatalf("object_key = %q, want %q", initResp.Msg.GetUpload().GetObjectKey(), wantKey)
	}
	if initResp.Msg.GetUpload().GetUploadHeaders()["Content-Type"] != "application/octet-stream" {
		t.Fatalf("Content-Type header = %q, want application/octet-stream", initResp.Msg.GetUpload().GetUploadHeaders()["Content-Type"])
	}

	// 2. GetBlobDownloadURL returns CodeNotFound until the object actually exists in GCS.
	dlReq := connect.NewRequest(&reflectionreadv1.GetBlobDownloadURLRequest{BlobId: blob1})
	dlReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := h.syncCli.GetBlobDownloadURL(t.Context(), dlReq); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("GetBlobDownloadURL before upload code = %v, want CodeNotFound", connect.CodeOf(err))
	}

	// 3. Once uploaded to GCS, GetBlobDownloadURL succeeds and returns signed GET URL.
	h.media.put(wantKey, 600)
	dlResp, err := h.syncCli.GetBlobDownloadURL(t.Context(), dlReq)
	if err != nil {
		t.Fatalf("GetBlobDownloadURL after upload: %v", err)
	}
	if dlResp.Msg.GetDownloadUrl() == "" {
		t.Fatal("expected non-empty signed download URL")
	}

	// 4. Second blob exceeding 1024-byte test quota fails with CodeResourceExhausted.
	quotaReq := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{
		BlobId:    blob2,
		SizeBytes: 600,
	})
	quotaReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := h.syncCli.InitBlobUpload(t.Context(), quotaReq); connect.CodeOf(err) != connect.CodeResourceExhausted {
		t.Fatalf("InitBlobUpload over quota code = %v, want CodeResourceExhausted", connect.CodeOf(err))
	}

	// 5. DeleteBlob removes GCS object and reclaims quota so blob2 succeeds.
	delReq := connect.NewRequest(&reflectionreadv1.DeleteBlobRequest{BlobId: blob1})
	delReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := h.syncCli.DeleteBlob(t.Context(), delReq); err != nil {
		t.Fatalf("DeleteBlob: %v", err)
	}
	if _, err := h.syncCli.InitBlobUpload(t.Context(), quotaReq); err != nil {
		t.Fatalf("InitBlobUpload(blob2) after delete: %v", err)
	}
}

func TestStalePendingBlobReconciliationPreservesUploadedAndEvictsAbandoned(t *testing.T) {
	h := newHarness(t, 1024)
	uid, tok := h.seedUser(t)

	uploadedID := uuid.NewV7().String()
	abandonedID := uuid.NewV7().String()
	newID := uuid.NewV7().String()
	overQuotaID := uuid.NewV7().String()

	// 1. Register two pending blobs totaling 1000 bytes; upload only the first to GCS.
	reqUploaded := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: uploadedID, SizeBytes: 600})
	reqUploaded.Header().Set("Authorization", "Bearer "+tok)
	uploadedResp, err := h.syncCli.InitBlobUpload(t.Context(), reqUploaded)
	if err != nil {
		t.Fatalf("InitBlobUpload(uploaded): %v", err)
	}
	h.media.put(uploadedResp.Msg.GetUpload().GetObjectKey(), 600)

	reqAbandoned := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: abandonedID, SizeBytes: 400})
	reqAbandoned.Header().Set("Authorization", "Bearer "+tok)
	if _, err := h.syncCli.InitBlobUpload(t.Context(), reqAbandoned); err != nil {
		t.Fatalf("InitBlobUpload(abandoned): %v", err)
	}

	// 2. Advance past the 24h stale pending threshold and mint a fresh token.
	h.advanceNow(25 * time.Hour)
	tok, err = h.signer.Issue(uid)
	if err != nil {
		t.Fatalf("re-issue token after clock advance: %v", err)
	}

	// 3. Requesting 400 bytes triggers GCS verification: abandoned row is evicted, uploaded row is promoted to ready.
	reqNew := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: newID, SizeBytes: 400})
	reqNew.Header().Set("Authorization", "Bearer "+tok)
	if _, err := h.syncCli.InitBlobUpload(t.Context(), reqNew); err != nil {
		t.Fatalf("InitBlobUpload(new) after stale reconciliation: %v", err)
	}

	// 4. Verify uploaded blob was preserved and promoted to ready, while abandoned blob was deleted.
	var uploadedStatus string
	var abandonedCount int
	if err := db.WithTenantSnapshotTx(t.Context(), h.pool, uid, func(tx pgx.Tx) error {
		if err := tx.QueryRow(t.Context(),
			"SELECT status FROM encrypted_blobs WHERE user_id = $1 AND blob_id = $2",
			uid.String(), uploadedID,
		).Scan(&uploadedStatus); err != nil {
			return err
		}
		return tx.QueryRow(t.Context(),
			"SELECT count(*) FROM encrypted_blobs WHERE user_id = $1 AND blob_id = $2",
			uid.String(), abandonedID,
		).Scan(&abandonedCount)
	}); err != nil {
		t.Fatalf("inspect reconciled encrypted_blobs: %v", err)
	}
	if uploadedStatus != "ready" {
		t.Fatalf("uploaded blob status = %q, want ready", uploadedStatus)
	}
	if abandonedCount != 0 {
		t.Fatalf("abandoned blob row count = %d, want 0", abandonedCount)
	}

	// 5. Verify uploaded blob remains downloadable and still counts against quota.
	dlReq := connect.NewRequest(&reflectionreadv1.GetBlobDownloadURLRequest{BlobId: uploadedID})
	dlReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := h.syncCli.GetBlobDownloadURL(t.Context(), dlReq); err != nil {
		t.Fatalf("GetBlobDownloadURL(uploaded) failed after reconciliation: %v", err)
	}

	reqOver := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: overQuotaID, SizeBytes: 100})
	reqOver.Header().Set("Authorization", "Bearer "+tok)
	if _, err := h.syncCli.InitBlobUpload(t.Context(), reqOver); connect.CodeOf(err) != connect.CodeResourceExhausted {
		t.Fatalf("InitBlobUpload(overQuota) code = %v, want CodeResourceExhausted", connect.CodeOf(err))
	}

	// 6. Undersized (<41B) stale pending objects in GCS are deleted and evicted so they cannot pin quota permanently.
	h2 := newHarness(t, 512)
	uid2, tok2 := h2.seedUser(t)
	undersizedID := uuid.NewV7().String()
	reqUndersized := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: undersizedID, SizeBytes: 400})
	reqUndersized.Header().Set("Authorization", "Bearer "+tok2)
	undersizedResp, err := h2.syncCli.InitBlobUpload(t.Context(), reqUndersized)
	if err != nil {
		t.Fatalf("InitBlobUpload(undersized): %v", err)
	}
	undersizedKey := undersizedResp.Msg.GetUpload().GetObjectKey()
	h2.media.put(undersizedKey, 12)

	h2.advanceNow(25 * time.Hour)
	tok2, err = h2.signer.Issue(uid2)
	if err != nil {
		t.Fatalf("re-issue token for undersized test: %v", err)
	}

	reqReplacement := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: uuid.NewV7().String(), SizeBytes: 400})
	reqReplacement.Header().Set("Authorization", "Bearer "+tok2)
	if _, err := h2.syncCli.InitBlobUpload(t.Context(), reqReplacement); err != nil {
		t.Fatalf("InitBlobUpload after undersized stale eviction: %v", err)
	}
	if _, statErr := h2.media.ObjectSize(t.Context(), undersizedKey); statErr == nil {
		t.Fatalf("expected undersized stale GCS object %q to be deleted", undersizedKey)
	}
}

func TestPushRecordsValidation(t *testing.T) {
	h := newHarness(t, deltas.DefaultBlobQuotaBytes)
	_, tok := h.seedUser(t)
	id := uuid.NewV7().String()

	cases := []struct {
		name  string
		items []*reflectionreadv1.PushRecordItem
	}{
		{
			name:  "invalid uuid",
			items: []*reflectionreadv1.PushRecordItem{{RecordId: "not-a-uuid", ExpectedVersion: 0, Version: 1, Ciphertext: makeCiphertext(1, 64)}},
		},
		{
			name:  "version mismatch",
			items: []*reflectionreadv1.PushRecordItem{{RecordId: id, ExpectedVersion: 0, Version: 2, Ciphertext: makeCiphertext(1, 64)}},
		},
		{
			name:  "version exceeds int64 max",
			items: []*reflectionreadv1.PushRecordItem{{RecordId: id, ExpectedVersion: math.MaxInt64, Version: math.MaxInt64 + 1, Ciphertext: makeCiphertext(1, 64)}},
		},
		{
			name:  "ciphertext too short",
			items: []*reflectionreadv1.PushRecordItem{{RecordId: id, ExpectedVersion: 0, Version: 1, Ciphertext: []byte("short")}},
		},
		{
			name: "duplicate record id",
			items: []*reflectionreadv1.PushRecordItem{
				{RecordId: id, ExpectedVersion: 0, Version: 1, Ciphertext: makeCiphertext(1, 64)},
				{RecordId: id, ExpectedVersion: 0, Version: 1, Ciphertext: makeCiphertext(2, 64)},
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{Records: tc.items})
			req.Header().Set("Authorization", "Bearer "+tok)
			if _, err := h.syncCli.PushRecords(t.Context(), req); connect.CodeOf(err) != connect.CodeInvalidArgument {
				t.Fatalf("PushRecords(%s) code = %v, want CodeInvalidArgument", tc.name, connect.CodeOf(err))
			}
		})
	}
}

func TestSyncWriteProGatingAndDowngradeReadCleanup(t *testing.T) {
	h := newHarness(t, deltas.DefaultBlobQuotaBytes)
	_, freeTok := h.seedUserWithEntitlement(t, "free", "active")
	proID, proTok := h.seedUserWithEntitlement(t, "pro", "active")

	recID := uuid.NewV7().String()
	blobID := uuid.NewV7().String()

	// 1. Free user is denied sync record and blob writes with CodePermissionDenied.
	freePush := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{
		Records: []*reflectionreadv1.PushRecordItem{
			{RecordId: recID, ExpectedVersion: 0, Version: 1, Ciphertext: makeCiphertext(0x11, 80)},
		},
	})
	freePush.Header().Set("Authorization", "Bearer "+freeTok)
	if _, err := h.syncCli.PushRecords(t.Context(), freePush); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("Free PushRecords code = %v, want CodePermissionDenied", connect.CodeOf(err))
	}

	freeBlob := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: blobID, SizeBytes: 256})
	freeBlob.Header().Set("Authorization", "Bearer "+freeTok)
	if _, err := h.syncCli.InitBlobUpload(t.Context(), freeBlob); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("Free InitBlobUpload code = %v, want CodePermissionDenied", connect.CodeOf(err))
	}

	// 2. Pro user pushes a record and uploads a blob.
	proPush := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{
		Records: []*reflectionreadv1.PushRecordItem{
			{RecordId: recID, ExpectedVersion: 0, Version: 1, Ciphertext: makeCiphertext(0x22, 80)},
		},
	})
	proPush.Header().Set("Authorization", "Bearer "+proTok)
	if _, err := h.syncCli.PushRecords(t.Context(), proPush); err != nil {
		t.Fatalf("Pro PushRecords: %v", err)
	}

	proBlob := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: blobID, SizeBytes: 256})
	proBlob.Header().Set("Authorization", "Bearer "+proTok)
	uploadResp, err := h.syncCli.InitBlobUpload(t.Context(), proBlob)
	if err != nil {
		t.Fatalf("Pro InitBlobUpload: %v", err)
	}
	h.media.put(uploadResp.Msg.GetUpload().GetObjectKey(), 256)

	// 3. Expire the Pro subscription: writes fail with CodePermissionDenied, while read and cleanup stay accessible.
	if err := db.WithTenantWriteTx(t.Context(), h.pool, proID, func(tx pgx.Tx) error {
		_, err := tx.Exec(t.Context(),
			"UPDATE entitlements SET tier = 'free', status = 'expired' WHERE user_id = $1",
			proID.String(),
		)
		return err
	}); err != nil {
		t.Fatalf("expire pro entitlement: %v", err)
	}

	expiredPush := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{
		Records: []*reflectionreadv1.PushRecordItem{
			{RecordId: recID, ExpectedVersion: 1, Version: 2, Ciphertext: makeCiphertext(0x33, 80)},
		},
	})
	expiredPush.Header().Set("Authorization", "Bearer "+proTok)
	if _, err := h.syncCli.PushRecords(t.Context(), expiredPush); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("Downgraded PushRecords code = %v, want CodePermissionDenied", connect.CodeOf(err))
	}

	expiredBlob := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{BlobId: uuid.NewV7().String(), SizeBytes: 256})
	expiredBlob.Header().Set("Authorization", "Bearer "+proTok)
	if _, err := h.syncCli.InitBlobUpload(t.Context(), expiredBlob); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("Downgraded InitBlobUpload code = %v, want CodePermissionDenied", connect.CodeOf(err))
	}

	pullReq := connect.NewRequest(&reflectionreadv1.PullRecordsRequest{Cursor: 0, Limit: 10})
	pullReq.Header().Set("Authorization", "Bearer "+proTok)
	pullResp, err := h.syncCli.PullRecords(t.Context(), pullReq)
	if err != nil {
		t.Fatalf("Downgraded PullRecords: %v", err)
	}
	if len(pullResp.Msg.GetRecords()) != 1 || pullResp.Msg.GetRecords()[0].GetRecordId() != recID {
		t.Fatalf("Downgraded PullRecords records = %+v, want 1 record %s", pullResp.Msg.GetRecords(), recID)
	}

	dlReq := connect.NewRequest(&reflectionreadv1.GetBlobDownloadURLRequest{BlobId: blobID})
	dlReq.Header().Set("Authorization", "Bearer "+proTok)
	if _, err := h.syncCli.GetBlobDownloadURL(t.Context(), dlReq); err != nil {
		t.Fatalf("Downgraded GetBlobDownloadURL: %v", err)
	}

	delReq := connect.NewRequest(&reflectionreadv1.DeleteBlobRequest{BlobId: blobID})
	delReq.Header().Set("Authorization", "Bearer "+proTok)
	if _, err := h.syncCli.DeleteBlob(t.Context(), delReq); err != nil {
		t.Fatalf("Downgraded DeleteBlob: %v", err)
	}
}
