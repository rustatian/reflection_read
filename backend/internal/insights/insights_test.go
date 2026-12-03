package insights_test

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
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
	"github.com/rustatian/reflection_read/backend/internal/insights"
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

type fakeMediaSigner struct{}

func (fakeMediaSigner) SignGetURL(_ context.Context, objectKey string, expiresAt time.Time) (string, error) {
	return fmt.Sprintf("https://storage.googleapis.com/private-bucket/%s?sig=get&exp=%d", objectKey, expiresAt.Unix()), nil
}

type fakeCatalogCoverURLer struct{}

func (fakeCatalogCoverURLer) PublicURL(objectKey string) string {
	return "https://storage.googleapis.com/catalog-bucket/" + objectKey
}

type enqueuedInsight struct {
	userID         uuid.UUID
	snapshotID     uuid.UUID
	period         string
	idempotencyKey string
}

type fakeInsightEnqueuer struct {
	mu    sync.Mutex
	calls []enqueuedInsight
	err   error
}

func (f *fakeInsightEnqueuer) EnqueueInsight(_ context.Context, userID, snapshotID uuid.UUID, period, idempotencyKey string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	f.calls = append(f.calls, enqueuedInsight{
		userID:         userID,
		snapshotID:     snapshotID,
		period:         period,
		idempotencyKey: idempotencyKey,
	})
	return nil
}

func (f *fakeInsightEnqueuer) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

type testHarness struct {
	pool     *pgxpool.Pool
	enqueuer *fakeInsightEnqueuer
	signer   *auth.TokenSigner
	client   reflectionreadv1connect.InsightServiceClient
	nowMu    sync.RWMutex
	now      time.Time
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
		pool:     pool,
		enqueuer: new(fakeInsightEnqueuer),
		now:      initialNow,
	}

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", time.Hour, h.currentNow)
	if err != nil {
		t.Fatalf("new token signer: %v", err)
	}
	h.signer = signer

	meSvc := me.NewService(&me.ServiceConfig{
		Pool: pool,
		Now:  h.currentNow,
	})
	insightSvc := insights.NewService(&insights.ServiceConfig{
		Pool:                   pool,
		Media:                  fakeMediaSigner{},
		CatalogCovers:          fakeCatalogCoverURLer{},
		InsightEnqueuer:        h.enqueuer,
		DailyAICostLimitMicros: dailyLimitMicros,
		Now:                    h.currentNow,
	})

	handler := server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		insights.RegisterConnectRoutes(mux, insightSvc, signer, meSvc, nil)
	})
	ts := httptest.NewUnstartedServer(handler)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	h.client = reflectionreadv1connect.NewInsightServiceClient(newH2CClient(), ts.URL, connect.WithGRPC())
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
			"INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Insights Reader', $2)",
			uid.String(), consentAt,
		); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(), "INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'free', 'active')", uid.String())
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

func TestGetInsightsTotalsThemesTimelineAndSnapshot(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	userID, token := h.createUser(t, false)
	otherID, _ := h.createUser(t, false)

	// Seed a shared catalog cover for one book.
	catalogID := uuid.NewV7()
	if _, err := h.pool.Exec(ctx,
		"INSERT INTO books_catalog (id, title, author, cover_gcs_key) VALUES ($1, 'Catalog Book', 'Author', $2)",
		catalogID.String(), "covers/"+catalogID.String()+".jpg",
	); err != nil {
		t.Fatalf("seed catalog book: %v", err)
	}
	t.Cleanup(func() {
		cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, _ = h.pool.Exec(cleanCtx, "DELETE FROM books_catalog WHERE id = $1", catalogID.String())
	})

	// Seed tenant books across 2025, early 2026 (outside 3m), and recent 2026 (inside 3m),
	// plus a case-insensitive soft-deleted/recreated skill pair ("leadership" deleted + "Leadership" active).
	var (
		b2026RecentID  = uuid.NewV7()
		b2026EarlyID   = uuid.NewV7()
		b2026ReadingID = uuid.NewV7()
		b2026BacklogID = uuid.NewV7()
		b2026DeletedID = uuid.NewV7()
		b2025ReadID    = uuid.NewV7()

		skillOldLeadID = uuid.NewV7()
		skillNewLeadID = uuid.NewV7()
		skillDesignID  = uuid.NewV7()
		skillSystemsID = uuid.NewV7()
		snapYearID     = uuid.NewV7()
		customCoverKey = "users/" + userID.String() + "/covers/" + uuid.NewV7().String() + ".jpg"
	)

	err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		// Soft-deleted "leadership" + active "Leadership" must collapse into one case-insensitive theme.
		if _, err := tx.Exec(ctx,
			"INSERT INTO user_skills (id, user_id, name, deleted_at) VALUES ($1, $2, 'leadership', $3)",
			skillOldLeadID.String(), userID.String(), h.now.Add(-90*24*time.Hour),
		); err != nil {
			return err
		}
		for _, s := range []struct {
			id   uuid.UUID
			name string
		}{
			{skillNewLeadID, "Leadership"},
			{skillDesignID, "Design"},
			{skillSystemsID, "Systems"},
		} {
			if _, err := tx.Exec(ctx,
				"INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, $3)",
				s.id.String(), userID.String(), s.name,
			); err != nil {
				return err
			}
		}

		// Books:
		// 1. Recent 2026 read (May 10, 2026): 300 pages, custom cover, skills: Leadership + Design.
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_books (id, user_id, title, author, page_count, current_page, status, custom_cover_gcs_key, finished_at)
			 VALUES ($1, $2, 'Recent Read', 'Author A', 300, 300, 'read', $3, $4)`,
			b2026RecentID.String(), userID.String(), customCoverKey, time.Date(2026, 5, 10, 10, 0, 0, 0, time.UTC),
		); err != nil {
			return err
		}
		// 2. Early 2026 read (Jan 20, 2026, outside 3m window): page_count NULL, current_page 200, catalog cover, skill: old soft-deleted "leadership".
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_books (id, user_id, catalog_book_id, title, author, page_count, current_page, status, finished_at)
			 VALUES ($1, $2, $3, 'Early 2026 Read', 'Author B', NULL, 200, 'read', $4)`,
			b2026EarlyID.String(), userID.String(), catalogID.String(), time.Date(2026, 1, 20, 10, 0, 0, 0, time.UTC),
		); err != nil {
			return err
		}
		// 3. Currently reading in 2026 (April 2026): 400 pages, skill: Systems. Must NOT count in totals.books/pages, SHOULD appear in timeline & themes.
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_books (id, user_id, title, author, page_count, current_page, status, started_at)
			 VALUES ($1, $2, 'Active Reading', 'Author C', 400, 120, 'reading', $3)`,
			b2026ReadingID.String(), userID.String(), time.Date(2026, 4, 5, 10, 0, 0, 0, time.UTC),
		); err != nil {
			return err
		}
		// 4. Want to read (excluded from totals, themes, and timeline).
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_books (id, user_id, title, author, page_count, status)
			 VALUES ($1, $2, 'Backlog Book', 'Author D', 500, 'want_to_read')`,
			b2026BacklogID.String(), userID.String(),
		); err != nil {
			return err
		}
		// 5. Soft-deleted read book (excluded from everything).
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_books (id, user_id, title, author, page_count, status, finished_at, deleted_at)
			 VALUES ($1, $2, 'Deleted Book', 'Author E', 999, 'read', $3, $4)`,
			b2026DeletedID.String(), userID.String(), time.Date(2026, 5, 1, 0, 0, 0, 0, time.UTC), h.now,
		); err != nil {
			return err
		}
		// 6. 2025 finished book: 150 pages, skill: Leadership.
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_books (id, user_id, title, author, page_count, status, finished_at)
			 VALUES ($1, $2, '2025 Book', 'Author F', 150, 'read', $3)`,
			b2025ReadID.String(), userID.String(), time.Date(2025, 11, 15, 0, 0, 0, 0, time.UTC),
		); err != nil {
			return err
		}

		// Link skills to books.
		links := []struct{ book, skill uuid.UUID }{
			{b2026RecentID, skillNewLeadID},
			{b2026RecentID, skillDesignID},
			{b2026EarlyID, skillOldLeadID},
			{b2026ReadingID, skillSystemsID},
			{b2026BacklogID, skillDesignID},
			{b2026DeletedID, skillSystemsID},
			{b2025ReadID, skillNewLeadID},
		}
		for _, l := range links {
			if _, err := tx.Exec(ctx,
				"INSERT INTO user_book_skills (user_id, user_book_id, user_skill_id) VALUES ($1, $2, $3)",
				userID.String(), l.book.String(), l.skill.String(),
			); err != nil {
				return err
			}
		}

		// Actions:
		// 1 completed in May 2026 (in 3m, 2026, all).
		// 1 completed in Feb 2026 (outside 3m, in 2026, all).
		// 1 incomplete (never counted).
		// 1 soft-deleted completed (never counted).
		// 1 completed on soft-deleted book (never counted).
		// 1 completed in Dec 2025 (in 2025, all).
		actions := []struct {
			bookID      uuid.UUID
			completed   bool
			completedAt *time.Time
			deletedAt   *time.Time
		}{
			{b2026RecentID, true, new(time.Date(2026, 5, 12, 0, 0, 0, 0, time.UTC)), nil},
			{b2026EarlyID, true, new(time.Date(2026, 2, 1, 0, 0, 0, 0, time.UTC)), nil},
			{b2026RecentID, false, nil, nil},
			{b2026RecentID, true, new(time.Date(2026, 5, 13, 0, 0, 0, 0, time.UTC)), new(h.now)},
			{b2026DeletedID, true, new(time.Date(2026, 5, 2, 0, 0, 0, 0, time.UTC)), nil},
			{b2025ReadID, true, new(time.Date(2025, 12, 1, 0, 0, 0, 0, time.UTC)), nil},
		}
		for i, a := range actions {
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (id, user_id, user_book_id, text, is_completed, completed_at, deleted_at)
				 VALUES ($1, $2, $3, $4, $5, $6, $7)`,
				uuid.NewV7().String(), userID.String(), a.bookID.String(), fmt.Sprintf("Action %d", i), a.completed, a.completedAt, a.deletedAt,
			); err != nil {
				return err
			}
		}

		// Cached insight snapshot for 'year'.
		_, err := tx.Exec(ctx,
			`INSERT INTO insight_snapshots (id, user_id, period, status, key_insight, generated_at)
			 VALUES ($1, $2, 'year', 'ready', 'Your focus is leadership and systems.', $3)`,
			snapYearID.String(), userID.String(), h.now,
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed insights fixture: %v", err)
	}

	// Seed a second tenant to confirm RLS prevents leakage into User A's insights.
	if err := db.WithTenantWriteTx(ctx, h.pool, otherID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx,
			`INSERT INTO user_books (id, user_id, title, author, page_count, status, finished_at)
			 VALUES ($1, $2, 'Other Tenant Book', 'Other', 1000, 'read', $3)`,
			uuid.NewV7().String(), otherID.String(), time.Date(2026, 5, 15, 0, 0, 0, 0, time.UTC),
		)
		return err
	}); err != nil {
		t.Fatalf("seed other tenant book: %v", err)
	}

	// Verify period calculations across 3m, year (2026), year (2025), and all.
	periodCases := []struct {
		name           string
		period         reflectionreadv1.InsightsPeriod
		year           *int32
		wantPeriod     reflectionreadv1.InsightsPeriod
		wantYear       int32
		wantBooks      int32
		wantPages      int32
		wantActions    int32
		wantThemes     map[string]struct{ pct, count int32 }
		wantTimeline   int
		wantSnapshotID string
	}{
		{
			name:        "default period (year 2026) merges case-insensitive skills and sums percentages to 100",
			period:      reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_UNSPECIFIED,
			wantPeriod:  reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
			wantYear:    2026,
			wantBooks:   2,
			wantPages:   500, // 300 + 200
			wantActions: 2,
			// 2026 read + reading skill counts: Leadership=2 (b2026Recent + b2026Early), Design=1 (b2026Recent), Systems=1 (b2026Reading). Total=4 -> 50%, 25%, 25%.
			wantThemes: map[string]struct{ pct, count int32 }{
				"Leadership": {50, 2},
				"Design":     {25, 1},
				"Systems":    {25, 1},
			},
			wantTimeline:   3, // b2026Recent (May), b2026Reading (Apr), b2026Early (Jan)
			wantSnapshotID: snapYearID.String(),
		},
		{
			name:        "three-month rolling window (2026-03-15 to 2026-06-15)",
			period:      reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_THREE_MONTHS,
			wantPeriod:  reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_THREE_MONTHS,
			wantYear:    2026,
			wantBooks:   1,
			wantPages:   300,
			wantActions: 1,
			// 3m read + reading: Leadership=1, Design=1, Systems=1 -> 3 equal themes -> 34/33/33 summing to 100 (tie-break alphabetical: Design=34, Leadership=33, Systems=33).
			wantThemes: map[string]struct{ pct, count int32 }{
				"Design":     {34, 1},
				"Leadership": {33, 1},
				"Systems":    {33, 1},
			},
			wantTimeline:   3,
			wantSnapshotID: "",
		},
		{
			name:        "explicit previous year (2025)",
			period:      reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
			year:        new(int32(2025)),
			wantPeriod:  reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
			wantYear:    2025,
			wantBooks:   1,
			wantPages:   150,
			wantActions: 1,
			wantThemes: map[string]struct{ pct, count int32 }{
				"Leadership": {100, 1},
			},
			wantTimeline:   1,
			wantSnapshotID: snapYearID.String(),
		},
		{
			name:        "all time aggregates 2025 and 2026",
			period:      reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_ALL,
			wantPeriod:  reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_ALL,
			wantYear:    2026,
			wantBooks:   3,
			wantPages:   650,
			wantActions: 3,
			// All time read + reading: Leadership=3 (60%), Design=1 (20%), Systems=1 (20%).
			wantThemes: map[string]struct{ pct, count int32 }{
				"Leadership": {60, 3},
				"Design":     {20, 1},
				"Systems":    {20, 1},
			},
			wantTimeline:   3,
			wantSnapshotID: "",
		},
	}

	for _, tc := range periodCases {
		t.Run(tc.name, func(t *testing.T) {
			resp, err := h.client.GetInsights(ctx, authReq(token, &reflectionreadv1.GetInsightsRequest{
				Period: tc.period,
				Year:   tc.year,
			}))
			if err != nil {
				t.Fatalf("GetInsights failed: %v", err)
			}
			msg := resp.Msg
			if msg.GetPeriod() != tc.wantPeriod || msg.GetYear() != tc.wantYear {
				t.Fatalf("period/year = (%v, %d), want (%v, %d)", msg.GetPeriod(), msg.GetYear(), tc.wantPeriod, tc.wantYear)
			}
			tot := msg.GetTotals()
			if tot.GetBooks() != tc.wantBooks || tot.GetPages() != tc.wantPages || tot.GetActionsCompleted() != tc.wantActions {
				t.Fatalf("totals = %+v, want {books:%d pages:%d actions:%d}", tot, tc.wantBooks, tc.wantPages, tc.wantActions)
			}

			var pctSum int32
			gotThemes := make(map[string]struct{ pct, count int32 }, len(msg.GetThemes()))
			for _, th := range msg.GetThemes() {
				pctSum += th.GetPercentage()
				gotThemes[th.GetName()] = struct{ pct, count int32 }{th.GetPercentage(), th.GetBookCount()}
				if th.GetName() == "Leadership" && th.GetSkillId() != skillNewLeadID.String() {
					t.Fatalf("Leadership theme skill_id = %q, want active skill %q", th.GetSkillId(), skillNewLeadID.String())
				}
			}
			if len(tc.wantThemes) > 0 && pctSum != 100 {
				t.Fatalf("theme percentage sum = %d, want 100 (themes=%+v)", pctSum, msg.GetThemes())
			}
			if len(gotThemes) != len(tc.wantThemes) {
				t.Fatalf("themes = %+v, want %+v", gotThemes, tc.wantThemes)
			}
			for name, want := range tc.wantThemes {
				if gotThemes[name] != want {
					t.Fatalf("theme %q = %+v, want %+v", name, gotThemes[name], want)
				}
			}

			if len(msg.GetTimeline()) != tc.wantTimeline {
				t.Fatalf("timeline len = %d, want %d", len(msg.GetTimeline()), tc.wantTimeline)
			}
			if tc.wantYear == 2026 {
				// Verify timeline ordering (May -> Apr -> Jan) and cover URL precedence.
				tl := msg.GetTimeline()
				if tl[0].GetMonth() != 5 || !strings.Contains(tl[0].GetCoverUrl(), customCoverKey) {
					t.Fatalf("timeline[0] = %+v, want May with custom signed cover", tl[0])
				}
				if !slices.Contains(tl[0].GetSkills(), "Leadership") || !slices.Contains(tl[0].GetSkills(), "Design") {
					t.Fatalf("timeline[0].skills = %v, want Leadership & Design", tl[0].GetSkills())
				}
				if tl[1].GetMonth() != 4 || tl[1].GetStatus() != reflectionreadv1.ReadingStatus_READING_STATUS_READING || tl[1].GetFinishedAt() != nil {
					t.Fatalf("timeline[1] = %+v, want Apr READING with nil finished_at", tl[1])
				}
				if tl[2].GetMonth() != 1 || !strings.Contains(tl[2].GetCoverUrl(), "catalog-bucket/covers/"+catalogID.String()+".jpg") {
					t.Fatalf("timeline[2] = %+v, want Jan with catalog public cover", tl[2])
				}
			}

			if tc.wantSnapshotID == "" {
				if msg.GetSnapshot() != nil {
					t.Fatalf("snapshot = %+v, want nil", msg.GetSnapshot())
				}
			} else if msg.GetSnapshot().GetId() != tc.wantSnapshotID || msg.GetSnapshot().GetKeyInsight() != "Your focus is leadership and systems." {
				t.Fatalf("snapshot = %+v, want id %q", msg.GetSnapshot(), tc.wantSnapshotID)
			}
		})
	}
}

func TestInsightsValidationAndConsentGating(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()
	_, tokenNoConsent := h.createUser(t, false)
	_, tokenConsented := h.createUser(t, true)

	tests := []struct {
		name     string
		call     func() error
		wantCode connect.Code
	}{
		{
			name: "rejects unauthenticated GetInsights",
			call: func() error {
				_, err := h.client.GetInsights(ctx, authReq("", &reflectionreadv1.GetInsightsRequest{}))
				return err
			},
			wantCode: connect.CodeUnauthenticated,
		},
		{
			name: "rejects year below 2000",
			call: func() error {
				_, err := h.client.GetInsights(ctx, authReq(tokenNoConsent, &reflectionreadv1.GetInsightsRequest{
					Year: new(int32(1999)),
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects year above 2100",
			call: func() error {
				_, err := h.client.GetInsights(ctx, authReq(tokenNoConsent, &reflectionreadv1.GetInsightsRequest{
					Year: new(int32(2101)),
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "rejects unknown InsightsPeriod enum",
			call: func() error {
				_, err := h.client.GetInsights(ctx, authReq(tokenNoConsent, &reflectionreadv1.GetInsightsRequest{
					Period: reflectionreadv1.InsightsPeriod(99),
				}))
				return err
			},
			wantCode: connect.CodeInvalidArgument,
		},
		{
			name: "blocks unconsented RefreshInsights with consent_required",
			call: func() error {
				_, err := h.client.RefreshInsights(ctx, authReq(tokenNoConsent, &reflectionreadv1.RefreshInsightsRequest{
					Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
				}))
				return err
			},
			wantCode: connect.CodeFailedPrecondition,
		},
		{
			name: "rejects unknown InsightsPeriod enum on RefreshInsights",
			call: func() error {
				_, err := h.client.RefreshInsights(ctx, authReq(tokenConsented, &reflectionreadv1.RefreshInsightsRequest{
					Period: reflectionreadv1.InsightsPeriod(99),
				}))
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

func TestGetInsightsEdgeCases(t *testing.T) {
	h := newHarness(t)
	ctx := t.Context()

	t.Run("empty library returns zero totals, empty slices, and nil snapshot", func(t *testing.T) {
		_, token := h.createUser(t, false)
		resp, err := h.client.GetInsights(ctx, authReq(token, &reflectionreadv1.GetInsightsRequest{}))
		if err != nil {
			t.Fatalf("GetInsights on empty library failed: %v", err)
		}
		msg := resp.Msg
		if msg.GetTotals().GetBooks() != 0 || msg.GetTotals().GetPages() != 0 || msg.GetTotals().GetActionsCompleted() != 0 {
			t.Fatalf("totals = %+v, want all zero", msg.GetTotals())
		}
		if len(msg.GetThemes()) != 0 || len(msg.GetTimeline()) != 0 || msg.GetSnapshot() != nil {
			t.Fatalf("expected empty themes/timeline and nil snapshot, got %+v", msg)
		}
	})

	t.Run("more than 100 equal themes normalize cleanly to 100 percent without panic", func(t *testing.T) {
		userID, token := h.createUser(t, false)
		bookID := uuid.NewV7()
		err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_books (id, user_id, title, author, page_count, status, finished_at)
				 VALUES ($1, $2, 'Polymath Book', 'Author', 250, 'read', $3)`,
				bookID.String(), userID.String(), h.now,
			); err != nil {
				return err
			}
			for i := range 101 {
				skillID := uuid.NewV7()
				if _, err := tx.Exec(ctx,
					"INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, $3)",
					skillID.String(), userID.String(), fmt.Sprintf("Theme %03d", i),
				); err != nil {
					return err
				}
				if _, err := tx.Exec(ctx,
					"INSERT INTO user_book_skills (user_id, user_book_id, user_skill_id) VALUES ($1, $2, $3)",
					userID.String(), bookID.String(), skillID.String(),
				); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			t.Fatalf("seed 101 themes: %v", err)
		}

		resp, err := h.client.GetInsights(ctx, authReq(token, &reflectionreadv1.GetInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if err != nil {
			t.Fatalf("GetInsights with 101 themes failed: %v", err)
		}
		if len(resp.Msg.GetThemes()) != 101 {
			t.Fatalf("themes count = %d, want 101", len(resp.Msg.GetThemes()))
		}
		var sum int32
		for _, th := range resp.Msg.GetThemes() {
			sum += th.GetPercentage()
		}
		if sum != 100 {
			t.Fatalf("percentage sum across 101 themes = %d, want 100", sum)
		}
	})

	t.Run("null finished_at, started_at, and completed_at fall back to updated_at and created_at", func(t *testing.T) {
		userID, token := h.createUser(t, false)
		readID := uuid.NewV7()
		readingID := uuid.NewV7()
		err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_books (id, user_id, title, author, page_count, status)
				 VALUES ($1, $2, 'No Finished Date', 'Author', 180, 'read')`,
				readID.String(), userID.String(),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_books (id, user_id, title, author, status)
				 VALUES ($1, $2, 'No Started Date', 'Author', 'reading')`,
				readingID.String(), userID.String(),
			); err != nil {
				return err
			}
			_, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (id, user_id, user_book_id, text, is_completed)
				 VALUES ($1, $2, $3, 'No Completed Date', true)`,
				uuid.NewV7().String(), userID.String(), readID.String(),
			)
			return err
		})
		if err != nil {
			t.Fatalf("seed fallback timestamps: %v", err)
		}

		resp, err := h.client.GetInsights(ctx, authReq(token, &reflectionreadv1.GetInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_ALL,
		}))
		if err != nil {
			t.Fatalf("GetInsights fallback timestamps failed: %v", err)
		}
		if resp.Msg.GetTotals().GetBooks() != 1 || resp.Msg.GetTotals().GetPages() != 180 || resp.Msg.GetTotals().GetActionsCompleted() != 1 {
			t.Fatalf("totals = %+v, want {books:1 pages:180 actions:1}", resp.Msg.GetTotals())
		}
	})
}

func TestRefreshInsightsGuardsWatermarkCooldownAndCircuitBreaker(t *testing.T) {
	t.Run("handles insufficient data, queueing, in-flight dedup, watermark dedup, 60s cooldown, and enqueue compensation", func(t *testing.T) {
		startTime := time.Date(2098, time.May, 10, 12, 0, 0, 0, time.UTC)
		h := newHarnessWithConfig(t, startTime, 0)
		ctx := t.Context()
		userID, token := h.createUser(t, true)

		// Empty library -> insufficient_data without enqueueing Cloud Tasks.
		emptyResp, err := h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if err != nil {
			t.Fatalf("RefreshInsights empty: %v", err)
		}
		if emptyResp.Msg.GetQueued() ||
			emptyResp.Msg.GetSnapshot().GetStatus() != reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_INSUFFICIENT_DATA {
			t.Fatalf("unexpected empty refresh response: %+v", emptyResp.Msg)
		}
		if h.enqueuer.count() != 0 {
			t.Fatalf("enqueuer calls = %d, want 0", h.enqueuer.count())
		}

		// Seed a finished book in the period -> RefreshInsights queues a Cloud Task.
		bookID := uuid.NewV7()
		var bookSeq int64
		err = db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx,
				`INSERT INTO user_books (id, user_id, title, author, page_count, status, finished_at)
				 VALUES ($1, $2, 'Thinking in Systems', 'Donella Meadows', 240, 'read', $3)
				 RETURNING sync_seq`,
				bookID.String(), userID.String(), startTime.Add(-24*time.Hour),
			).Scan(&bookSeq)
		})
		if err != nil {
			t.Fatalf("seed book: %v", err)
		}

		queuedResp, err := h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if err != nil {
			t.Fatalf("RefreshInsights queued: %v", err)
		}
		if !queuedResp.Msg.GetQueued() ||
			queuedResp.Msg.GetSnapshot().GetStatus() != reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_QUEUED {
			t.Fatalf("unexpected queued response: %+v", queuedResp.Msg)
		}
		if h.enqueuer.count() != 1 {
			t.Fatalf("enqueuer calls = %d, want 1", h.enqueuer.count())
		}

		// In-flight dedup: calling again while queued returns queued=false and skips Cloud Tasks.
		inFlightResp, err := h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if err != nil {
			t.Fatalf("RefreshInsights in-flight: %v", err)
		}
		if inFlightResp.Msg.GetQueued() || h.enqueuer.count() != 1 {
			t.Fatalf("expected in-flight dedup, resp=%+v calls=%d", inFlightResp.Msg, h.enqueuer.count())
		}

		// Simulate worker completing the snapshot at current watermark.
		snapID := queuedResp.Msg.GetSnapshot().GetId()
		err = db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				`UPDATE insight_snapshots
				 SET status = 'ready',
				     key_insight = 'Previous cached insight.',
				     source_watermark = $2,
				     generated_at = $3
				 WHERE id = $1`,
				snapID, bookSeq, h.currentNow(),
			)
			return execErr
		})
		if err != nil {
			t.Fatalf("mark snapshot ready: %v", err)
		}

		// Watermark dedup: unchanged reading data returns cached snapshot with queued=false even within 60s.
		cachedResp, err := h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if err != nil {
			t.Fatalf("RefreshInsights cached: %v", err)
		}
		if cachedResp.Msg.GetQueued() || cachedResp.Msg.GetSnapshot().GetKeyInsight() != "Previous cached insight." {
			t.Fatalf("expected cached ready snapshot: %+v", cachedResp.Msg)
		}
		if h.enqueuer.count() != 1 {
			t.Fatalf("watermark dedup enqueued extra task: calls=%d", h.enqueuer.count())
		}

		// Add a second book so watermark advances. Within 60s cooldown -> ResourceExhausted.
		err = db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				`INSERT INTO user_books (id, user_id, title, author, page_count, status, finished_at)
				 VALUES ($1, $2, 'Deep Work', 'Cal Newport', 300, 'read', $3)`,
				uuid.NewV7().String(), userID.String(), startTime.Add(-2*time.Hour),
			)
			return execErr
		})
		if err != nil {
			t.Fatalf("seed second book: %v", err)
		}

		h.advanceNow(30 * time.Second)
		_, err = h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if got := connect.CodeOf(err); got != connect.CodeResourceExhausted {
			t.Fatalf("cooldown error code = %v (err=%v), want CodeResourceExhausted", got, err)
		}

		// Advance past 60s cooldown. Enqueue failure reverts status to previous ready state.
		h.advanceNow(31 * time.Second)
		h.enqueuer.err = errors.New("cloud tasks error")
		_, err = h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if got := connect.CodeOf(err); got != connect.CodeUnavailable {
			t.Fatalf("enqueue failure code = %v (err=%v), want CodeUnavailable", got, err)
		}
		h.enqueuer.err = nil

		// Retry succeeds, keeps previous key_insight visible while queued, and enqueues task #2.
		refresh2, err := h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		}))
		if err != nil {
			t.Fatalf("RefreshInsights retry: %v", err)
		}
		if !refresh2.Msg.GetQueued() ||
			refresh2.Msg.GetSnapshot().GetStatus() != reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_QUEUED ||
			refresh2.Msg.GetSnapshot().GetKeyInsight() != "Previous cached insight." {
			t.Fatalf("unexpected refresh2 response: %+v", refresh2.Msg)
		}
		if h.enqueuer.count() != 2 {
			t.Fatalf("enqueuer calls = %d, want 2", h.enqueuer.count())
		}
	})

	t.Run("daily global cost circuit breaker blocks RefreshInsights with Unavailable", func(t *testing.T) {
		breakerDay := time.Date(2098, time.May, 11, 12, 0, 0, 0, time.UTC)
		h := newHarnessWithConfig(t, breakerDay, 40_000)
		ctx := t.Context()

		spenderID, _ := h.createUser(t, true)
		userID, token := h.createUser(t, true)

		err := db.WithTenantWriteTx(ctx, h.pool, spenderID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, 'insights-breaker-1', 'insight', 'gemini-4-hydrogen', 40000, $3)`,
				uuid.NewV7().String(), spenderID.String(), breakerDay,
			)
			return execErr
		})
		if err != nil {
			t.Fatalf("seed spend: %v", err)
		}

		err = db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				`INSERT INTO user_books (id, user_id, title, author, status, finished_at)
				 VALUES ($1, $2, 'Book', 'Author', 'read', $3)`,
				uuid.NewV7().String(), userID.String(), breakerDay.Add(-time.Hour),
			)
			return execErr
		})
		if err != nil {
			t.Fatalf("seed book: %v", err)
		}

		_, err = h.client.RefreshInsights(ctx, authReq(token, &reflectionreadv1.RefreshInsightsRequest{
			Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_ALL,
		}))
		if got := connect.CodeOf(err); got != connect.CodeUnavailable {
			t.Fatalf("breaker code = %v (err=%v), want CodeUnavailable", got, err)
		}
		if h.enqueuer.count() != 0 {
			t.Fatalf("enqueuer calls = %d, want 0", h.enqueuer.count())
		}
	})
}
