package books_test

import (
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"golang.org/x/time/rate"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/books"
	"github.com/rustatian/reflection_read/backend/internal/db"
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

type stubBookProvider struct {
	searchCalls atomic.Int32
	isbnCalls   atomic.Int32
	searchDelay time.Duration
	searchFn    func(ctx context.Context, query string, limit int) ([]*books.ProviderBook, error)
	isbnFn      func(ctx context.Context, isbn string) (*books.ProviderBook, error)
}

func (p *stubBookProvider) Search(ctx context.Context, query string, limit int) ([]*books.ProviderBook, error) {
	p.searchCalls.Add(1)
	if p.searchDelay > 0 {
		select {
		case <-time.After(p.searchDelay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if p.searchFn != nil {
		return p.searchFn(ctx, query, limit)
	}
	return nil, nil
}

func (p *stubBookProvider) LookupISBN(ctx context.Context, isbn string) (*books.ProviderBook, error) {
	p.isbnCalls.Add(1)
	if p.isbnFn != nil {
		return p.isbnFn(ctx, isbn)
	}
	return nil, nil
}

func seedUser(t *testing.T, pool *pgxpool.Pool) uuid.UUID {
	t.Helper()

	uid := uuid.NewV7()
	err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(), "INSERT INTO users (id) VALUES ($1)", uid.String()); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(),
			"INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'free', 'active')",
			uid.String(),
		)
		return err
	})
	if err != nil {
		t.Fatalf("seedUser: %v", err)
	}
	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanupCtx, pool, uid, func(tx pgx.Tx) error {
			_, err := tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", uid.String())
			return err
		})
	})
	return uid
}

func uniqueTestISBN13(prefix string) string {
	var b strings.Builder
	b.WriteString(prefix)
	for _, r := range uuid.NewV7().String() {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
			if b.Len() == 13 {
				break
			}
		}
	}
	for b.Len() < 13 {
		b.WriteByte('7')
	}
	return b.String()
}

func TestISBNdbProvider(t *testing.T) {
	t.Parallel()

	isbndbSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "isbndb-secret-key" {
			http.Error(w, `{"errorMessage":"unauthorized"}`, http.StatusUnauthorized)
			return
		}

		switch r.URL.Path {
		case "/books/atomic habits":
			if r.URL.Query().Get("pageSize") != "5" {
				http.Error(w, "bad pageSize", http.StatusBadRequest)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{
				"total": 2,
				"books": [
					{
						"title": "Atomic Habits",
						"isbn13": "9780735211292",
						"isbn": "0735211299",
						"authors": ["James Clear"],
						"date_published": "2018-10-16",
						"pages": 320,
						"image": "https://images.isbndb.com/covers/12/92/9780735211292.jpg",
						"subjects": ["Self-Help", "Habit"]
					},
					{
						"title": "No Author Book",
						"isbn13": "9780735211299",
						"published_date": 2021,
						"pages": 0,
						"image": "ftp://invalid.example/cover.jpg"
					}
				]
			}`))
		case "/books/notfound":
			http.Error(w, `{"errorMessage":"Not Found"}`, http.StatusNotFound)
		case "/books/ratelimited":
			http.Error(w, `{"errorMessage":"Too Many Requests"}`, http.StatusTooManyRequests)
		case "/books/outage":
			http.Error(w, `{"errorMessage":"Internal Error"}`, http.StatusInternalServerError)
		case "/book/9780735211292":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{
				"book": {
					"title": "Atomic Habits",
					"isbn13": "9780735211292",
					"isbn": "0735211299",
					"authors": ["James Clear", "Co Author"],
					"date_published": "2018",
					"pages": 320,
					"image": "https://images.isbndb.com/covers/12/92/9780735211292.jpg"
				}
			}`))
		case "/book/9780000000000":
			http.Error(w, `{"errorMessage":"Not Found"}`, http.StatusNotFound)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(isbndbSrv.Close)

	provider, err := books.NewISBNdbProvider(&books.ISBNdbConfig{
		APIKey:     "isbndb-secret-key",
		BaseURL:    isbndbSrv.URL,
		HTTPClient: isbndbSrv.Client(),
		RateLimit:  rate.Limit(50),
		Burst:      50,
	})
	if err != nil {
		t.Fatalf("NewISBNdbProvider: %v", err)
	}

	t.Run("parses search response fields and filters invalid values", func(t *testing.T) {
		got, err := provider.Search(t.Context(), "atomic habits", 5)
		if err != nil {
			t.Fatalf("Search: %v", err)
		}
		if len(got) != 2 {
			t.Fatalf("len = %d, want 2", len(got))
		}
		b0 := got[0]
		if b0.Title != "Atomic Habits" || b0.Author != "James Clear" {
			t.Fatalf("book[0] = %+v", b0)
		}
		if b0.ISBN13 == nil || *b0.ISBN13 != "9780735211292" || b0.ISBN10 == nil || *b0.ISBN10 != "0735211299" {
			t.Fatalf("book[0] ISBNs = %v / %v", b0.ISBN13, b0.ISBN10)
		}
		if b0.PublishedYear == nil || *b0.PublishedYear != 2018 {
			t.Fatalf("book[0] PublishedYear = %v, want 2018", b0.PublishedYear)
		}
		if b0.PageCount == nil || *b0.PageCount != 320 {
			t.Fatalf("book[0] PageCount = %v, want 320", b0.PageCount)
		}
		if b0.SourceCoverURL == nil || *b0.SourceCoverURL != "https://images.isbndb.com/covers/12/92/9780735211292.jpg" {
			t.Fatalf("book[0] SourceCoverURL = %v", b0.SourceCoverURL)
		}

		b1 := got[1]
		if b1.Author != "Unknown Author" {
			t.Fatalf("book[1] Author = %q, want Unknown Author", b1.Author)
		}
		if b1.PublishedYear == nil || *b1.PublishedYear != 2021 {
			t.Fatalf("book[1] PublishedYear = %v, want 2021", b1.PublishedYear)
		}
		if b1.PageCount != nil {
			t.Fatalf("book[1] PageCount = %v, want nil for 0", b1.PageCount)
		}
		if b1.SourceCoverURL != nil {
			t.Fatalf("book[1] SourceCoverURL = %v, want nil for ftp scheme", b1.SourceCoverURL)
		}
	})

	t.Run("looks up exact ISBN and handles 404 cleanly", func(t *testing.T) {
		got, err := provider.LookupISBN(t.Context(), "9780735211292")
		if err != nil {
			t.Fatalf("LookupISBN: %v", err)
		}
		if got == nil || got.Title != "Atomic Habits" || got.Author != "James Clear, Co Author" {
			t.Fatalf("LookupISBN = %+v", got)
		}

		missing, err := provider.LookupISBN(t.Context(), "9780000000000")
		if err != nil || missing != nil {
			t.Fatalf("LookupISBN missing = (%+v, %v), want (nil, nil)", missing, err)
		}
	})

	errorCases := []struct {
		name    string
		query   string
		wantErr error
		wantLen int
	}{
		{name: "404 returns empty list without error", query: "notfound", wantLen: 0},
		{name: "429 maps to ErrRateLimited", query: "ratelimited", wantErr: books.ErrRateLimited},
		{name: "500 maps to ErrProviderUnavailable", query: "outage", wantErr: books.ErrProviderUnavailable},
	}
	for _, tc := range errorCases {
		t.Run(tc.name, func(t *testing.T) {
			items, err := provider.Search(t.Context(), tc.query, 5)
			if tc.wantErr != nil {
				if !errors.Is(err, tc.wantErr) {
					t.Fatalf("err = %v, want %v", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected err: %v", err)
			}
			if len(items) != tc.wantLen {
				t.Fatalf("len = %d, want %d", len(items), tc.wantLen)
			}
		})
	}

	t.Run("enforces token bucket rate limit", func(t *testing.T) {
		strictProvider, err := books.NewISBNdbProvider(&books.ISBNdbConfig{
			APIKey:     "isbndb-secret-key",
			BaseURL:    isbndbSrv.URL,
			HTTPClient: isbndbSrv.Client(),
			RateLimit:  rate.Limit(2),
			Burst:      1,
		})
		if err != nil {
			t.Fatalf("NewISBNdbProvider(strict): %v", err)
		}

		if _, err := strictProvider.LookupISBN(t.Context(), "9780735211292"); err != nil {
			t.Fatalf("first call failed: %v", err)
		}
		shortCtx, cancel := context.WithTimeout(t.Context(), 50*time.Millisecond)
		defer cancel()
		_, err = strictProvider.LookupISBN(shortCtx, "9780735211292")
		if !errors.Is(err, books.ErrRateLimited) {
			t.Fatalf("rate-limited call err = %v, want %v", err, books.ErrRateLimited)
		}
	})
}

func TestBookServiceSearchCachingAndCoalescing(t *testing.T) {
	pool := openAppPool(t)
	currentNow := time.Date(2026, 12, 2, 18, 0, 0, 0, time.UTC)
	var nowMu sync.RWMutex
	nowFn := func() time.Time {
		nowMu.RLock()
		defer nowMu.RUnlock()
		return currentNow
	}

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, nowFn)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	uniqueTag := uuid.NewV7().String()[:8]
	uniqueISBN13 := uniqueTestISBN13("978")
	sourceCoverURL := "https://images.example.test/covers/" + uniqueISBN13 + ".jpg"

	provider := &stubBookProvider{
		searchDelay: 80 * time.Millisecond,
		searchFn: func(_ context.Context, _ string, _ int) ([]*books.ProviderBook, error) {
			return []*books.ProviderBook{
				{
					Provider:       "isbndb",
					ProviderBookID: uniqueISBN13,
					ISBN13:         new(uniqueISBN13),
					Title:          "Coalesced Book " + uniqueTag,
					Author:         "James Clear",
					PublishedYear:  new(int32(2018)),
					PageCount:      new(int32(320)),
					SourceCoverURL: new(sourceCoverURL),
				},
			}, nil
		},
		isbnFn: func(_ context.Context, isbn string) (*books.ProviderBook, error) {
			return &books.ProviderBook{
				Provider:       "isbndb",
				ProviderBookID: isbn,
				ISBN13:         new(isbn),
				Title:          "ISBN Scanned Book " + uniqueTag,
				Author:         "Cal Newport",
				PublishedYear:  new(int32(2016)),
				PageCount:      new(int32(296)),
				SourceCoverURL: new(sourceCoverURL),
			}, nil
		},
	}

	bookSvc := books.NewService(&books.ServiceConfig{
		Pool:                pool,
		Provider:            provider,
		CatalogCoversBucket: "reflection-read-catalog-covers",
		Now:                 nowFn,
	})

	srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		books.RegisterConnectRoutes(mux, bookSvc, signer)
	}))
	srv.Config.Protocols = server.NewProtocols()
	srv.Start()
	t.Cleanup(srv.Close)

	userID := seedUser(t, pool)
	tok, err := signer.Issue(userID)
	if err != nil {
		t.Fatalf("Issue token: %v", err)
	}
	bookClient := reflectionreadv1connect.NewBookServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())

	cleanupCatalogByID := func(id string) {
		t.Cleanup(func() {
			cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_, _ = pool.Exec(cleanupCtx, "DELETE FROM books_catalog WHERE id = $1", id)
		})
	}
	cleanupSearchQuery := func(cacheKey string) {
		sum := sha256.Sum256([]byte(cacheKey))
		queryHash := hex.EncodeToString(sum[:])
		t.Cleanup(func() {
			cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_, _ = pool.Exec(cleanupCtx, "DELETE FROM book_search_cache WHERE query_hash = $1", queryHash)
		})
	}

	queryText := "Coalesced Query " + uniqueTag
	cleanupSearchQuery("q:" + strings.ToLower(queryText))

	var catalogBookID string
	t.Run("coalesces concurrent identical searches into one ISBNdb call without crawling covers", func(t *testing.T) {
		const callers = 8
		results := make([]string, callers)
		errs := make([]error, callers)

		var wg sync.WaitGroup
		for i := range callers {
			wg.Go(func() {
				req := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: queryText, Limit: 10})
				req.Header().Set("Authorization", "Bearer "+tok)
				resp, err := bookClient.SearchBooks(t.Context(), req)
				if err != nil {
					errs[i] = err
					return
				}
				if len(resp.Msg.GetItems()) == 1 {
					results[i] = resp.Msg.GetItems()[0].GetCatalogBookId()
				}
			})
		}
		wg.Wait()

		for i := range callers {
			if errs[i] != nil {
				t.Fatalf("caller %d failed: %v", i, errs[i])
			}
			if results[i] == "" {
				t.Fatalf("caller %d got empty catalog_book_id", i)
			}
			if results[i] != results[0] {
				t.Fatalf("caller %d got %q, want %q", i, results[i], results[0])
			}
		}
		catalogBookID = results[0]
		cleanupCatalogByID(catalogBookID)

		if got := provider.searchCalls.Load(); got != 1 {
			t.Fatalf("ISBNdb Search calls = %d, want 1", got)
		}
	})

	t.Run("serves normalized repeat search from 24h book_search_cache and expires after 24h", func(t *testing.T) {
		var queryTextCols int
		if err := pool.QueryRow(t.Context(),
			`SELECT count(*)
			 FROM information_schema.columns
			 WHERE table_schema = 'public' AND table_name = 'book_search_cache' AND column_name = 'query_text'`,
		).Scan(&queryTextCols); err != nil {
			t.Fatalf("inspect book_search_cache columns: %v", err)
		}
		if queryTextCols != 0 {
			t.Fatalf("book_search_cache.query_text column still exists (count=%d), want 0", queryTextCols)
		}

		req := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: "  " + strings.ToUpper(queryText) + "  ", Limit: 5})
		req.Header().Set("Authorization", "Bearer "+tok)
		resp, err := bookClient.SearchBooks(t.Context(), req)
		if err != nil {
			t.Fatalf("cached SearchBooks: %v", err)
		}
		if len(resp.Msg.GetItems()) != 1 || resp.Msg.GetItems()[0].GetCatalogBookId() != catalogBookID {
			t.Fatalf("cached items = %+v, want %q", resp.Msg.GetItems(), catalogBookID)
		}
		if got := provider.searchCalls.Load(); got != 1 {
			t.Fatalf("ISBNdb Search calls = %d after cache hit, want 1", got)
		}

		// Delete the catalog book's pg_trgm match via a non-matching query after advancing 25h so TTL expiry hits ISBNdb.
		expiryQuery := "Expiring Query " + uniqueTag
		cleanupSearchQuery("q:" + strings.ToLower(expiryQuery))
		beforeExp := provider.searchCalls.Load()
		expReq := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: expiryQuery, Limit: 5})
		expReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := bookClient.SearchBooks(t.Context(), expReq); err != nil {
			t.Fatalf("initial expiry SearchBooks: %v", err)
		}
		if got := provider.searchCalls.Load(); got != beforeExp+1 {
			t.Fatalf("initial expiry ISBNdb calls = %d, want %d", got, beforeExp+1)
		}

		nowMu.Lock()
		currentNow = currentNow.Add(25 * time.Hour)
		nowMu.Unlock()

		expiredToken, err := signer.Issue(userID)
		if err != nil {
			t.Fatalf("re-issue token after clock advance: %v", err)
		}
		tok = expiredToken

		expReq2 := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: expiryQuery, Limit: 5})
		expReq2.Header().Set("Authorization", "Bearer "+tok)
		if _, err := bookClient.SearchBooks(t.Context(), expReq2); err != nil {
			t.Fatalf("expired SearchBooks: %v", err)
		}
		if got := provider.searchCalls.Load(); got != beforeExp+2 {
			t.Fatalf("ISBNdb calls after 25h expiry = %d, want %d", got, beforeExp+2)
		}
	})

	t.Run("prefers stored cover_gcs_key public URL over source_cover_url", func(t *testing.T) {
		coverKey := "covers/" + catalogBookID + ".jpg"
		if _, err := pool.Exec(t.Context(),
			"UPDATE books_catalog SET cover_gcs_key = $2 WHERE id = $1",
			catalogBookID, coverKey,
		); err != nil {
			t.Fatalf("set cover_gcs_key: %v", err)
		}

		req := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: queryText, Limit: 5})
		req.Header().Set("Authorization", "Bearer "+tok)
		resp, err := bookClient.SearchBooks(t.Context(), req)
		if err != nil {
			t.Fatalf("SearchBooks with cover_gcs_key: %v", err)
		}
		wantURL := "https://storage.googleapis.com/reflection-read-catalog-covers/" + coverKey
		if got := resp.Msg.GetItems()[0].GetCoverUrl(); got != wantURL {
			t.Fatalf("cover_url = %q, want %q", got, wantURL)
		}
	})

	t.Run("checks books_catalog via pg_trgm before calling ISBNdb without truncating cache on small limit", func(t *testing.T) {
		trgmID1 := uuid.NewV7()
		trgmID2 := uuid.NewV7()
		title1 := "Trigram Odyssey " + uniqueTag
		title2 := "Trigram Odyssey II " + uniqueTag
		cleanupCatalogByID(trgmID1.String())
		cleanupCatalogByID(trgmID2.String())
		cleanupSearchQuery("q:" + strings.ToLower("Trigram Odysse "+uniqueTag))

		if _, err := pool.Exec(t.Context(),
			"INSERT INTO books_catalog (id, title, author) VALUES ($1, $2, 'Homer'), ($3, $4, 'Homer')",
			trgmID1.String(), title1, trgmID2.String(), title2,
		); err != nil {
			t.Fatalf("seed pg_trgm books: %v", err)
		}

		beforeCalls := provider.searchCalls.Load()
		req1 := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: "Trigram Odysse " + uniqueTag, Limit: 1})
		req1.Header().Set("Authorization", "Bearer "+tok)
		resp1, err := bookClient.SearchBooks(t.Context(), req1)
		if err != nil {
			t.Fatalf("pg_trgm SearchBooks(limit=1): %v", err)
		}
		if len(resp1.Msg.GetItems()) != 1 {
			t.Fatalf("pg_trgm limit=1 len = %d, want 1", len(resp1.Msg.GetItems()))
		}

		req2 := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: "Trigram Odysse " + uniqueTag, Limit: 5})
		req2.Header().Set("Authorization", "Bearer "+tok)
		resp2, err := bookClient.SearchBooks(t.Context(), req2)
		if err != nil {
			t.Fatalf("pg_trgm SearchBooks(limit=5): %v", err)
		}
		if len(resp2.Msg.GetItems()) != 2 {
			t.Fatalf("pg_trgm limit=5 after limit=1 returned %d items, want 2", len(resp2.Msg.GetItems()))
		}
		if provider.searchCalls.Load() != beforeCalls {
			t.Fatalf("expected 0 ISBNdb calls on pg_trgm hit")
		}
	})

	t.Run("supports exact ISBN lookup with hyphen normalization and caches result", func(t *testing.T) {
		rawISBN := uniqueTestISBN13("979")
		hyphenated := rawISBN[:3] + "-" + rawISBN[3:4] + "-" + rawISBN[4:9] + "-" + rawISBN[9:]
		cleanupSearchQuery("isbn:" + rawISBN)

		req := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Isbn: new(hyphenated)})
		req.Header().Set("Authorization", "Bearer "+tok)
		resp, err := bookClient.SearchBooks(t.Context(), req)
		if err != nil {
			t.Fatalf("SearchBooks(isbn): %v", err)
		}
		if len(resp.Msg.GetItems()) != 1 || resp.Msg.GetItems()[0].GetIsbn13() != rawISBN {
			t.Fatalf("isbn items = %+v, want isbn13=%q", resp.Msg.GetItems(), rawISBN)
		}
		cleanupCatalogByID(resp.Msg.GetItems()[0].GetCatalogBookId())

		if provider.isbnCalls.Load() != 1 {
			t.Fatalf("isbnCalls = %d, want 1", provider.isbnCalls.Load())
		}

		// Repeat ISBN lookup must hit cache/catalog without calling ISBNdb again.
		req2 := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Isbn: new(rawISBN)})
		req2.Header().Set("Authorization", "Bearer "+tok)
		if _, err := bookClient.SearchBooks(t.Context(), req2); err != nil {
			t.Fatalf("second SearchBooks(isbn): %v", err)
		}
		if provider.isbnCalls.Load() != 1 {
			t.Fatalf("isbnCalls = %d after cache hit, want 1", provider.isbnCalls.Load())
		}
	})

	invalidSearchCases := []struct {
		name string
		req  *reflectionreadv1.SearchBooksRequest
	}{
		{name: "empty query and isbn", req: &reflectionreadv1.SearchBooksRequest{}},
		{name: "query shorter than 2 runes", req: &reflectionreadv1.SearchBooksRequest{Query: "a"}},
		{name: "query longer than 200 runes", req: &reflectionreadv1.SearchBooksRequest{Query: strings.Repeat("q", 201)}},
		{name: "invalid isbn format", req: &reflectionreadv1.SearchBooksRequest{Isbn: new("not-an-isbn")}},
		{name: "negative limit", req: &reflectionreadv1.SearchBooksRequest{Query: "Atomic", Limit: -1}},
		{name: "limit above 20", req: &reflectionreadv1.SearchBooksRequest{Query: "Atomic", Limit: 21}},
	}
	for _, tc := range invalidSearchCases {
		t.Run("SearchBooks rejects "+tc.name, func(t *testing.T) {
			req := connect.NewRequest(tc.req)
			req.Header().Set("Authorization", "Bearer "+tok)
			_, err := bookClient.SearchBooks(t.Context(), req)
			if got := connect.CodeOf(err); got != connect.CodeInvalidArgument {
				t.Fatalf("code = %v (err=%v), want CodeInvalidArgument", got, err)
			}
		})
	}
}
