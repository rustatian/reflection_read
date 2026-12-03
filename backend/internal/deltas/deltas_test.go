package deltas_test

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/me"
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

type fakeMediaStore struct{}

func (fakeMediaStore) SignPutURL(_ context.Context, objectKey, contentType string, maxBytes int64, _ time.Time) (string, map[string]string, error) {
	return "https://storage.googleapis.com/private-bucket/" + objectKey + "?sig=put", map[string]string{
		"Content-Type":                contentType,
		"x-goog-content-length-range": fmt.Sprintf("1,%d", maxBytes),
	}, nil
}

func (fakeMediaStore) SignGetURL(_ context.Context, objectKey string, expiresAt time.Time) (string, error) {
	return fmt.Sprintf("https://storage.googleapis.com/private-bucket/%s?sig=get&exp=%d", objectKey, expiresAt.Unix()), nil
}

type fakeCatalogCoverURLer struct{}

func (fakeCatalogCoverURLer) PublicURL(objectKey string) string {
	return "https://storage.googleapis.com/catalog-bucket/" + objectKey
}

type testHarness struct {
	pool    *pgxpool.Pool
	signer  *auth.TokenSigner
	syncCli reflectionreadv1connect.SyncServiceClient
	libCli  reflectionreadv1connect.LibraryServiceClient
	meCli   reflectionreadv1connect.MeServiceClient
	now     time.Time
}

func newHarness(t *testing.T) *testHarness {
	t.Helper()

	pool := openAppPool(t)
	now := time.Date(2026, 6, 15, 12, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", time.Hour, func() time.Time { return now })
	if err != nil {
		t.Fatalf("new token signer: %v", err)
	}

	mediaStore := fakeMediaStore{}
	meSvc := me.NewService(&me.ServiceConfig{
		Pool: pool,
		Now:  func() time.Time { return now },
	})
	libSvc := library.NewService(&library.ServiceConfig{
		Pool:          pool,
		Media:         mediaStore,
		CatalogCovers: fakeCatalogCoverURLer{},
		Now:           func() time.Time { return now },
	})
	syncSvc := deltas.NewService(&deltas.ServiceConfig{
		Pool:          pool,
		Media:         mediaStore,
		CatalogCovers: fakeCatalogCoverURLer{},
		Now:           func() time.Time { return now },
	})

	h := server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
		library.RegisterConnectRoutes(mux, libSvc, signer, meSvc, nil)
		deltas.RegisterConnectRoutes(mux, syncSvc, signer)
	})
	ts := httptest.NewUnstartedServer(h)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	httpCli := newH2CClient()
	return &testHarness{
		pool:    pool,
		signer:  signer,
		syncCli: reflectionreadv1connect.NewSyncServiceClient(httpCli, ts.URL, connect.WithGRPC()),
		libCli:  reflectionreadv1connect.NewLibraryServiceClient(httpCli, ts.URL, connect.WithGRPC()),
		meCli:   reflectionreadv1connect.NewMeServiceClient(httpCli, ts.URL, connect.WithGRPC()),
		now:     now,
	}
}

func (h *testHarness) createUser(t *testing.T, withAvatar bool) (uuid.UUID, string) {
	t.Helper()

	uid := uuid.NewV7()
	err := db.WithTenantTx(t.Context(), h.pool, uid, func(tx pgx.Tx) error {
		var avatarKey *string
		if withAvatar {
			avatarKey = new("users/" + uid.String() + "/avatars/" + uuid.NewV7().String() + ".jpg")
		}
		if _, err := tx.Exec(t.Context(),
			"INSERT INTO users (id, display_name, avatar_gcs_key) VALUES ($1, 'Sync User', $2)",
			uid.String(), avatarKey,
		); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(), "INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'pro', 'active')", uid.String())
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
		t.Fatalf("issue token: %v", err)
	}
	return uid, token
}

func authReq[T any](token string, msg *T) *connect.Request[T] {
	req := connect.NewRequest(msg)
	if token != "" {
		req.Header().Set("Authorization", "Bearer "+token)
	}
	return req
}

func TestPullDeltaCreatesUpdatesTombstonesPaginationAndIsolation(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	userA, tokenA := h.createUser(t, true)
	_, tokenB := h.createUser(t, false)

	// Tenant B writes a book that must never appear in Tenant A's sync stream.
	if _, err := h.libCli.AddBook(ctx, authReq(tokenB, &reflectionreadv1.AddBookRequest{
		Id:     uuid.NewV7().String(),
		Title:  "Tenant B Secret Book",
		Author: "Secret",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	})); err != nil {
		t.Fatalf("seed tenant B book: %v", err)
	}

	// Tenant A creates entities across all 6 synced tables: book, skill, note, reflection, action, insight_snapshot.
	bookID := uuid.NewV7().String()
	if _, err := h.libCli.AddBook(ctx, authReq(tokenA, &reflectionreadv1.AddBookRequest{
		Id:     bookID,
		Title:  "Clean Architecture",
		Author: "Robert C. Martin",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
		Skills: []string{"Architecture"},
	})); err != nil {
		t.Fatalf("AddBook failed: %v", err)
	}

	noteID := uuid.NewV7().String()
	noteResp, err := h.libCli.CreateTextNote(ctx, authReq(tokenA, &reflectionreadv1.CreateTextNoteRequest{
		Id:         noteID,
		UserBookId: bookID,
		Content:    "Depend toward stable policies.",
	}))
	if err != nil {
		t.Fatalf("CreateTextNote failed: %v", err)
	}

	refID := uuid.NewV7().String()
	snapID := uuid.NewV7().String()
	if err := db.WithTenantWriteTx(ctx, h.pool, userA, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx,
			`INSERT INTO reflections (id, user_id, user_book_id, version, status, summary_short, source_notes_watermark, generated_at)
			 VALUES ($1, $2, $3, 1, 'ready', 'Architecture summary', $4, $5)`,
			refID, userA.String(), bookID, noteResp.Msg.GetNote().GetSyncSeq(), h.now,
		); err != nil {
			return err
		}
		_, err := tx.Exec(ctx,
			`INSERT INTO insight_snapshots (id, user_id, period, status, key_insight, generated_at)
			 VALUES ($1, $2, 'all', 'ready', 'Strong architecture focus.', $3)`,
			snapID, userA.String(), h.now,
		)
		return err
	}); err != nil {
		t.Fatalf("seed reflection & snapshot: %v", err)
	}

	actID := uuid.NewV7().String()
	if _, err := h.libCli.CreateBookAction(ctx, authReq(tokenA, &reflectionreadv1.CreateBookActionRequest{
		Id:           actID,
		UserBookId:   bookID,
		ReflectionId: new(refID),
		Text:         "Isolate domain core from HTTP handlers",
	})); err != nil {
		t.Fatalf("CreateBookAction failed: %v", err)
	}

	// Pull all 6 entities across paginated cursor calls with limit = 2.
	var (
		cursor      int64
		pages       int
		seenBooks   = map[string]*reflectionreadv1.UserBook{}
		seenSkills  = map[string]*reflectionreadv1.UserSkill{}
		seenNotes   = map[string]*reflectionreadv1.Note{}
		seenRefs    = map[string]*reflectionreadv1.Reflection{}
		seenActions = map[string]*reflectionreadv1.ReflectionAction{}
		seenSnaps   = map[string]*reflectionreadv1.InsightSnapshot{}
		lastProfile *reflectionreadv1.UserProfile
		lastEntitle *reflectionreadv1.EntitlementSummary
	)

	for {
		resp, err := h.syncCli.PullDelta(ctx, authReq(tokenA, &reflectionreadv1.PullDeltaRequest{
			Cursor: cursor,
			Limit:  2,
		}))
		if err != nil {
			t.Fatalf("PullDelta page %d failed: %v", pages, err)
		}
		pages++
		msg := resp.Msg
		if msg.GetNextCursor() <= cursor {
			t.Fatalf("next_cursor = %d, want > %d", msg.GetNextCursor(), cursor)
		}
		if !msg.GetServerTime().AsTime().Equal(h.now) {
			t.Fatalf("server_time = %v, want %v", msg.GetServerTime().AsTime(), h.now)
		}
		lastProfile = msg.GetProfile()
		lastEntitle = msg.GetEntitlement()

		for _, b := range msg.GetBooks() {
			seenBooks[b.GetId()] = b
		}
		for _, s := range msg.GetSkills() {
			seenSkills[s.GetId()] = s
		}
		for _, n := range msg.GetNotes() {
			seenNotes[n.GetId()] = n
		}
		for _, r := range msg.GetReflections() {
			seenRefs[r.GetId()] = r
		}
		for _, a := range msg.GetActions() {
			seenActions[a.GetId()] = a
		}
		for _, sn := range msg.GetInsightSnapshots() {
			seenSnaps[sn.GetId()] = sn
		}

		cursor = msg.GetNextCursor()
		if !msg.GetHasMore() {
			break
		}
	}

	if pages != 3 {
		t.Fatalf("pages = %d, want 3 for 6 entities at limit 2", pages)
	}
	if len(seenBooks) != 1 || seenBooks[bookID] == nil {
		t.Fatalf("seenBooks = %+v, want only %s", seenBooks, bookID)
	}
	if len(seenSkills) != 1 || len(seenNotes) != 1 || len(seenRefs) != 1 || len(seenActions) != 1 || len(seenSnaps) != 1 {
		t.Fatalf("entity counts = skills:%d notes:%d refs:%d actions:%d snaps:%d, want all 1",
			len(seenSkills), len(seenNotes), len(seenRefs), len(seenActions), len(seenSnaps))
	}
	if seenRefs[refID].GetStale() {
		t.Fatal("reflection should not be stale before note edits")
	}
	if lastProfile == nil || !strings.Contains(lastProfile.GetAvatarUrl(), "sig=get") {
		t.Fatalf("profile = %+v, want signed avatar_url", lastProfile)
	}
	if lastEntitle == nil || lastEntitle.GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO {
		t.Fatalf("entitlement = %+v, want PRO", lastEntitle)
	}

	// Pulling again with current cursor returns empty delta and unchanged next_cursor.
	idle, err := h.syncCli.PullDelta(ctx, authReq(tokenA, &reflectionreadv1.PullDeltaRequest{Cursor: cursor}))
	if err != nil {
		t.Fatalf("idle PullDelta failed: %v", err)
	}
	if idle.Msg.GetNextCursor() != cursor || idle.Msg.GetHasMore() || len(idle.Msg.GetBooks()) != 0 {
		t.Fatalf("idle PullDelta = %+v, want empty at cursor %d", idle.Msg, cursor)
	}

	// Update book and soft-delete note; incremental PullDelta delivers both the update and the tombstone.
	if _, err := h.libCli.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
		Id:          bookID,
		CurrentPage: new(int32(42)),
		UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"current_page"}},
	})); err != nil {
		t.Fatalf("UpdateBook failed: %v", err)
	}
	if _, err := h.libCli.DeleteNote(ctx, authReq(tokenA, &reflectionreadv1.DeleteNoteRequest{Id: noteID})); err != nil {
		t.Fatalf("DeleteNote failed: %v", err)
	}

	inc, err := h.syncCli.PullDelta(ctx, authReq(tokenA, &reflectionreadv1.PullDeltaRequest{Cursor: cursor}))
	if err != nil {
		t.Fatalf("incremental PullDelta failed: %v", err)
	}
	if len(inc.Msg.GetBooks()) != 1 || inc.Msg.GetBooks()[0].GetCurrentPage() != 42 {
		t.Fatalf("incremental books = %+v, want updated current_page 42", inc.Msg.GetBooks())
	}
	if len(inc.Msg.GetNotes()) != 1 || inc.Msg.GetNotes()[0].GetId() != noteID || inc.Msg.GetNotes()[0].GetDeletedAt() == nil {
		t.Fatalf("incremental notes = %+v, want soft-deleted tombstone for %s", inc.Msg.GetNotes(), noteID)
	}
	cursor = inc.Msg.GetNextCursor()

	// Replacing book skills via UpdateBook and updating focus_skills via MeService both advance sync_seq cleanly.
	if _, err := h.libCli.UpdateBook(ctx, authReq(tokenA, &reflectionreadv1.UpdateBookRequest{
		Id:         bookID,
		Skills:     []string{"Systems Design"},
		UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"skills"}},
	})); err != nil {
		t.Fatalf("UpdateBook skills failed: %v", err)
	}
	if _, err := h.meCli.UpdateMe(ctx, authReq(tokenA, &reflectionreadv1.UpdateMeRequest{
		FocusSkills: []string{"Product Strategy"},
		UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"focus_skills"}},
	})); err != nil {
		t.Fatalf("UpdateMe focus_skills failed: %v", err)
	}

	skillDelta, err := h.syncCli.PullDelta(ctx, authReq(tokenA, &reflectionreadv1.PullDeltaRequest{Cursor: cursor}))
	if err != nil {
		t.Fatalf("PullDelta after skill updates failed: %v", err)
	}
	if len(skillDelta.Msg.GetBooks()) != 1 || len(skillDelta.Msg.GetBooks()[0].GetSkills()) != 1 || skillDelta.Msg.GetBooks()[0].GetSkills()[0].GetName() != "Systems Design" {
		t.Fatalf("skill delta books = %+v, want [Systems Design]", skillDelta.Msg.GetBooks())
	}
	if len(skillDelta.Msg.GetSkills()) != 2 {
		t.Fatalf("skill delta skills = %d, want 2 (Systems Design + Product Strategy)", len(skillDelta.Msg.GetSkills()))
	}
	cursor = skillDelta.Msg.GetNextCursor()

	// Soft-deleting the book delivers book, reflection, and action tombstones with nil CoverUrl.
	if _, err := h.libCli.DeleteBook(ctx, authReq(tokenA, &reflectionreadv1.DeleteBookRequest{Id: bookID})); err != nil {
		t.Fatalf("DeleteBook failed: %v", err)
	}
	tombDelta, err := h.syncCli.PullDelta(ctx, authReq(tokenA, &reflectionreadv1.PullDeltaRequest{Cursor: cursor}))
	if err != nil {
		t.Fatalf("PullDelta after DeleteBook failed: %v", err)
	}
	if len(tombDelta.Msg.GetBooks()) != 1 || tombDelta.Msg.GetBooks()[0].GetDeletedAt() == nil || tombDelta.Msg.GetBooks()[0].CoverUrl != nil {
		t.Fatalf("book tombstone = %+v, want deleted_at set and nil CoverUrl", tombDelta.Msg.GetBooks())
	}
	if len(tombDelta.Msg.GetReflections()) != 1 || tombDelta.Msg.GetReflections()[0].GetDeletedAt() == nil {
		t.Fatalf("reflection tombstone = %+v, want deleted_at set", tombDelta.Msg.GetReflections())
	}
	if len(tombDelta.Msg.GetActions()) != 1 || tombDelta.Msg.GetActions()[0].GetDeletedAt() == nil {
		t.Fatalf("action tombstone = %+v, want deleted_at set", tombDelta.Msg.GetActions())
	}
}

func TestPullDeltaDoesNotMissConcurrentWrites(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	_, token := h.createUser(t, false)

	// Seed one parent book for concurrent note and action writes.
	parentBookID := uuid.NewV7().String()
	if _, err := h.libCli.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
		Id:     parentBookID,
		Title:  "Concurrent Parent",
		Author: "Author",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	})); err != nil {
		t.Fatalf("seed parent book: %v", err)
	}

	const (
		writerCount = 6
		itemsEach   = 5
	)

	var (
		expectedBooks   = sync.Map{}
		expectedNotes   = sync.Map{}
		expectedDeleted = sync.Map{}
		writeErrMu      sync.Mutex
		writeErrs       []error
		writersDone     = make(chan struct{})
		wg              sync.WaitGroup
	)
	expectedBooks.Store(parentBookID, struct{}{})

	recordErr := func(err error) {
		writeErrMu.Lock()
		defer writeErrMu.Unlock()
		writeErrs = append(writeErrs, err)
	}

	for w := range writerCount {
		wg.Go(func() {
			for i := range itemsEach {
				bID := uuid.NewV7().String()
				if _, err := h.libCli.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
					Id:     bID,
					Title:  fmt.Sprintf("Concurrent Book %d-%d", w, i),
					Author: "Writer",
					Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
				})); err != nil {
					recordErr(fmt.Errorf("AddBook %d-%d: %w", w, i, err))
					return
				}
				expectedBooks.Store(bID, struct{}{})

				nID := uuid.NewV7().String()
				if _, err := h.libCli.CreateTextNote(ctx, authReq(token, &reflectionreadv1.CreateTextNoteRequest{
					Id:         nID,
					UserBookId: parentBookID,
					Content:    fmt.Sprintf("Concurrent Note %d-%d", w, i),
				})); err != nil {
					recordErr(fmt.Errorf("CreateTextNote %d-%d: %w", w, i, err))
					return
				}
				expectedNotes.Store(nID, struct{}{})

				if i%2 == 0 {
					if _, err := h.libCli.DeleteNote(ctx, authReq(token, &reflectionreadv1.DeleteNoteRequest{Id: nID})); err != nil {
						recordErr(fmt.Errorf("DeleteNote %d-%d: %w", w, i, err))
						return
					}
					expectedDeleted.Store(nID, struct{}{})
				}
			}
		})
	}

	go func() {
		wg.Wait()
		close(writersDone)
	}()

	// Continuously drain PullDelta with small page size while writers are concurrently mutating the tenant.
	var (
		cursor      int64
		syncedBooks = map[string]struct{}{}
		syncedNotes = map[string]*reflectionreadv1.Note{}
	)

	drainOnce := func() bool {
		resp, err := h.syncCli.PullDelta(ctx, authReq(token, &reflectionreadv1.PullDeltaRequest{
			Cursor: cursor,
			Limit:  3,
		}))
		if err != nil {
			t.Fatalf("concurrent PullDelta failed: %v", err)
		}
		msg := resp.Msg
		if msg.GetNextCursor() < cursor {
			t.Fatalf("cursor moved backward: %d < %d", msg.GetNextCursor(), cursor)
		}
		for _, b := range msg.GetBooks() {
			syncedBooks[b.GetId()] = struct{}{}
		}
		for _, n := range msg.GetNotes() {
			syncedNotes[n.GetId()] = n
		}
		cursor = msg.GetNextCursor()
		return msg.GetHasMore()
	}

	for {
		select {
		case <-writersDone:
			goto finalDrain
		default:
			drainOnce()
		}
	}

finalDrain:
	// Drain all remaining pages until has_more is false.
	for drainOnce() {
	}

	if len(writeErrs) > 0 {
		t.Fatalf("concurrent writers failed: %v", writeErrs)
	}

	expectedBooks.Range(func(k, _ any) bool {
		id := k.(string)
		if _, ok := syncedBooks[id]; !ok {
			t.Errorf("missed book %s during concurrent PullDelta", id)
		}
		return true
	})
	expectedNotes.Range(func(k, _ any) bool {
		id := k.(string)
		if _, ok := syncedNotes[id]; !ok {
			t.Errorf("missed note %s during concurrent PullDelta", id)
		}
		return true
	})
	expectedDeleted.Range(func(k, _ any) bool {
		id := k.(string)
		n, ok := syncedNotes[id]
		if !ok || n.GetDeletedAt() == nil {
			t.Errorf("missed tombstone deleted_at for note %s during concurrent PullDelta", id)
		}
		return true
	})
}

func TestPullDeltaValidation(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	_, token := h.createUser(t, false)

	tests := []struct {
		name     string
		call     func() error
		wantCode connect.Code
	}{
		{
			name: "rejects unauthenticated PullDelta",
			call: func() error {
				_, err := h.syncCli.PullDelta(ctx, authReq("", &reflectionreadv1.PullDeltaRequest{}))
				return err
			},
			wantCode: connect.CodeUnauthenticated,
		},
		{
			name: "rejects negative cursor",
			call: func() error {
				_, err := h.syncCli.PullDelta(ctx, authReq(token, &reflectionreadv1.PullDeltaRequest{Cursor: -1}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects negative limit",
			call: func() error {
				_, err := h.syncCli.PullDelta(ctx, authReq(token, &reflectionreadv1.PullDeltaRequest{Limit: -5}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects limit above 500",
			call: func() error {
				_, err := h.syncCli.PullDelta(ctx, authReq(token, &reflectionreadv1.PullDeltaRequest{Limit: 501}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			err := tc.call()
			if err == nil {
				t.Fatalf("expected error %v, got nil", tc.wantCode)
			}
			if got := connect.CodeOf(err); got != tc.wantCode {
				t.Fatalf("code = %v, want %v (err: %v)", got, tc.wantCode, err)
			}
		})
	}
}
