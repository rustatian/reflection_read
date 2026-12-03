package library_test

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/protobuf/types/known/fieldmaskpb"
	"google.golang.org/protobuf/types/known/timestamppb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/books"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/me"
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
		Transport: &http.Transport{
			Protocols: protocols,
		},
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

type fakeMediaStore struct {
	mu          sync.Mutex
	putCalls    []signedPutCall
	getCalls    []string
	objectSizes map[string]int64
	objectErrs  map[string]error
	putErr      error
	getErr      error
}

type signedPutCall struct {
	objectKey   string
	contentType string
	maxBytes    int64
	expiresAt   time.Time
}

func (f *fakeMediaStore) SignPutURL(_ context.Context, objectKey, contentType string, maxBytes int64, expiresAt time.Time) (string, map[string]string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.putErr != nil {
		return "", nil, f.putErr
	}
	f.putCalls = append(f.putCalls, signedPutCall{
		objectKey:   objectKey,
		contentType: contentType,
		maxBytes:    maxBytes,
		expiresAt:   expiresAt,
	})
	return "https://storage.googleapis.com/private-bucket/" + objectKey + "?sig=put", map[string]string{
		"Content-Type":                contentType,
		"x-goog-content-length-range": fmt.Sprintf("1,%d", maxBytes),
	}, nil
}

func (f *fakeMediaStore) SignGetURL(_ context.Context, objectKey string, expiresAt time.Time) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.getErr != nil {
		return "", f.getErr
	}
	f.getCalls = append(f.getCalls, objectKey)
	return fmt.Sprintf("https://storage.googleapis.com/private-bucket/%s?sig=get&exp=%d", objectKey, expiresAt.Unix()), nil
}

func (f *fakeMediaStore) ObjectSize(_ context.Context, objectKey string) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := f.objectErrs[objectKey]; err != nil {
		return 0, err
	}
	size, ok := f.objectSizes[objectKey]
	if !ok {
		return 0, media.ErrObjectNotFound
	}
	return size, nil
}

type enqueuedTranscribe struct {
	userID         uuid.UUID
	noteID         uuid.UUID
	idempotencyKey string
}

type fakeTranscribeEnqueuer struct {
	mu    sync.Mutex
	calls []enqueuedTranscribe
	err   error
}

func (f *fakeTranscribeEnqueuer) EnqueueTranscribe(_ context.Context, userID, noteID uuid.UUID, idempotencyKey string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	f.calls = append(f.calls, enqueuedTranscribe{
		userID:         userID,
		noteID:         noteID,
		idempotencyKey: idempotencyKey,
	})
	return nil
}

type enqueuedReflect struct {
	userID         uuid.UUID
	userBookID     uuid.UUID
	reflectionID   uuid.UUID
	idempotencyKey string
}

type fakeReflectEnqueuer struct {
	mu    sync.Mutex
	calls []enqueuedReflect
	err   error
}

func (f *fakeReflectEnqueuer) EnqueueReflect(_ context.Context, userID, userBookID, reflectionID uuid.UUID, idempotencyKey string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	f.calls = append(f.calls, enqueuedReflect{
		userID:         userID,
		userBookID:     userBookID,
		reflectionID:   reflectionID,
		idempotencyKey: idempotencyKey,
	})
	return nil
}

func (f *fakeReflectEnqueuer) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

type fakeCatalogCoverURLer struct{}

func (fakeCatalogCoverURLer) PublicURL(objectKey string) string {
	return "https://storage.googleapis.com/catalog-bucket/" + objectKey
}

type fakeCoverEnsurer struct {
	pool  *pgxpool.Pool
	calls atomic.Int32
	fn    func(ctx context.Context, catalogBookID uuid.UUID) (string, error)
}

func (f *fakeCoverEnsurer) EnsureCatalogCover(ctx context.Context, catalogBookID uuid.UUID) (string, error) {
	f.calls.Add(1)
	if f.fn != nil {
		return f.fn(ctx, catalogBookID)
	}
	objectKey := "covers/" + catalogBookID.String() + ".jpg"
	tag, err := f.pool.Exec(ctx, "UPDATE books_catalog SET cover_gcs_key = $2 WHERE id = $1", catalogBookID.String(), objectKey)
	if err != nil {
		return "", err
	}
	if tag.RowsAffected() == 0 {
		return "", books.ErrCatalogBookNotFound
	}
	return "https://storage.googleapis.com/catalog-bucket/" + objectKey, nil
}

type testHarness struct {
	pool            *pgxpool.Pool
	media           *fakeMediaStore
	ensurer         *fakeCoverEnsurer
	enqueuer        *fakeTranscribeEnqueuer
	reflectEnqueuer *fakeReflectEnqueuer
	signer          *auth.TokenSigner
	client          reflectionreadv1connect.LibraryServiceClient
	nowMu           sync.RWMutex
	now             time.Time
}

func (h *testHarness) currentNow() time.Time {
	h.nowMu.RLock()
	defer h.nowMu.RUnlock()
	return h.now
}

func (h *testHarness) advanceNow(d time.Duration) {
	h.nowMu.Lock()
	defer h.nowMu.Unlock()
	h.now = h.now.Add(d)
}

func newHarness(t *testing.T) *testHarness {
	return newHarnessWithConfig(t, time.Date(2026, 6, 15, 12, 0, 0, 0, time.UTC), 0)
}

func newHarnessWithConfig(t *testing.T, initialNow time.Time, dailyLimitMicros int64) *testHarness {
	t.Helper()

	pool := openAppPool(t)
	h := &testHarness{
		pool: pool,
		media: &fakeMediaStore{
			objectSizes: make(map[string]int64),
			objectErrs:  make(map[string]error),
		},
		ensurer:         &fakeCoverEnsurer{pool: pool},
		enqueuer:        new(fakeTranscribeEnqueuer),
		reflectEnqueuer: new(fakeReflectEnqueuer),
		now:             initialNow,
	}

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 48*time.Hour, h.currentNow)
	if err != nil {
		t.Fatalf("new token signer: %v", err)
	}
	h.signer = signer

	meSvc := me.NewService(&me.ServiceConfig{
		Pool: pool,
		Now:  h.currentNow,
	})
	libSvc := library.NewService(&library.ServiceConfig{
		Pool:                   pool,
		Media:                  h.media,
		AudioObjects:           h.media,
		TranscribeEnqueuer:     h.enqueuer,
		ReflectEnqueuer:        h.reflectEnqueuer,
		CatalogCovers:          fakeCatalogCoverURLer{},
		CoverEnsurer:           h.ensurer,
		DailyAICostLimitMicros: dailyLimitMicros,
		Now:                    h.currentNow,
	})

	handler := server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		library.RegisterConnectRoutes(mux, libSvc, signer, meSvc, nil)
	})
	ts := httptest.NewUnstartedServer(handler)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	h.client = reflectionreadv1connect.NewLibraryServiceClient(newH2CClient(), ts.URL, connect.WithGRPC())
	return h
}

func (h *testHarness) createUser(t *testing.T, consented bool) (uuid.UUID, string) {
	t.Helper()

	uid := uuid.NewV7()
	err := db.WithTenantTx(t.Context(), h.pool, uid, func(tx pgx.Tx) error {
		var consentAt *time.Time
		if consented {
			consentAt = new(h.now)
		}
		if _, err := tx.Exec(t.Context(),
			"INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, $2, $3)",
			uid.String(), "Reader "+uid.String()[:8], consentAt,
		); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(),
			"INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'free', 'active')",
			uid.String(),
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed user: %v", err)
	}

	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(ctx, h.pool, uid, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, "DELETE FROM users WHERE id = $1", uid.String())
			return err
		})
	})

	token, err := h.signer.Issue(uid)
	if err != nil {
		t.Fatalf("issue access token: %v", err)
	}
	return uid, token
}

func (h *testHarness) seedCatalogBook(t *testing.T, sourceCover *string) uuid.UUID {
	t.Helper()

	id := uuid.NewV7()
	if _, err := h.pool.Exec(t.Context(),
		"INSERT INTO books_catalog (id, title, author, source_cover_url) VALUES ($1, 'Catalog Title', 'Catalog Author', $2)",
		id.String(), sourceCover,
	); err != nil {
		t.Fatalf("seed catalog book: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, _ = h.pool.Exec(ctx, "DELETE FROM books_catalog WHERE id = $1", id.String())
	})
	return id
}

func authReq[T any](token string, msg *T, idemKey ...string) *connect.Request[T] {
	req := connect.NewRequest(msg)
	if token != "" {
		req.Header().Set("Authorization", "Bearer "+token)
	}
	if len(idemKey) > 0 && idemKey[0] != "" {
		req.Header().Set("Idempotency-Key", idemKey[0])
	}
	return req
}

func assertConnectCode(t *testing.T, err error, want connect.Code) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected connect error %v, got nil", want)
	}
	if got := connect.CodeOf(err); got != want {
		t.Fatalf("connect code = %v, want %v (err: %v)", got, want, err)
	}
}

func TestLibraryBooksCRUDAndCoverCaching(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	userA, tokenA := h.createUser(t, false)
	_, tokenB := h.createUser(t, false)

	t.Run("manual add, progress_percent, skills dedup, update mask, custom cover, and soft delete", func(t *testing.T) {
		bookID := uuid.NewV7().String()
		started := h.now.Add(-48 * time.Hour)

		addResp, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
			Id:            bookID,
			Title:         "  Designing Data-Intensive Applications  ",
			Author:        "Martin Kleppmann",
			PublishedYear: new(int32(2017)),
			PageCount:     new(int32(600)),
			CurrentPage:   150,
			Status:        reflectionreadv1.ReadingStatus_READING_STATUS_READING,
			Skills:        []string{"Distributed Systems", "distributed systems", " Architecture "},
			StartedAt:     timestamppb.New(started),
		}))
		if err != nil {
			t.Fatalf("AddBook failed: %v", err)
		}

		book := addResp.Msg.GetBook()
		if book.GetId() != bookID {
			t.Fatalf("book.id = %q, want %q", book.GetId(), bookID)
		}
		if book.GetTitle() != "Designing Data-Intensive Applications" {
			t.Fatalf("book.title = %q, want trimmed title", book.GetTitle())
		}
		if book.GetProgressPercent() != 25 {
			t.Fatalf("progress_percent = %d, want 25", book.GetProgressPercent())
		}
		if book.GetSyncSeq() <= 0 {
			t.Fatalf("sync_seq = %d, want > 0", book.GetSyncSeq())
		}
		if len(book.GetSkills()) != 2 || book.GetSkills()[0].GetName() != "Distributed Systems" || book.GetSkills()[1].GetName() != "Architecture" {
			t.Fatalf("skills = %+v, want [Distributed Systems, Architecture]", book.GetSkills())
		}

		// Cross-tenant GetBook must fail with NotFound under RLS.
		_, err = h.client.GetBook(ctx, authReq(tokenB, &reflectionreadv1.GetBookRequest{Id: bookID}))
		assertConnectCode(t, err, connect.CodeNotFound)

		// InitBookCoverUpload mints a 5-minute V4 Signed PUT URL scoped to users/<uid>/covers/.
		coverInit, err := h.client.InitBookCoverUpload(ctx, authReq(tokenA, &reflectionreadv1.InitBookCoverUploadRequest{
			UserBookId:  bookID,
			ContentType: "image/webp",
			SizeBytes:   204800,
		}))
		if err != nil {
			t.Fatalf("InitBookCoverUpload failed: %v", err)
		}
		upload := coverInit.Msg.GetUpload()
		wantPrefix := "users/" + userA.String() + "/covers/"
		if !strings.HasPrefix(upload.GetObjectKey(), wantPrefix) || !strings.HasSuffix(upload.GetObjectKey(), ".webp") {
			t.Fatalf("cover object_key = %q, want prefix %q and .webp suffix", upload.GetObjectKey(), wantPrefix)
		}
		if upload.GetMaxBytes() != library.MaxCoverSizeBytes {
			t.Fatalf("max_bytes = %d, want %d", upload.GetMaxBytes(), library.MaxCoverSizeBytes)
		}
		if !upload.GetExpiresAt().AsTime().Equal(h.now.Add(library.DefaultCoverUploadTTL)) {
			t.Fatalf("expires_at = %v, want %v", upload.GetExpiresAt().AsTime(), h.now.Add(library.DefaultCoverUploadTTL))
		}

		// UpdateBook applies FieldMask updates including custom cover, clearing nullable published_year,
		// replacing skills, and transitioning status to READ (progress_percent = 100).
		finished := h.now
		updResp, err := h.client.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
			Id:                bookID,
			PublishedYear:     nil,
			Status:            new(reflectionreadv1.ReadingStatus_READING_STATUS_READ),
			CustomCoverGcsKey: new(upload.GetObjectKey()),
			Skills:            []string{"Data Engineering"},
			FinishedAt:        timestamppb.New(finished),
			UpdateMask: &fieldmaskpb.FieldMask{
				Paths: []string{"published_year", "status", "custom_cover_gcs_key", "skills", "finished_at"},
			},
		}))
		if err != nil {
			t.Fatalf("UpdateBook failed: %v", err)
		}
		updated := updResp.Msg.GetBook()
		if updated.PublishedYear != nil {
			t.Fatalf("published_year = %v, want nil after mask clear", *updated.PublishedYear)
		}
		if updated.GetStatus() != reflectionreadv1.ReadingStatus_READING_STATUS_READ {
			t.Fatalf("status = %v, want READ", updated.GetStatus())
		}
		if updated.GetProgressPercent() != 100 {
			t.Fatalf("progress_percent = %d, want 100 for READ book", updated.GetProgressPercent())
		}
		if !strings.Contains(updated.GetCoverUrl(), upload.GetObjectKey()) || !strings.Contains(updated.GetCoverUrl(), "sig=get") {
			t.Fatalf("cover_url = %q, want signed GET URL for custom cover", updated.GetCoverUrl())
		}
		if len(updated.GetSkills()) != 1 || updated.GetSkills()[0].GetName() != "Data Engineering" {
			t.Fatalf("skills = %+v, want [Data Engineering]", updated.GetSkills())
		}
		if updated.GetSyncSeq() <= book.GetSyncSeq() {
			t.Fatalf("sync_seq = %d, want > %d", updated.GetSyncSeq(), book.GetSyncSeq())
		}

		// Clearing skills via FieldMask empties skills and advances sync_seq.
		clearSkillsResp, err := h.client.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
			Id:         bookID,
			UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"skills"}},
		}))
		if err != nil {
			t.Fatalf("UpdateBook clear skills failed: %v", err)
		}
		if len(clearSkillsResp.Msg.GetBook().GetSkills()) != 0 {
			t.Fatalf("skills = %+v, want empty", clearSkillsResp.Msg.GetBook().GetSkills())
		}
		if clearSkillsResp.Msg.GetBook().GetSyncSeq() <= updated.GetSyncSeq() {
			t.Fatalf("sync_seq = %d, want > %d", clearSkillsResp.Msg.GetBook().GetSyncSeq(), updated.GetSyncSeq())
		}

		// DeleteBook soft-deletes the book so GetBook returns NotFound and row keeps deleted_at tombstone.
		if _, err := h.client.DeleteBook(ctx, authReq(tokenA, &reflectionreadv1.DeleteBookRequest{Id: bookID})); err != nil {
			t.Fatalf("DeleteBook failed: %v", err)
		}
		_, err = h.client.GetBook(ctx, authReq(tokenA, &reflectionreadv1.GetBookRequest{Id: bookID}))
		assertConnectCode(t, err, connect.CodeNotFound)

		var deletedAt *time.Time
		err = db.WithTenantTx(ctx, h.pool, userA, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, "SELECT deleted_at FROM user_books WHERE id = $1", bookID).Scan(&deletedAt)
		})
		if err != nil || deletedAt == nil {
			t.Fatalf("expected non-nil deleted_at tombstone, got deletedAt=%v err=%v", deletedAt, err)
		}
	})

	t.Run("catalog book add triggers EnsureCatalogCover and falls back to source_cover_url on transient cover error", func(t *testing.T) {
		sourceURL := "https://images.example.com/book.jpg"
		catID := h.seedCatalogBook(t, new(sourceURL))

		addResp, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
			Id:            uuid.NewV7().String(),
			CatalogBookId: new(catID.String()),
			Title:         "Catalog Title",
			Author:        "Catalog Author",
			Status:        reflectionreadv1.ReadingStatus_READING_STATUS_WANT_TO_READ,
		}))
		if err != nil {
			t.Fatalf("AddBook with catalog_book_id failed: %v", err)
		}
		wantCover := "https://storage.googleapis.com/catalog-bucket/covers/" + catID.String() + ".jpg"
		if addResp.Msg.GetBook().GetCoverUrl() != wantCover {
			t.Fatalf("cover_url = %q, want %q", addResp.Msg.GetBook().GetCoverUrl(), wantCover)
		}

		// Transient cover caching failure must not block AddBook and must preserve source_cover_url fallback.
		catID2 := h.seedCatalogBook(t, new("https://images.example.com/fallback.jpg"))
		h.ensurer.fn = func(context.Context, uuid.UUID) (string, error) {
			return "", errors.New("upstream cover timeout")
		}
		t.Cleanup(func() { h.ensurer.fn = nil })

		addResp2, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
			Id:            uuid.NewV7().String(),
			CatalogBookId: new(catID2.String()),
			Title:         "Fallback Title",
			Author:        "Fallback Author",
			Status:        reflectionreadv1.ReadingStatus_READING_STATUS_READING,
		}))
		if err != nil {
			t.Fatalf("AddBook fallback failed: %v", err)
		}
		if addResp2.Msg.GetBook().GetCoverUrl() != "https://images.example.com/fallback.jpg" {
			t.Fatalf("fallback cover_url = %q, want source_cover_url", addResp2.Msg.GetBook().GetCoverUrl())
		}
	})

	t.Run("ListBooks returns tab counts, status filter, and stable cursor pagination", func(t *testing.T) {
		_, tok := h.createUser(t, false)
		statuses := []reflectionreadv1.ReadingStatus{
			reflectionreadv1.ReadingStatus_READING_STATUS_READING,
			reflectionreadv1.ReadingStatus_READING_STATUS_READING,
			reflectionreadv1.ReadingStatus_READING_STATUS_READ,
			reflectionreadv1.ReadingStatus_READING_STATUS_WANT_TO_READ,
		}
		addedIDs := make([]string, 0, len(statuses))
		for i, st := range statuses {
			id := uuid.NewV7().String()
			addedIDs = append(addedIDs, id)
			if _, err := h.client.AddBook(ctx, authReq(tok, &reflectionreadv1.AddBookRequest{
				Id:     id,
				Title:  fmt.Sprintf("Book %d", i),
				Author: "Author",
				Status: st,
			})); err != nil {
				t.Fatalf("seed book %d: %v", i, err)
			}
		}

		// Paginate all books with limit=2.
		var seen []string
		var cursor *string
		for {
			resp, err := h.client.ListBooks(ctx, authReq(tok, &reflectionreadv1.ListBooksRequest{
				Cursor: cursor,
				Limit:  2,
			}))
			if err != nil {
				t.Fatalf("ListBooks page failed: %v", err)
			}
			counts := resp.Msg.GetCounts()
			if counts.GetReading() != 2 || counts.GetRead() != 1 || counts.GetWantToRead() != 1 || counts.GetAll() != 4 {
				t.Fatalf("counts = %+v, want {2,1,1,4}", counts)
			}
			for _, item := range resp.Msg.GetItems() {
				seen = append(seen, item.GetId())
			}
			if resp.Msg.NextCursor == nil {
				break
			}
			cursor = resp.Msg.NextCursor
		}
		if len(seen) != len(addedIDs) {
			t.Fatalf("paginated count = %d, want %d", len(seen), len(addedIDs))
		}
		slices.Sort(seen)
		slices.Sort(addedIDs)
		if !slices.Equal(seen, addedIDs) {
			t.Fatalf("paginated IDs = %v, want %v", seen, addedIDs)
		}

		// Filtered list still reports global status tab counts.
		filtered, err := h.client.ListBooks(ctx, authReq(tok, &reflectionreadv1.ListBooksRequest{
			Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
			Limit:  10,
		}))
		if err != nil {
			t.Fatalf("ListBooks filtered failed: %v", err)
		}
		if len(filtered.Msg.GetItems()) != 2 {
			t.Fatalf("filtered items = %d, want 2", len(filtered.Msg.GetItems()))
		}
		if filtered.Msg.GetCounts().GetAll() != 4 {
			t.Fatalf("counts.all = %d, want 4", filtered.Msg.GetCounts().GetAll())
		}
	})
}

func TestLibraryValidationTable(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	userA, tokenA := h.createUser(t, false)
	userB, _ := h.createUser(t, false)

	validBookID := uuid.NewV7().String()
	if _, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
		Id:     validBookID,
		Title:  "Valid Book",
		Author: "Valid Author",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	})); err != nil {
		t.Fatalf("seed book: %v", err)
	}

	tests := []struct {
		name     string
		call     func() error
		wantCode connect.Code
	}{
		{
			name: "rejects unauthenticated ListBooks",
			call: func() error {
				_, err := h.client.ListBooks(ctx, authReq("", &reflectionreadv1.ListBooksRequest{}))
				return err
			},
			wantCode: connect.CodeUnauthenticated,
		},
		{
			name: "rejects UUIDv4 id on AddBook",
			call: func() error {
				_, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
					Id:     uuid.New().String(),
					Title:  "Book",
					Author: "Author",
					Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects uppercase UUIDv7 on AddBook",
			call: func() error {
				_, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
					Id:     strings.ToUpper(uuid.NewV7().String()),
					Title:  "Book",
					Author: "Author",
					Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects unspecified status on AddBook",
			call: func() error {
				_, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
					Id:     uuid.NewV7().String(),
					Title:  "Book",
					Author: "Author",
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects out-of-range published_year on AddBook",
			call: func() error {
				_, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
					Id:            uuid.NewV7().String(),
					Title:         "Book",
					Author:        "Author",
					PublishedYear: new(int32(999)),
					Status:        reflectionreadv1.ReadingStatus_READING_STATUS_READING,
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects duplicate book id without idempotency key",
			call: func() error {
				_, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
					Id:     validBookID,
					Title:  "Duplicate",
					Author: "Author",
					Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
				}))
				return err
			},
			wantCode: connect.CodeAlreadyExists,
		},
		{
			name: "rejects unknown catalog_book_id on AddBook",
			call: func() error {
				_, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
					Id:            uuid.NewV7().String(),
					CatalogBookId: new(uuid.NewV7().String()),
					Title:         "Missing Catalog",
					Author:        "Author",
					Status:        reflectionreadv1.ReadingStatus_READING_STATUS_READING,
				}))
				return err
			},
			wantCode: connect.CodeNotFound,
		},
		{
			name: "rejects empty update_mask on UpdateBook",
			call: func() error {
				_, err := h.client.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
					Id:    validBookID,
					Title: new("New Title"),
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects cross-tenant custom_cover_gcs_key on UpdateBook",
			call: func() error {
				_, err := h.client.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
					Id:                validBookID,
					CustomCoverGcsKey: new("users/" + userB.String() + "/covers/" + uuid.NewV7().String() + ".jpg"),
					UpdateMask:        &fieldmaskpb.FieldMask{Paths: []string{"custom_cover_gcs_key"}},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects path traversal custom_cover_gcs_key on UpdateBook",
			call: func() error {
				_, err := h.client.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
					Id:                validBookID,
					CustomCoverGcsKey: new("users/" + userA.String() + "/covers/../avatars/a.jpg"),
					UpdateMask:        &fieldmaskpb.FieldMask{Paths: []string{"custom_cover_gcs_key"}},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects oversized cover upload init",
			call: func() error {
				_, err := h.client.InitBookCoverUpload(ctx, authReq(tokenA, &reflectionreadv1.InitBookCoverUploadRequest{
					UserBookId:  validBookID,
					ContentType: "image/jpeg",
					SizeBytes:   library.MaxCoverSizeBytes + 1,
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects malformed cursor on ListBooks",
			call: func() error {
				_, err := h.client.ListBooks(ctx, authReq(tokenA, &reflectionreadv1.ListBooksRequest{
					Cursor: new("not-a-valid-cursor"),
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects voice note exceeding 2 MiB cap",
			call: func() error {
				_, err := h.client.InitVoiceNote(ctx, authReq(tokenA, &reflectionreadv1.InitVoiceNoteRequest{
					Id:               uuid.NewV7().String(),
					UserBookId:       validBookID,
					AudioDurationSec: 60,
					AudioSizeBytes:   int32(library.MaxVoiceSizeBytes) + 1,
					WaveformPeaks:    []float32{0.5},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects voice note exceeding 300 second cap",
			call: func() error {
				_, err := h.client.InitVoiceNote(ctx, authReq(tokenA, &reflectionreadv1.InitVoiceNoteRequest{
					Id:               uuid.NewV7().String(),
					UserBookId:       validBookID,
					AudioDurationSec: 301,
					AudioSizeBytes:   1024,
					WaveformPeaks:    []float32{0.5},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects voice note with NaN waveform peak",
			call: func() error {
				_, err := h.client.InitVoiceNote(ctx, authReq(tokenA, &reflectionreadv1.InitVoiceNoteRequest{
					Id:               uuid.NewV7().String(),
					UserBookId:       validBookID,
					AudioDurationSec: 30,
					AudioSizeBytes:   1024,
					WaveformPeaks:    []float32{float32(math.NaN())},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects voice note with waveform peak above 1",
			call: func() error {
				_, err := h.client.InitVoiceNote(ctx, authReq(tokenA, &reflectionreadv1.InitVoiceNoteRequest{
					Id:               uuid.NewV7().String(),
					UserBookId:       validBookID,
					AudioDurationSec: 30,
					AudioSizeBytes:   1024,
					WaveformPeaks:    []float32{1.01},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects short idempotency-key header",
			call: func() error {
				_, err := h.client.CreateTextNote(ctx, authReq(tokenA, &reflectionreadv1.CreateTextNoteRequest{
					Id:         uuid.NewV7().String(),
					UserBookId: validBookID,
					Content:    "note",
				}, "short"))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects unknown UpdateBook update_mask path",
			call: func() error {
				_, err := h.client.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
					Id:         validBookID,
					UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"unknown_field"}},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects clearing non-nullable title on UpdateBook",
			call: func() error {
				_, err := h.client.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
					Id:         validBookID,
					UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"title"}},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects empty update_mask on UpdateAction",
			call: func() error {
				_, err := h.client.UpdateAction(ctx, authReq(tokenA, &reflectionreadv1.UpdateActionRequest{
					Id: uuid.NewV7().String(),
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects unknown update_mask path on UpdateAction",
			call: func() error {
				_, err := h.client.UpdateAction(ctx, authReq(tokenA, &reflectionreadv1.UpdateActionRequest{
					Id:         uuid.NewV7().String(),
					UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"bad_path"}},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects negative sort_order on UpdateAction",
			call: func() error {
				_, err := h.client.UpdateAction(ctx, authReq(tokenA, &reflectionreadv1.UpdateActionRequest{
					Id:         uuid.NewV7().String(),
					SortOrder:  new(int32(-1)),
					UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"sort_order"}},
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			assertConnectCode(t, tc.call(), tc.wantCode)
		})
	}
}

func TestLibraryNotesVoiceAndAudioURLs(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	userA, tokenA := h.createUser(t, false)
	_, tokenB := h.createUser(t, false)

	bookID := uuid.NewV7().String()
	if _, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
		Id:     bookID,
		Title:  "Thinking in Systems",
		Author: "Donella Meadows",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	})); err != nil {
		t.Fatalf("seed book: %v", err)
	}

	textID := uuid.NewV7().String()
	t1 := h.now.Add(-2 * time.Hour)
	textResp, err := h.client.CreateTextNote(ctx, authReq(tokenA, &reflectionreadv1.CreateTextNoteRequest{
		Id:         textID,
		UserBookId: bookID,
		Content:    "Feedback loops stabilize or amplify system behavior.",
		CreatedAt:  timestamppb.New(t1),
	}))
	if err != nil {
		t.Fatalf("CreateTextNote failed: %v", err)
	}
	if textResp.Msg.GetNote().GetKind() != reflectionreadv1.NoteKind_NOTE_KIND_TEXT {
		t.Fatalf("kind = %v, want TEXT", textResp.Msg.GetNote().GetKind())
	}

	voiceID := uuid.NewV7().String()
	t2 := h.now.Add(-1 * time.Hour)
	peaks := []float32{0.1, 0.45, 0.9, 0.3}
	voiceResp, err := h.client.InitVoiceNote(ctx, authReq(tokenA, &reflectionreadv1.InitVoiceNoteRequest{
		Id:               voiceID,
		UserBookId:       bookID,
		AudioDurationSec: 45,
		AudioSizeBytes:   180000,
		WaveformPeaks:    peaks,
		CreatedAt:        timestamppb.New(t2),
	}))
	if err != nil {
		t.Fatalf("InitVoiceNote failed: %v", err)
	}
	vNote := voiceResp.Msg.GetNote()
	vUpload := voiceResp.Msg.GetUpload()
	wantAudioKey := "users/" + userA.String() + "/audio/" + voiceID + ".m4a"
	if vNote.GetKind() != reflectionreadv1.NoteKind_NOTE_KIND_VOICE {
		t.Fatalf("voice kind = %v, want VOICE", vNote.GetKind())
	}
	if vNote.GetTranscriptionStatus() != reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_PENDING_UPLOAD {
		t.Fatalf("transcription_status = %v, want PENDING_UPLOAD", vNote.GetTranscriptionStatus())
	}
	if !slices.Equal(vNote.GetWaveformPeaks(), peaks) {
		t.Fatalf("waveform_peaks = %v, want %v", vNote.GetWaveformPeaks(), peaks)
	}
	if vUpload.GetObjectKey() != wantAudioKey {
		t.Fatalf("object_key = %q, want %q", vUpload.GetObjectKey(), wantAudioKey)
	}
	if vUpload.GetMaxBytes() != library.MaxVoiceSizeBytes {
		t.Fatalf("max_bytes = %d, want %d", vUpload.GetMaxBytes(), library.MaxVoiceSizeBytes)
	}
	if vUpload.GetUploadHeaders()["Content-Type"] != "audio/mp4" {
		t.Fatalf("Content-Type header = %q, want audio/mp4", vUpload.GetUploadHeaders()["Content-Type"])
	}
	if !vUpload.GetExpiresAt().AsTime().Equal(h.now.Add(library.DefaultVoiceUploadTTL)) {
		t.Fatalf("voice upload expires_at = %v, want %v", vUpload.GetExpiresAt().AsTime(), h.now.Add(library.DefaultVoiceUploadTTL))
	}

	// GetBook reflects notes_count = 2.
	bookResp, err := h.client.GetBook(ctx, authReq(tokenA, &reflectionreadv1.GetBookRequest{Id: bookID}))
	if err != nil {
		t.Fatalf("GetBook failed: %v", err)
	}
	if bookResp.Msg.GetBook().GetNotesCount() != 2 {
		t.Fatalf("notes_count = %d, want 2", bookResp.Msg.GetBook().GetNotesCount())
	}

	// ListBookNotes paginates newest-first and supports kind filter.
	page1, err := h.client.ListBookNotes(ctx, authReq(tokenA, &reflectionreadv1.ListBookNotesRequest{
		UserBookId: bookID,
		Limit:      1,
	}))
	if err != nil {
		t.Fatalf("ListBookNotes page 1 failed: %v", err)
	}
	if len(page1.Msg.GetItems()) != 1 || page1.Msg.GetItems()[0].GetId() != voiceID || page1.Msg.NextCursor == nil {
		t.Fatalf("page1 = %+v, want voice note with next_cursor", page1.Msg)
	}
	page2, err := h.client.ListBookNotes(ctx, authReq(tokenA, &reflectionreadv1.ListBookNotesRequest{
		UserBookId: bookID,
		Cursor:     page1.Msg.NextCursor,
		Limit:      1,
	}))
	if err != nil {
		t.Fatalf("ListBookNotes page 2 failed: %v", err)
	}
	if len(page2.Msg.GetItems()) != 1 || page2.Msg.GetItems()[0].GetId() != textID || page2.Msg.NextCursor != nil {
		t.Fatalf("page2 = %+v, want text note without next_cursor", page2.Msg)
	}

	voiceOnly, err := h.client.ListBookNotes(ctx, authReq(tokenA, &reflectionreadv1.ListBookNotesRequest{
		UserBookId: bookID,
		Kind:       reflectionreadv1.NoteKind_NOTE_KIND_VOICE,
	}))
	if err != nil || len(voiceOnly.Msg.GetItems()) != 1 || voiceOnly.Msg.GetItems()[0].GetId() != voiceID {
		t.Fatalf("voice-only list = %+v, err=%v", voiceOnly, err)
	}

	// UpdateNote updates content and advances sync_seq.
	updNote, err := h.client.UpdateNote(ctx, authReq(tokenA, &reflectionreadv1.UpdateNoteRequest{
		Id:      voiceID,
		Content: "Edited transcript",
	}))
	if err != nil {
		t.Fatalf("UpdateNote failed: %v", err)
	}
	if updNote.Msg.GetNote().GetContent() != "Edited transcript" || updNote.Msg.GetNote().GetSyncSeq() <= vNote.GetSyncSeq() {
		t.Fatalf("updated note = %+v, want updated content and higher sync_seq", updNote.Msg.GetNote())
	}

	// GetNoteAudioUrl mints 15-minute V4 Signed GET URL for voice note; rejects text note & cross-tenant access.
	audioResp, err := h.client.GetNoteAudioUrl(ctx, authReq(tokenA, &reflectionreadv1.GetNoteAudioUrlRequest{NoteId: voiceID}))
	if err != nil {
		t.Fatalf("GetNoteAudioUrl failed: %v", err)
	}
	if !strings.Contains(audioResp.Msg.GetAudioUrl(), wantAudioKey) {
		t.Fatalf("audio_url = %q, want key %q", audioResp.Msg.GetAudioUrl(), wantAudioKey)
	}
	if !audioResp.Msg.GetExpiresAt().AsTime().Equal(h.now.Add(library.DefaultMediaDownloadTTL)) {
		t.Fatalf("audio expires_at = %v, want %v", audioResp.Msg.GetExpiresAt().AsTime(), h.now.Add(library.DefaultMediaDownloadTTL))
	}

	_, err = h.client.GetNoteAudioUrl(ctx, authReq(tokenA, &reflectionreadv1.GetNoteAudioUrlRequest{NoteId: textID}))
	assertConnectCode(t, err, connect.CodeNotFound)

	_, err = h.client.GetNoteAudioUrl(ctx, authReq(tokenB, &reflectionreadv1.GetNoteAudioUrlRequest{NoteId: voiceID}))
	assertConnectCode(t, err, connect.CodeNotFound)

	// DeleteNote soft-deletes note and drops notes_count to 1.
	if _, err := h.client.DeleteNote(ctx, authReq(tokenA, &reflectionreadv1.DeleteNoteRequest{Id: textID})); err != nil {
		t.Fatalf("DeleteNote failed: %v", err)
	}
	bookResp, err = h.client.GetBook(ctx, authReq(tokenA, &reflectionreadv1.GetBookRequest{Id: bookID}))
	if err != nil || bookResp.Msg.GetBook().GetNotesCount() != 1 {
		t.Fatalf("notes_count after delete = %d (err=%v), want 1", bookResp.Msg.GetBook().GetNotesCount(), err)
	}
}

func TestLibraryReflectionsAndActions(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	userA, tokenA := h.createUser(t, false)

	bookID := uuid.NewV7().String()
	if _, err := h.client.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
		Id:     bookID,
		Title:  "Good Strategy Bad Strategy",
		Author: "Richard Rumelt",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READ,
	})); err != nil {
		t.Fatalf("seed book: %v", err)
	}

	noteResp, err := h.client.CreateTextNote(ctx, authReq(tokenA, &reflectionreadv1.CreateTextNoteRequest{
		Id:         uuid.NewV7().String(),
		UserBookId: bookID,
		Content:    "Kernel of good strategy: diagnosis, guiding policy, coherent actions.",
	}))
	if err != nil {
		t.Fatalf("seed note: %v", err)
	}
	watermark := noteResp.Msg.GetNote().GetSyncSeq()

	// Before any reflection exists, GetLatestBookReflection returns nil reflection and user-authored actions.
	act1ID := uuid.NewV7().String()
	act1Resp, err := h.client.CreateBookAction(ctx, authReq(tokenA, &reflectionreadv1.CreateBookActionRequest{
		Id:         act1ID,
		UserBookId: bookID,
		Text:       "Write one-page diagnosis before sprint planning",
		SortOrder:  2,
	}))
	if err != nil {
		t.Fatalf("CreateBookAction failed: %v", err)
	}
	if !act1Resp.Msg.GetAction().GetIsUserEdited() {
		t.Fatal("user-authored action must have is_user_edited = true")
	}

	emptyRef, err := h.client.GetLatestBookReflection(ctx, authReq(tokenA, &reflectionreadv1.GetLatestBookReflectionRequest{
		UserBookId: bookID,
	}))
	if err != nil {
		t.Fatalf("GetLatestBookReflection before reflection failed: %v", err)
	}
	if emptyRef.Msg.GetReflection() != nil || len(emptyRef.Msg.GetActions()) != 1 {
		t.Fatalf("got reflection=%v actions=%d, want nil and 1", emptyRef.Msg.GetReflection(), len(emptyRef.Msg.GetActions()))
	}

	// Seed version 1 and version 2 reflections; version 2 has watermark == note sync_seq so stale == false.
	refV2ID := uuid.NewV7().String()
	err = db.WithTenantWriteTx(ctx, h.pool, userA, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx,
			`INSERT INTO reflections (id, user_id, user_book_id, version, status, sections, summary_short, source_notes_watermark, generated_at)
			 VALUES ($1, $2, $3, 1, 'ready', '{}'::jsonb, 'Old summary', $4, $5)`,
			uuid.NewV7().String(), userA.String(), bookID, watermark-1, h.now.Add(-time.Hour),
		); err != nil {
			return err
		}
		_, err := tx.Exec(ctx,
			`INSERT INTO reflections (id, user_id, user_book_id, version, status, sections, summary_short, source_notes_watermark, generated_at)
			 VALUES ($1, $2, $3, 2, 'ready', '{"what_stayed":"Diagnosis first","where_stuck":"Trade-offs","aha_moments":"Kernel","personal_connections":"Roadmap"}'::jsonb, 'Latest summary', $4, $5)`,
			refV2ID, userA.String(), bookID, watermark, h.now,
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed reflections: %v", err)
	}

	act2ID := uuid.NewV7().String()
	if _, err := h.client.CreateBookAction(ctx, authReq(tokenA, &reflectionreadv1.CreateBookActionRequest{
		Id:           act2ID,
		UserBookId:   bookID,
		ReflectionId: new(refV2ID),
		Text:         "Cut two low-leverage initiatives",
		SortOrder:    1,
	})); err != nil {
		t.Fatalf("CreateBookAction linked to reflection failed: %v", err)
	}

	latest, err := h.client.GetLatestBookReflection(ctx, authReq(tokenA, &reflectionreadv1.GetLatestBookReflectionRequest{
		UserBookId: bookID,
	}))
	if err != nil {
		t.Fatalf("GetLatestBookReflection failed: %v", err)
	}
	ref := latest.Msg.GetReflection()
	if ref.GetId() != refV2ID || ref.GetVersion() != 2 || ref.GetStale() {
		t.Fatalf("reflection = %+v, want v2 non-stale", ref)
	}
	if ref.GetWhatStayed() != "Diagnosis first" || ref.GetWhereStuck() != "Trade-offs" || ref.GetAhaMoments() != "Kernel" || ref.GetPersonalConnections() != "Roadmap" {
		t.Fatalf("reflection sections mismatch: %+v", ref)
	}
	if len(latest.Msg.GetActions()) != 2 || latest.Msg.GetActions()[0].GetId() != act2ID || latest.Msg.GetActions()[1].GetId() != act1ID {
		t.Fatalf("actions order = %+v, want [%s, %s]", latest.Msg.GetActions(), act2ID, act1ID)
	}

	// Mutating a note advances notes.sync_seq past source_notes_watermark and flips stale to true.
	if _, err := h.client.UpdateNote(ctx, authReq(tokenA, &reflectionreadv1.UpdateNoteRequest{
		Id:      noteResp.Msg.GetNote().GetId(),
		Content: "Updated strategy note",
	})); err != nil {
		t.Fatalf("UpdateNote failed: %v", err)
	}
	latestStale, err := h.client.GetLatestBookReflection(ctx, authReq(tokenA, &reflectionreadv1.GetLatestBookReflectionRequest{
		UserBookId: bookID,
	}))
	if err != nil || !latestStale.Msg.GetReflection().GetStale() {
		t.Fatalf("expected stale=true after note mutation, got stale=%v err=%v", latestStale.Msg.GetReflection().GetStale(), err)
	}

	// UpdateAction toggles completion (auto-filling completed_at when not in mask), updates text/sort_order, then clears completion.
	completedResp, err := h.client.UpdateAction(ctx, authReq(tokenA, &reflectionreadv1.UpdateActionRequest{
		Id:          act2ID,
		IsCompleted: new(true),
		SortOrder:   new(int32(5)),
		UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"is_completed", "sort_order"}},
	}))
	if err != nil {
		t.Fatalf("UpdateAction complete failed: %v", err)
	}
	act := completedResp.Msg.GetAction()
	if !act.GetIsCompleted() || act.GetCompletedAt() == nil || act.GetSortOrder() != 5 {
		t.Fatalf("completed action = %+v, want completed with non-nil completed_at and sort_order 5", act)
	}

	reopenedResp, err := h.client.UpdateAction(ctx, authReq(tokenA, &reflectionreadv1.UpdateActionRequest{
		Id:          act2ID,
		IsCompleted: new(false),
		UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"is_completed"}},
	}))
	if err != nil {
		t.Fatalf("UpdateAction reopen failed: %v", err)
	}
	if reopenedResp.Msg.GetAction().GetIsCompleted() || reopenedResp.Msg.GetAction().GetCompletedAt() != nil {
		t.Fatalf("reopened action = %+v, want is_completed=false and completed_at=nil", reopenedResp.Msg.GetAction())
	}

	// Explicit completed_at mask sets and clears completed_at directly.
	explicitTime := h.currentNow().Add(-30 * time.Minute).Truncate(time.Microsecond)
	explicitResp, err := h.client.UpdateAction(ctx, authReq(tokenA, &reflectionreadv1.UpdateActionRequest{
		Id:          act2ID,
		IsCompleted: new(true),
		CompletedAt: timestamppb.New(explicitTime),
		UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"is_completed", "completed_at"}},
	}))
	if err != nil {
		t.Fatalf("UpdateAction explicit completed_at failed: %v", err)
	}
	if !explicitResp.Msg.GetAction().GetCompletedAt().AsTime().Equal(explicitTime) {
		t.Fatalf("completed_at = %v, want %v", explicitResp.Msg.GetAction().GetCompletedAt().AsTime(), explicitTime)
	}

	clearedAtResp, err := h.client.UpdateAction(ctx, authReq(tokenA, &reflectionreadv1.UpdateActionRequest{
		Id:         act2ID,
		UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"completed_at"}},
	}))
	if err != nil {
		t.Fatalf("UpdateAction clear completed_at failed: %v", err)
	}
	if clearedAtResp.Msg.GetAction().GetCompletedAt() != nil {
		t.Fatalf("completed_at = %v, want nil after mask clear", clearedAtResp.Msg.GetAction().GetCompletedAt())
	}

	// DeleteAction soft-deletes and hides action from GetLatestBookReflection.
	if _, err := h.client.DeleteAction(ctx, authReq(tokenA, &reflectionreadv1.DeleteActionRequest{Id: act1ID})); err != nil {
		t.Fatalf("DeleteAction failed: %v", err)
	}
	afterDelete, err := h.client.GetLatestBookReflection(ctx, authReq(tokenA, &reflectionreadv1.GetLatestBookReflectionRequest{
		UserBookId: bookID,
	}))
	if err != nil || len(afterDelete.Msg.GetActions()) != 1 || afterDelete.Msg.GetActions()[0].GetId() != act2ID {
		t.Fatalf("actions after delete = %+v, err=%v", afterDelete, err)
	}

	// DeleteBook cascades soft-deletes to remaining child notes, reflections, and actions.
	if _, err := h.client.DeleteBook(ctx, authReq(tokenA, &reflectionreadv1.DeleteBookRequest{Id: bookID})); err != nil {
		t.Fatalf("DeleteBook failed: %v", err)
	}
	err = db.WithTenantTx(ctx, h.pool, userA, func(tx pgx.Tx) error {
		for _, tbl := range []string{"notes", "reflections", "reflection_actions"} {
			var activeCount int
			if scanErr := tx.QueryRow(ctx, "SELECT count(*) FROM "+tbl+" WHERE user_book_id = $1 AND deleted_at IS NULL", bookID).Scan(&activeCount); scanErr != nil {
				return scanErr
			}
			if activeCount != 0 {
				t.Errorf("%s active rows after DeleteBook = %d, want 0", tbl, activeCount)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("verify cascade soft-deletes: %v", err)
	}
}

func TestLibraryIdempotencyAndAIConsentGating(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	_, tokenNoConsent := h.createUser(t, false)
	_, tokenConsented := h.createUser(t, true)
	_, tokenOther := h.createUser(t, false)

	// Same idempotency-key + same payload replays exact AddBook response without advancing sync_seq.
	idemKey := "idem-add-book-" + uuid.NewV7().String()
	addMsg := &reflectionreadv1.AddBookRequest{
		Id:     uuid.NewV7().String(),
		Title:  "Idempotent Book",
		Author: "Author",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	}
	first, err := h.client.AddBook(ctx, authReq(tokenNoConsent, addMsg, idemKey))
	if err != nil {
		t.Fatalf("first AddBook failed: %v", err)
	}
	replay, err := h.client.AddBook(ctx, authReq(tokenNoConsent, addMsg, idemKey))
	if err != nil {
		t.Fatalf("replay AddBook failed: %v", err)
	}
	if replay.Msg.GetBook().GetId() != first.Msg.GetBook().GetId() || replay.Msg.GetBook().GetSyncSeq() != first.Msg.GetBook().GetSyncSeq() {
		t.Fatalf("replay = %+v, want exact match with first = %+v", replay.Msg.GetBook(), first.Msg.GetBook())
	}

	// Same idempotency-key with a different request payload fails with AlreadyExists (409).
	diffMsg := &reflectionreadv1.AddBookRequest{
		Id:     uuid.NewV7().String(),
		Title:  "Different Book",
		Author: "Author",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	}
	_, err = h.client.AddBook(ctx, authReq(tokenNoConsent, diffMsg, idemKey))
	assertConnectCode(t, err, connect.CodeAlreadyExists)

	// Another tenant can safely use the same idempotency-key value.
	_, err = h.client.AddBook(ctx, authReq(tokenOther, diffMsg, idemKey))
	if err != nil {
		t.Fatalf("other tenant with same idempotency key failed: %v", err)
	}

	// InitBookCoverUpload honors idempotency-key and replays the exact same object_key.
	coverKey := "idem-cover-" + uuid.NewV7().String()
	coverReq := &reflectionreadv1.InitBookCoverUploadRequest{
		UserBookId:  first.Msg.GetBook().GetId(),
		ContentType: "image/png",
		SizeBytes:   12345,
	}
	c1, err := h.client.InitBookCoverUpload(ctx, authReq(tokenNoConsent, coverReq, coverKey))
	if err != nil {
		t.Fatalf("first InitBookCoverUpload failed: %v", err)
	}
	c2, err := h.client.InitBookCoverUpload(ctx, authReq(tokenNoConsent, coverReq, coverKey))
	if err != nil {
		t.Fatalf("replay InitBookCoverUpload failed: %v", err)
	}
	if c1.Msg.GetUpload().GetObjectKey() != c2.Msg.GetUpload().GetObjectKey() {
		t.Fatalf("replayed cover object_key = %q, want %q", c2.Msg.GetUpload().GetObjectKey(), c1.Msg.GetUpload().GetObjectKey())
	}

	// Reusing an idempotency-key across a different procedure fails with AlreadyExists.
	_, err = h.client.CreateTextNote(ctx, authReq(tokenNoConsent, &reflectionreadv1.CreateTextNoteRequest{
		Id:         uuid.NewV7().String(),
		UserBookId: first.Msg.GetBook().GetId(),
		Content:    "Cross procedure key reuse",
	}, idemKey))
	assertConnectCode(t, err, connect.CodeAlreadyExists)

	// A failed request must not poison the idempotency-key for a subsequent valid request.
	poisonKey := "idem-non-poison-" + uuid.NewV7().String()
	_, err = h.client.AddBook(ctx, authReq(tokenNoConsent, &reflectionreadv1.AddBookRequest{
		Id:     uuid.NewV7().String(),
		Title:  "   ",
		Author: "Author",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	}, poisonKey))
	assertConnectCode(t, err, connect.CodeInvalidArgument)

	if _, err := h.client.AddBook(ctx, authReq(tokenNoConsent, &reflectionreadv1.AddBookRequest{
		Id:          uuid.NewV7().String(),
		Title:       "Valid After Failure",
		Author:      "Author",
		PageCount:   new(int32(1)),
		CurrentPage: math.MaxInt32,
		Status:      reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	}, poisonKey)); err != nil {
		t.Fatalf("AddBook after failed attempt with same idempotency-key failed: %v", err)
	}

	// Concurrent duplicate AddBook requests with the same idempotency-key both succeed with identical results.
	concKey := "idem-concurrent-" + uuid.NewV7().String()
	concBookReq := &reflectionreadv1.AddBookRequest{
		Id:     uuid.NewV7().String(),
		Title:  "Concurrent Idempotent Book",
		Author: "Author",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	}
	var (
		concWG   sync.WaitGroup
		concRes  = make([]*reflectionreadv1.UserBook, 4)
		concErrs = make([]error, 4)
	)
	for i := range 4 {
		concWG.Go(func() {
			r, callErr := h.client.AddBook(ctx, authReq(tokenNoConsent, concBookReq, concKey))
			if callErr != nil {
				concErrs[i] = callErr
				return
			}
			concRes[i] = r.Msg.GetBook()
		})
	}
	concWG.Wait()
	for i := range 4 {
		if concErrs[i] != nil {
			t.Fatalf("concurrent AddBook[%d] failed: %v", i, concErrs[i])
		}
		if concRes[i].GetSyncSeq() != concRes[0].GetSyncSeq() {
			t.Fatalf("concurrent AddBook[%d] sync_seq = %d, want %d", i, concRes[i].GetSyncSeq(), concRes[0].GetSyncSeq())
		}
	}

	// Idempotent UpdateBook and DeleteBook replay cleanly without advancing sync_seq or failing NotFound.
	updKey := "idem-update-" + uuid.NewV7().String()
	updReq := &reflectionreadv1.UpdateBookRequest{
		Id:          concBookReq.GetId(),
		CurrentPage: new(int32(10)),
		UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"current_page"}},
	}
	u1, err := h.client.UpdateBook(ctx, authReq(tokenNoConsent, updReq, updKey))
	if err != nil {
		t.Fatalf("first UpdateBook failed: %v", err)
	}
	u2, err := h.client.UpdateBook(ctx, authReq(tokenNoConsent, updReq, updKey))
	if err != nil {
		t.Fatalf("replay UpdateBook failed: %v", err)
	}
	if u1.Msg.GetBook().GetSyncSeq() != u2.Msg.GetBook().GetSyncSeq() {
		t.Fatalf("replayed UpdateBook sync_seq = %d, want %d", u2.Msg.GetBook().GetSyncSeq(), u1.Msg.GetBook().GetSyncSeq())
	}

	delKey := "idem-delete-" + uuid.NewV7().String()
	delReq := &reflectionreadv1.DeleteBookRequest{Id: concBookReq.GetId()}
	if _, err := h.client.DeleteBook(ctx, authReq(tokenNoConsent, delReq, delKey)); err != nil {
		t.Fatalf("first DeleteBook failed: %v", err)
	}
	if _, err := h.client.DeleteBook(ctx, authReq(tokenNoConsent, delReq, delKey)); err != nil {
		t.Fatalf("replay DeleteBook failed: %v", err)
	}

	// Advancing past the 24-hour TTL lets an expired idempotency-key be reused with a new payload.
	h.advanceNow(library.DefaultIdempotencyTTL + time.Hour)
	if _, err := h.client.AddBook(ctx, authReq(tokenNoConsent, &reflectionreadv1.AddBookRequest{
		Id:     uuid.NewV7().String(),
		Title:  "Reused After Expiry",
		Author: "Author",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	}, idemKey)); err != nil {
		t.Fatalf("AddBook with expired idempotency-key failed: %v", err)
	}

	// AI-gated placeholder RPCs enforce AI consent before returning Unimplemented.
	aiCases := []struct {
		name     string
		call     func() error
		wantCode connect.Code
	}{
		{
			name: "blocks unconsented EnqueueNoteTranscription with consent_required",
			call: func() error {
				_, err := h.client.EnqueueNoteTranscription(ctx, authReq(tokenNoConsent, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
					NoteId: uuid.NewV7().String(),
				}))
				return err
			},
			wantCode: connect.CodeFailedPrecondition,
		},
		{
			name: "blocks unconsented GenerateBookReflection with consent_required",
			call: func() error {
				_, err := h.client.GenerateBookReflection(ctx, authReq(tokenNoConsent, &reflectionreadv1.GenerateBookReflectionRequest{
					UserBookId: first.Msg.GetBook().GetId(),
				}))
				return err
			},
			wantCode: connect.CodeFailedPrecondition,
		},
		{
			name: "returns NotFound for consented EnqueueNoteTranscription on unknown note",
			call: func() error {
				_, err := h.client.EnqueueNoteTranscription(ctx, authReq(tokenConsented, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
					NoteId: uuid.NewV7().String(),
				}))
				return err
			},
			wantCode: connect.CodeNotFound,
		},
		{
			name: "returns NotFound for consented GenerateBookReflection on unknown book",
			call: func() error {
				_, err := h.client.GenerateBookReflection(ctx, authReq(tokenConsented, &reflectionreadv1.GenerateBookReflectionRequest{
					UserBookId: uuid.NewV7().String(),
				}))
				return err
			},
			wantCode: connect.CodeNotFound,
		},
	}

	for _, tc := range aiCases {
		t.Run(tc.name, func(t *testing.T) {
			assertConnectCode(t, tc.call(), tc.wantCode)
		})
	}
}

func TestEnqueueNoteTranscriptionGuardsQuotaAndCompensation(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	userID, token := h.createUser(t, true)
	_, tokenB := h.createUser(t, true)

	bookID := uuid.NewV7().String()
	if _, err := h.client.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
		Id:     bookID,
		Title:  "The Staff Engineer's Path",
		Author: "Tanya Reilly",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	})); err != nil {
		t.Fatalf("seed book: %v", err)
	}

	textID := uuid.NewV7().String()
	if _, err := h.client.CreateTextNote(ctx, authReq(token, &reflectionreadv1.CreateTextNoteRequest{
		Id:         textID,
		UserBookId: bookID,
		Content:    "Text notes cannot be transcribed",
	})); err != nil {
		t.Fatalf("seed text note: %v", err)
	}

	initVoice := func(t *testing.T, durationSec int32) (string, string) {
		t.Helper()
		nid := uuid.NewV7().String()
		resp, err := h.client.InitVoiceNote(ctx, authReq(token, &reflectionreadv1.InitVoiceNoteRequest{
			Id:               nid,
			UserBookId:       bookID,
			AudioDurationSec: durationSec,
			AudioSizeBytes:   120000,
			WaveformPeaks:    []float32{0.3, 0.7},
		}))
		if err != nil {
			t.Fatalf("InitVoiceNote: %v", err)
		}
		return nid, resp.Msg.GetUpload().GetObjectKey()
	}

	voiceHappyID, happyKey := initVoice(t, 120)
	voiceMissingID, _ := initVoice(t, 60)
	voiceOversizeID, oversizeKey := initVoice(t, 60)
	voiceZeroID, zeroKey := initVoice(t, 60)

	h.media.mu.Lock()
	h.media.objectSizes[happyKey] = 350000
	h.media.objectSizes[oversizeKey] = library.MaxVoiceSizeBytes + 1
	h.media.objectSizes[zeroKey] = 0
	h.media.mu.Unlock()

	guardCases := []struct {
		name     string
		token    string
		noteID   string
		wantCode connect.Code
	}{
		{
			name:     "rejects non-voice text note",
			token:    token,
			noteID:   textID,
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name:     "rejects missing GCS upload before enqueue",
			token:    token,
			noteID:   voiceMissingID,
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name:     "rejects oversized GCS upload (> 2 MiB) before enqueue",
			token:    token,
			noteID:   voiceOversizeID,
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name:     "rejects zero-byte GCS upload before enqueue",
			token:    token,
			noteID:   voiceZeroID,
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name:     "rejects cross-tenant note with NotFound",
			token:    tokenB,
			noteID:   voiceHappyID,
			wantCode: connect.CodeNotFound,
		},
	}

	for _, tc := range guardCases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := h.client.EnqueueNoteTranscription(ctx, authReq(tc.token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
				NoteId: tc.noteID,
			}))
			assertConnectCode(t, err, tc.wantCode)
		})
	}
	if len(h.enqueuer.calls) != 0 {
		t.Fatalf("expected 0 enqueued tasks after guard rejections, got %d", len(h.enqueuer.calls))
	}

	// Happy path: transitions note to processing, updates audio_size_bytes to real GCS size, and enqueues task.
	idemKey := "idem-transcribe-" + uuid.NewV7().String()
	enqResp, err := h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceHappyID,
	}, idemKey))
	if err != nil {
		t.Fatalf("EnqueueNoteTranscription happy path failed: %v", err)
	}
	enqNote := enqResp.Msg.GetNote()
	if enqNote.GetTranscriptionStatus() != reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_PROCESSING {
		t.Fatalf("status = %v, want PROCESSING", enqNote.GetTranscriptionStatus())
	}
	if enqNote.GetAudioSizeBytes() != 350000 {
		t.Fatalf("audio_size_bytes = %d, want verified GCS size 350000", enqNote.GetAudioSizeBytes())
	}
	if len(h.enqueuer.calls) != 1 || h.enqueuer.calls[0].noteID.String() != voiceHappyID {
		t.Fatalf("enqueued calls = %+v, want 1 call for %s", h.enqueuer.calls, voiceHappyID)
	}
	wantTaskKey := fmt.Sprintf("transcribe:%s:%d", voiceHappyID, enqNote.GetSyncSeq())
	if h.enqueuer.calls[0].idempotencyKey != wantTaskKey {
		t.Fatalf("task idempotency_key = %q, want %q", h.enqueuer.calls[0].idempotencyKey, wantTaskKey)
	}

	// Replay with same idempotency-key or repeat while processing returns cached note without double-enqueuing.
	replayResp, err := h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceHappyID,
	}, idemKey))
	if err != nil || replayResp.Msg.GetNote().GetSyncSeq() != enqNote.GetSyncSeq() {
		t.Fatalf("idempotent replay = %+v, err=%v", replayResp, err)
	}
	if len(h.enqueuer.calls) != 1 {
		t.Fatalf("expected still 1 enqueued task after replay, got %d", len(h.enqueuer.calls))
	}

	// Monthly quota check counts usage_ledger + in-flight processing notes (120s in-flight + 420s ledger = 540s used out of 600s free cap).
	if err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx,
			`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, audio_seconds, created_at)
			 VALUES ($1, $2, $3, 'transcribe', 'gemini-4-hydrogen', 420, $4)`,
			uuid.NewV7().String(), userID.String(), "ledger-quota-"+uuid.NewV7().String(), h.currentNow(),
		)
		return err
	}); err != nil {
		t.Fatalf("seed usage_ledger: %v", err)
	}

	voiceQuotaID, quotaKey := initVoice(t, 120) // 540 + 120 = 660 > 600 free cap
	h.media.mu.Lock()
	h.media.objectSizes[quotaKey] = 200000
	h.media.mu.Unlock()

	_, err = h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceQuotaID,
	}))
	assertConnectCode(t, err, connect.CodeResourceExhausted)

	// Upgrading user to active Pro (300 min cap) allows enqueueing the 120s voice note.
	if err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, "UPDATE entitlements SET tier = 'pro', status = 'active' WHERE user_id = $1", userID.String())
		return err
	}); err != nil {
		t.Fatalf("upgrade entitlement: %v", err)
	}

	// Enqueue failure rolls transcription_status back to pending_upload cleanly.
	h.enqueuer.mu.Lock()
	h.enqueuer.err = errors.New("cloud tasks unavailable")
	h.enqueuer.mu.Unlock()

	_, err = h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceQuotaID,
	}))
	assertConnectCode(t, err, connect.CodeUnavailable)

	var rolledBackStatus string
	if err := db.WithTenantTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, "SELECT transcription_status FROM notes WHERE id = $1", voiceQuotaID).Scan(&rolledBackStatus)
	}); err != nil || rolledBackStatus != "pending_upload" {
		t.Fatalf("status after enqueue failure = %q (err=%v), want pending_upload", rolledBackStatus, err)
	}

	// Clearing the Cloud Tasks failure lets the retry succeed cleanly under Pro tier.
	h.enqueuer.mu.Lock()
	h.enqueuer.err = nil
	h.enqueuer.mu.Unlock()

	proResp, err := h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceQuotaID,
	}))
	if err != nil {
		t.Fatalf("Pro EnqueueNoteTranscription retry failed: %v", err)
	}
	if proResp.Msg.GetNote().GetTranscriptionStatus() != reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_PROCESSING {
		t.Fatalf("pro retry status = %v, want PROCESSING", proResp.Msg.GetNote().GetTranscriptionStatus())
	}

	// Expired Pro entitlement falls back to Free 10-minute monthly cap, while grace_period retains Pro cap.
	voiceGraceID, graceKey := initVoice(t, 120)
	h.media.mu.Lock()
	h.media.objectSizes[graceKey] = 200000
	h.media.mu.Unlock()

	if err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, "UPDATE entitlements SET tier = 'pro', status = 'expired' WHERE user_id = $1", userID.String())
		return err
	}); err != nil {
		t.Fatalf("set expired pro entitlement: %v", err)
	}
	_, err = h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceGraceID,
	}))
	assertConnectCode(t, err, connect.CodeResourceExhausted)

	if err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, "UPDATE entitlements SET tier = 'pro', status = 'grace_period' WHERE user_id = $1", userID.String())
		return err
	}); err != nil {
		t.Fatalf("set grace_period pro entitlement: %v", err)
	}

	// Retrying from a failed voice note clears transcription_error, and reverts back to failed + error if enqueue fails.
	if err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx,
			"UPDATE notes SET transcription_status = 'failed', transcription_error = 'prior timeout' WHERE id = $1",
			voiceGraceID,
		)
		return err
	}); err != nil {
		t.Fatalf("mark note failed: %v", err)
	}

	h.enqueuer.mu.Lock()
	h.enqueuer.err = errors.New("temporary enqueue outage")
	h.enqueuer.mu.Unlock()

	_, err = h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceGraceID,
	}))
	assertConnectCode(t, err, connect.CodeUnavailable)

	var (
		revertedStatus string
		revertedErr    *string
	)
	if err := db.WithTenantTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx,
			"SELECT transcription_status, transcription_error FROM notes WHERE id = $1",
			voiceGraceID,
		).Scan(&revertedStatus, &revertedErr)
	}); err != nil || revertedStatus != "failed" || revertedErr == nil || *revertedErr != "prior timeout" {
		t.Fatalf("reverted failed note = (%q, %v, err=%v), want (failed, 'prior timeout')", revertedStatus, revertedErr, err)
	}

	h.enqueuer.mu.Lock()
	h.enqueuer.err = nil
	h.enqueuer.mu.Unlock()

	retryFailedResp, err := h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
		NoteId: voiceGraceID,
	}))
	if err != nil {
		t.Fatalf("retry from failed status failed: %v", err)
	}
	if retryFailedResp.Msg.GetNote().GetTranscriptionStatus() != reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_PROCESSING || retryFailedResp.Msg.GetNote().TranscriptionError != nil {
		t.Fatalf("retried failed note = %+v, want PROCESSING and nil transcription_error", retryFailedResp.Msg.GetNote())
	}
}

func TestGenerateBookReflectionGuardsWatermarkQuotaAndCircuitBreaker(t *testing.T) {
	t.Run("enforces note presence, watermark dedup, 60s cooldown, monthly Free/Pro quota, compensation, and idempotency", func(t *testing.T) {
		startTime := time.Date(2098, time.April, 10, 12, 0, 0, 0, time.UTC)
		h := newHarnessWithConfig(t, startTime, 0)
		ctx := t.Context()
		userID, token := h.createUser(t, true)

		bookID := uuid.NewV7().String()
		if _, err := h.client.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
			Id:     bookID,
			Title:  "Thinking in Systems",
			Author: "Donella Meadows",
			Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
		})); err != nil {
			t.Fatalf("AddBook: %v", err)
		}

		// Book without notes cannot generate a reflection.
		_, err := h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: bookID,
		}))
		assertConnectCode(t, err, connect.CodeInvalidArgument)
		if h.reflectEnqueuer.count() != 0 {
			t.Fatalf("reflect enqueuer calls = %d, want 0", h.reflectEnqueuer.count())
		}

		// Add a text note and enqueue v1 with an Idempotency-Key.
		note1, err := h.client.CreateTextNote(ctx, authReq(token, &reflectionreadv1.CreateTextNoteRequest{
			Id:         uuid.NewV7().String(),
			UserBookId: bookID,
			Content:    "Stocks and flows explain why delays destabilize systems.",
		}))
		if err != nil {
			t.Fatalf("CreateTextNote 1: %v", err)
		}

		reqV1 := authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{UserBookId: bookID})
		reqV1.Header().Set("Idempotency-Key", "reflect-idem-v1-0001")
		genV1, err := h.client.GenerateBookReflection(ctx, reqV1)
		if err != nil {
			t.Fatalf("GenerateBookReflection v1: %v", err)
		}
		if !genV1.Msg.GetQueued() || genV1.Msg.GetReflection().GetVersion() != 1 ||
			genV1.Msg.GetReflection().GetStatus() != reflectionreadv1.ReflectionStatus_REFLECTION_STATUS_QUEUED {
			t.Fatalf("unexpected v1 response: %+v", genV1.Msg)
		}
		if h.reflectEnqueuer.count() != 1 {
			t.Fatalf("reflect enqueuer calls = %d, want 1", h.reflectEnqueuer.count())
		}

		// Idempotency replay returns cached response without enqueueing again.
		reqV1Replay := authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{UserBookId: bookID})
		reqV1Replay.Header().Set("Idempotency-Key", "reflect-idem-v1-0001")
		replayV1, err := h.client.GenerateBookReflection(ctx, reqV1Replay)
		if err != nil {
			t.Fatalf("GenerateBookReflection v1 replay: %v", err)
		}
		if replayV1.Msg.GetReflection().GetId() != genV1.Msg.GetReflection().GetId() || h.reflectEnqueuer.count() != 1 {
			t.Fatalf("idempotency replay triggered duplicate work: id=%s calls=%d", replayV1.Msg.GetReflection().GetId(), h.reflectEnqueuer.count())
		}

		// Idempotency conflict on different book returns AlreadyExists.
		reqConflict := authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{UserBookId: uuid.NewV7().String()})
		reqConflict.Header().Set("Idempotency-Key", "reflect-idem-v1-0001")
		_, err = h.client.GenerateBookReflection(ctx, reqConflict)
		assertConnectCode(t, err, connect.CodeAlreadyExists)

		// In-flight dedup without idempotency key returns queued=false and skips Cloud Tasks.
		inFlightResp, err := h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: bookID,
		}))
		if err != nil {
			t.Fatalf("GenerateBookReflection in-flight: %v", err)
		}
		if inFlightResp.Msg.GetQueued() || inFlightResp.Msg.GetReflection().GetId() != genV1.Msg.GetReflection().GetId() {
			t.Fatalf("unexpected in-flight response: %+v", inFlightResp.Msg)
		}
		if h.reflectEnqueuer.count() != 1 {
			t.Fatalf("in-flight dedup enqueued extra task: calls=%d", h.reflectEnqueuer.count())
		}

		// Simulate worker finishing v1 with current note watermark and usage_ledger entry.
		refV1ID := genV1.Msg.GetReflection().GetId()
		err = db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx,
				`UPDATE reflections
				 SET status = 'ready',
				     sections = '{"what_stayed":"Leverage points"}'::jsonb,
				     summary_short = 'Systems summary.',
				     source_notes_watermark = $2,
				     generated_at = $3
				 WHERE id = $1`,
				refV1ID, note1.Msg.GetNote().GetSyncSeq(), h.currentNow(),
			); err != nil {
				return err
			}
			_, err := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, $3, 'reflect', 'gemini-4-hydrogen', 500, $4)`,
				uuid.NewV7().String(), userID.String(), "reflect:"+refV1ID, h.currentNow(),
			)
			return err
		})
		if err != nil {
			t.Fatalf("mark v1 ready: %v", err)
		}

		// Watermark dedup: unchanged notes returns cached v1 with queued=false even within 60s cooldown.
		cachedResp, err := h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: bookID,
		}))
		if err != nil {
			t.Fatalf("GenerateBookReflection cached: %v", err)
		}
		if cachedResp.Msg.GetQueued() || cachedResp.Msg.GetReflection().GetId() != refV1ID || cachedResp.Msg.GetReflection().GetStale() {
			t.Fatalf("expected fresh cached v1: %+v", cachedResp.Msg)
		}
		if h.reflectEnqueuer.count() != 1 {
			t.Fatalf("watermark dedup enqueued extra task: calls=%d", h.reflectEnqueuer.count())
		}

		// Add a second note -> reflection becomes stale. Within 60s cooldown -> ResourceExhausted.
		if _, err := h.client.CreateTextNote(ctx, authReq(token, &reflectionreadv1.CreateTextNoteRequest{
			Id:         uuid.NewV7().String(),
			UserBookId: bookID,
			Content:    "Feedback delays create oscillation in teams.",
		})); err != nil {
			t.Fatalf("CreateTextNote 2: %v", err)
		}

		h.advanceNow(30 * time.Second)
		_, err = h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: bookID,
		}))
		assertConnectCode(t, err, connect.CodeResourceExhausted)
		if h.reflectEnqueuer.count() != 1 {
			t.Fatalf("cooldown violation enqueued task: calls=%d", h.reflectEnqueuer.count())
		}

		// Advance past 60s cooldown -> enqueue failure compensates by marking v2 failed.
		h.advanceNow(31 * time.Second)
		h.reflectEnqueuer.err = errors.New("cloud tasks down")
		_, err = h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: bookID,
		}))
		assertConnectCode(t, err, connect.CodeUnavailable)
		h.reflectEnqueuer.err = nil

		// Retry after enqueue failure succeeds and creates v3 (consuming Free slot 2 of 2).
		genV3, err := h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: bookID,
		}))
		if err != nil {
			t.Fatalf("GenerateBookReflection v3 after compensation: %v", err)
		}
		if !genV3.Msg.GetQueued() || genV3.Msg.GetReflection().GetVersion() != 3 {
			t.Fatalf("unexpected v3: %+v", genV3.Msg)
		}
		if h.reflectEnqueuer.count() != 2 {
			t.Fatalf("reflect enqueuer calls = %d, want 2", h.reflectEnqueuer.count())
		}

		// Add a second book with a note after cooldown -> Free monthly limit (2) is reached (1 billed + 1 in-flight queued).
		book2ID := uuid.NewV7().String()
		if _, err := h.client.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
			Id:     book2ID,
			Title:  "Deep Work",
			Author: "Cal Newport",
			Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
		})); err != nil {
			t.Fatalf("AddBook 2: %v", err)
		}
		if _, err := h.client.CreateTextNote(ctx, authReq(token, &reflectionreadv1.CreateTextNoteRequest{
			Id:         uuid.NewV7().String(),
			UserBookId: book2ID,
			Content:    "Deep focus blocks produce better craft.",
		})); err != nil {
			t.Fatalf("CreateTextNote book2: %v", err)
		}

		h.advanceNow(61 * time.Second)
		_, err = h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: book2ID,
		}))
		assertConnectCode(t, err, connect.CodeResourceExhausted)
		if h.reflectEnqueuer.count() != 2 {
			t.Fatalf("monthly free cap breach enqueued task: calls=%d", h.reflectEnqueuer.count())
		}

		// Upgrade user to Pro -> 3rd monthly reflection is now permitted.
		err = db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx, "UPDATE entitlements SET tier = 'pro', status = 'active' WHERE user_id = $1", userID.String())
			return execErr
		})
		if err != nil {
			t.Fatalf("upgrade entitlement to pro: %v", err)
		}

		genBook2, err := h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: book2ID,
		}))
		if err != nil {
			t.Fatalf("GenerateBookReflection book2 as pro: %v", err)
		}
		if !genBook2.Msg.GetQueued() || h.reflectEnqueuer.count() != 3 {
			t.Fatalf("expected pro reflection queued, resp=%+v calls=%d", genBook2.Msg, h.reflectEnqueuer.count())
		}
	})

	t.Run("daily global cost circuit breaker blocks GenerateBookReflection and EnqueueNoteTranscription with Unavailable", func(t *testing.T) {
		breakerDay := time.Date(2098, time.April, 11, 12, 0, 0, 0, time.UTC)
		h := newHarnessWithConfig(t, breakerDay, 50_000)
		ctx := t.Context()

		spenderID, _ := h.createUser(t, true)
		_, token := h.createUser(t, true)

		err := db.WithTenantWriteTx(ctx, h.pool, spenderID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, 'lib-breaker-1', 'reflect', 'gemini-4-hydrogen', 50000, $3)`,
				uuid.NewV7().String(), spenderID.String(), breakerDay,
			)
			return execErr
		})
		if err != nil {
			t.Fatalf("seed daily spend: %v", err)
		}

		bookID := uuid.NewV7().String()
		if _, err := h.client.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
			Id:     bookID,
			Title:  "Staff Engineer",
			Author: "Will Larson",
			Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
		})); err != nil {
			t.Fatalf("AddBook: %v", err)
		}
		if _, err := h.client.CreateTextNote(ctx, authReq(token, &reflectionreadv1.CreateTextNoteRequest{
			Id:         uuid.NewV7().String(),
			UserBookId: bookID,
			Content:    "Strategy documents clarify tradeoffs.",
		})); err != nil {
			t.Fatalf("CreateTextNote: %v", err)
		}

		voiceNoteID := uuid.NewV7().String()
		initVoice, err := h.client.InitVoiceNote(ctx, authReq(token, &reflectionreadv1.InitVoiceNoteRequest{
			Id:               voiceNoteID,
			UserBookId:       bookID,
			AudioDurationSec: 45,
			AudioSizeBytes:   120000,
			WaveformPeaks:    []float32{0.3, 0.7},
		}))
		if err != nil {
			t.Fatalf("InitVoiceNote: %v", err)
		}
		h.media.objectSizes[initVoice.Msg.GetUpload().GetObjectKey()] = 120000

		_, err = h.client.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
			UserBookId: bookID,
		}))
		assertConnectCode(t, err, connect.CodeUnavailable)
		if h.reflectEnqueuer.count() != 0 {
			t.Fatalf("reflect enqueued despite daily circuit breaker: %d", h.reflectEnqueuer.count())
		}

		_, err = h.client.EnqueueNoteTranscription(ctx, authReq(token, &reflectionreadv1.EnqueueNoteTranscriptionRequest{
			NoteId: voiceNoteID,
		}))
		assertConnectCode(t, err, connect.CodeUnavailable)
		if len(h.enqueuer.calls) != 0 {
			t.Fatalf("transcribe enqueued despite daily circuit breaker: %d", len(h.enqueuer.calls))
		}
	})
}

func TestInitVoiceNoteReplayResignsExpiredUploadURL(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	_, token := h.createUser(t, true)

	bookID := uuid.NewV7().String()
	if _, err := h.client.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
		Id:     bookID,
		Title:  "Deep Work",
		Author: "Cal Newport",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	})); err != nil {
		t.Fatalf("seed book: %v", err)
	}

	noteID := uuid.NewV7().String()
	idemKey := uuid.NewV7().String()
	makeReq := func() *connect.Request[reflectionreadv1.InitVoiceNoteRequest] {
		req := authReq(token, &reflectionreadv1.InitVoiceNoteRequest{
			Id:               noteID,
			UserBookId:       bookID,
			AudioDurationSec: 30,
			AudioSizeBytes:   4096,
			WaveformPeaks:    []float32{0.2, 0.8},
		})
		req.Header().Set("Idempotency-Key", idemKey)
		return req
	}

	first, err := h.client.InitVoiceNote(ctx, makeReq())
	if err != nil {
		t.Fatalf("first InitVoiceNote failed: %v", err)
	}
	firstExpiry := first.Msg.GetUpload().GetExpiresAt().AsTime()

	// Advance past the 5-minute V4 Signed PUT URL expiry while staying inside the 24-hour idempotency TTL.
	h.now = h.now.Add(10 * time.Minute)

	replay, err := h.client.InitVoiceNote(ctx, makeReq())
	if err != nil {
		t.Fatalf("replayed InitVoiceNote failed: %v", err)
	}
	if replay.Msg.GetNote().GetSyncSeq() != first.Msg.GetNote().GetSyncSeq() {
		t.Fatalf("replay sync_seq = %d, want %d", replay.Msg.GetNote().GetSyncSeq(), first.Msg.GetNote().GetSyncSeq())
	}
	replayExpiry := replay.Msg.GetUpload().GetExpiresAt().AsTime()
	wantReplayExpiry := h.now.Add(library.DefaultVoiceUploadTTL)
	if !replayExpiry.Equal(wantReplayExpiry) || !replayExpiry.After(firstExpiry) {
		t.Fatalf("replay expires_at = %v, want fresh expiry %v (> %v)", replayExpiry, wantReplayExpiry, firstExpiry)
	}
}
