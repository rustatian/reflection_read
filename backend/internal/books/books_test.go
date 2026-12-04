package books_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/binary"
	"encoding/hex"
	"encoding/json/v2"
	"encoding/pem"
	"errors"
	"hash/crc32"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/netip"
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
	"golang.org/x/time/rate"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/books"
	"github.com/rustatian/reflection_read/backend/internal/db"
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

func encodeTestPNG(t *testing.T, width, height int) []byte {
	t.Helper()

	img := image.NewNRGBA(image.Rect(0, 0, width, height))
	for y := range height {
		for x := range width {
			img.SetNRGBA(x, y, color.NRGBA{R: 180, G: 120, B: 60, A: 200})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("encode png: %v", err)
	}
	return buf.Bytes()
}

func encodeTestJPEG(t *testing.T, width, height int) []byte {
	t.Helper()

	img := image.NewRGBA(image.Rect(0, 0, width, height))
	for y := range height {
		for x := range width {
			img.SetRGBA(x, y, color.RGBA{R: 40, G: 90, B: 140, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: 85}); err != nil {
		t.Fatalf("encode jpeg: %v", err)
	}
	return buf.Bytes()
}

func encodeTestGIF(t *testing.T, width, height int) []byte {
	t.Helper()

	pal := color.Palette{color.White, color.Black}
	img := image.NewPaletted(image.Rect(0, 0, width, height), pal)
	var buf bytes.Buffer
	if err := gif.Encode(&buf, img, nil); err != nil {
		t.Fatalf("encode gif: %v", err)
	}
	return buf.Bytes()
}

// buildFakeHugePNGHeader builds a valid PNG signature + IHDR chunk claiming width x height
// so image.DecodeConfig rejects decompression bombs before allocating pixel buffers.
func buildFakeHugePNGHeader(width, height uint32) []byte {
	var buf bytes.Buffer
	buf.Write([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})

	ihdr := make([]byte, 13)
	binary.BigEndian.PutUint32(ihdr[0:4], width)
	binary.BigEndian.PutUint32(ihdr[4:8], height)
	ihdr[8] = 8 // bit depth
	ihdr[9] = 2 // RGB

	var lenBytes [4]byte
	binary.BigEndian.PutUint32(lenBytes[:], uint32(len(ihdr)))
	buf.Write(lenBytes[:])
	buf.WriteString("IHDR")
	buf.Write(ihdr)

	crc := crc32.NewIEEE()
	_, _ = crc.Write([]byte("IHDR"))
	_, _ = crc.Write(ihdr)
	var crcBytes [4]byte
	binary.BigEndian.PutUint32(crcBytes[:], crc.Sum32())
	buf.Write(crcBytes[:])
	return buf.Bytes()
}

type fakeCoverWriter struct {
	mu          sync.Mutex
	bucket      string
	objects     map[string][]byte
	contentType map[string]string
	writeCalls  atomic.Int32
	writeErr    error
}

func newFakeCoverWriter(bucket string) *fakeCoverWriter {
	return &fakeCoverWriter{
		bucket:      bucket,
		objects:     make(map[string][]byte),
		contentType: make(map[string]string),
	}
}

func (f *fakeCoverWriter) WriteImmutableObject(_ context.Context, objectKey, contentType string, data []byte) error {
	f.writeCalls.Add(1)
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.writeErr != nil {
		return f.writeErr
	}
	f.objects[objectKey] = bytes.Clone(data)
	f.contentType[objectKey] = contentType
	return nil
}

func (f *fakeCoverWriter) PublicURL(objectKey string) string {
	if objectKey == "" {
		return ""
	}
	return "https://storage.googleapis.com/" + f.bucket + "/" + objectKey
}

type stubSkillSuggester struct {
	calls  atomic.Int32
	delay  time.Duration
	result *books.SkillSuggestResult
	err    error
}

func (s *stubSkillSuggester) SuggestSkills(ctx context.Context, _ *books.SkillSuggestInput) (*books.SkillSuggestResult, error) {
	s.calls.Add(1)
	if s.delay > 0 {
		select {
		case <-time.After(s.delay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if s.err != nil {
		return nil, s.err
	}
	return s.result, nil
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

func seedUser(t *testing.T, pool *pgxpool.Pool, displayName string) uuid.UUID {
	t.Helper()

	uid := uuid.NewV7()
	err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(),
			"INSERT INTO users (id, display_name) VALUES ($1, $2)",
			uid.String(), displayName,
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

func TestIsPublicCoverIP(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name string
		ip   string
		want bool
	}{
		{name: "allows public IPv4", ip: "151.101.1.69", want: true},
		{name: "allows public IPv6", ip: "2606:4700:4700::1111", want: true},
		{name: "blocks IPv4 loopback", ip: "127.0.0.1", want: false},
		{name: "blocks GCP metadata link-local", ip: "169.254.169.254", want: false},
		{name: "blocks VPC RFC1918 private", ip: "10.20.0.3", want: false},
		{name: "blocks CGNAT 100.64/10", ip: "100.64.0.1", want: false},
		{name: "blocks 0.0.0.0/8", ip: "0.0.0.1", want: false},
		{name: "blocks IPv4-compatible IPv6 ::127.0.0.1", ip: "::127.0.0.1", want: false},
		{name: "blocks NAT64 64:ff9b::/96", ip: "64:ff9b::169.254.169.254", want: false},
		{name: "blocks scoped IPv6 zone", ip: "2606:4700::1%eth0", want: false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			addr, err := netip.ParseAddr(tc.ip)
			if err != nil {
				t.Fatalf("ParseAddr(%q): %v", tc.ip, err)
			}
			if got := books.IsPublicCoverIP(addr); got != tc.want {
				t.Fatalf("IsPublicCoverIP(%q) = %v, want %v", tc.ip, got, tc.want)
			}
		})
	}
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

func TestNormalizeCoverImage(t *testing.T) {
	t.Parallel()

	validCases := []struct {
		name       string
		input      []byte
		wantWidth  int
		wantHeight int
	}{
		{
			name:       "resizes 1200x1800 PNG down to 400x600 JPEG",
			input:      encodeTestPNG(t, 1200, 1800),
			wantWidth:  400,
			wantHeight: 600,
		},
		{
			name:       "keeps smaller 200x300 JPEG dimensions without upscaling",
			input:      encodeTestJPEG(t, 200, 300),
			wantWidth:  200,
			wantHeight: 300,
		},
	}

	for _, tc := range validCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			out, err := books.NormalizeCoverImage(tc.input, 400)
			if err != nil {
				t.Fatalf("NormalizeCoverImage: %v", err)
			}
			if gotType := http.DetectContentType(out); gotType != "image/jpeg" {
				t.Fatalf("output content type = %q, want image/jpeg", gotType)
			}
			cfg, format, err := image.DecodeConfig(bytes.NewReader(out))
			if err != nil {
				t.Fatalf("DecodeConfig output: %v", err)
			}
			if format != "jpeg" || cfg.Width != tc.wantWidth || cfg.Height != tc.wantHeight {
				t.Fatalf("decoded = %s %dx%d, want jpeg %dx%d", format, cfg.Width, cfg.Height, tc.wantWidth, tc.wantHeight)
			}
		})
	}

	invalidCases := []struct {
		name  string
		input []byte
	}{
		{name: "rejects empty bytes", input: nil},
		{name: "rejects HTML payload", input: []byte("<!doctype html><html><body>not an image</body></html>")},
		{name: "rejects GIF image", input: encodeTestGIF(t, 100, 100)},
		{name: "rejects corrupted JPEG bytes", input: []byte{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x01, 0x02}},
		{name: "rejects decompression bomb PNG dimensions", input: buildFakeHugePNGHeader(10000, 10000)},
	}

	for _, tc := range invalidCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			if _, err := books.NormalizeCoverImage(tc.input, 400); !errors.Is(err, books.ErrInvalidCoverImage) {
				t.Fatalf("err = %v, want %v", err, books.ErrInvalidCoverImage)
			}
		})
	}
}

func TestGeminiSkillSuggester(t *testing.T) {
	t.Parallel()

	var (
		gotPath     string
		gotMIMEType string
		gotHasReq   bool
	)
	vertexSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.Path
		var body struct {
			GenerationConfig struct {
				ResponseMIMEType string         `json:"responseMimeType"`
				ResponseSchema   map[string]any `json:"responseSchema"`
			} `json:"generationConfig"`
		}
		if err := json.UnmarshalRead(r.Body, &body); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		gotMIMEType = body.GenerationConfig.ResponseMIMEType
		gotHasReq = body.GenerationConfig.ResponseSchema != nil

		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"candidates": [{
				"content": {
					"role": "model",
					"parts": [{
						"text": "{\"skills\":[\"  Habit Building \",\"Productivity\",\"productivity\",\"Self-Discipline\",\"Decision Making\",\"Extra Ignored\"]}"
					}]
				},
				"finishReason": "STOP"
			}],
			"usageMetadata": {
				"promptTokenCount": 42,
				"candidatesTokenCount": 18,
				"totalTokenCount": 60
			}
		}`))
	}))
	t.Cleanup(vertexSrv.Close)

	suggester, err := books.NewGeminiSkillSuggester(t.Context(), &books.GeminiSkillConfig{
		Project:    "reflection-read",
		Model:      "gemini-3.5-flash-lite",
		BaseURL:    vertexSrv.URL,
		HTTPClient: vertexSrv.Client(),
	})
	if err != nil {
		t.Fatalf("NewGeminiSkillSuggester: %v", err)
	}

	res, err := suggester.SuggestSkills(t.Context(), &books.SkillSuggestInput{
		Title:    "Atomic Habits",
		Author:   "James Clear",
		Subjects: []string{"Self-Help", "Behavioral Psychology"},
	})
	if err != nil {
		t.Fatalf("SuggestSkills: %v", err)
	}

	if !strings.Contains(gotPath, "locations/eu") || !strings.Contains(gotPath, "gemini-3.5-flash-lite:generateContent") {
		t.Fatalf("request path = %q, want locations/eu and gemini-3.5-flash-lite:generateContent", gotPath)
	}
	if gotMIMEType != "application/json" || !gotHasReq {
		t.Fatalf("generationConfig = (mime=%q, hasSchema=%v), want application/json + schema", gotMIMEType, gotHasReq)
	}
	wantSkills := []string{"Habit Building", "Productivity", "Self-Discipline", "Decision Making"}
	if !slices.Equal(res.Skills, wantSkills) {
		t.Fatalf("skills = %v, want %v", res.Skills, wantSkills)
	}
	if res.Model != "gemini-3.5-flash-lite" || res.InputTokens != 42 || res.OutputTokens != 18 {
		t.Fatalf("usage = %+v, want model=gemini-3.5-flash-lite in=42 out=18", res)
	}
}

func TestBookServiceSearchCachingCoalescingAndCovers(t *testing.T) {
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

	var coverFetches atomic.Int32
	validCoverPNG := encodeTestPNG(t, 800, 1200)
	coverSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		coverFetches.Add(1)
		switch r.URL.Path {
		case "/valid.png":
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write(validCoverPNG)
		case "/html":
			w.Header().Set("Content-Type", "image/jpeg")
			_, _ = w.Write([]byte("<html>not an image</html>"))
		case "/huge":
			w.Header().Set("Content-Type", "image/jpeg")
			_, _ = w.Write(bytes.Repeat([]byte{0xff}, 5*1024*1024+128))
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(coverSrv.Close)

	uniqueTag := uuid.NewV7().String()[:8]
	uniqueISBN13 := uniqueTestISBN13("978")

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
					SourceCoverURL: new(coverSrv.URL + "/valid.png"),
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
				SourceCoverURL: new(coverSrv.URL + "/valid.png"),
			}, nil
		},
	}

	covers := newFakeCoverWriter("reflection-read-catalog-covers")
	meSvc := me.NewService(&me.ServiceConfig{Pool: pool, Now: nowFn})
	bookSvc := books.NewService(&books.ServiceConfig{
		Pool:            pool,
		Provider:        provider,
		Covers:          covers,
		CoverHTTPClient: coverSrv.Client(),
		Now:             nowFn,
	})

	srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		books.RegisterConnectRoutes(mux, bookSvc, signer, meSvc, nil)
	}))
	srv.Config.Protocols = server.NewProtocols()
	srv.Start()
	t.Cleanup(srv.Close)

	userID := seedUser(t, pool, "Book Searcher")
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
		if got := coverFetches.Load(); got != 0 || covers.writeCalls.Load() != 0 {
			t.Fatalf("SearchBooks must not crawl covers: fetches=%d writes=%d", coverFetches.Load(), covers.writeCalls.Load())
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

	t.Run("caches normalized cover once on book add and serves GCS URL thereafter", func(t *testing.T) {
		uid, err := uuid.Parse(catalogBookID)
		if err != nil {
			t.Fatalf("parse catalogBookID: %v", err)
		}

		const concurrentAdds = 4
		urls := make([]string, concurrentAdds)
		errs := make([]error, concurrentAdds)
		var wg sync.WaitGroup
		for i := range concurrentAdds {
			wg.Go(func() {
				urls[i], errs[i] = bookSvc.EnsureCatalogCover(t.Context(), uid)
			})
		}
		wg.Wait()

		wantURL := "https://storage.googleapis.com/reflection-read-catalog-covers/covers/" + catalogBookID + ".jpg"
		for i := range concurrentAdds {
			if errs[i] != nil {
				t.Fatalf("EnsureCatalogCover[%d]: %v", i, errs[i])
			}
			if urls[i] != wantURL {
				t.Fatalf("EnsureCatalogCover[%d] = %q, want %q", i, urls[i], wantURL)
			}
		}
		if coverFetches.Load() != 1 || covers.writeCalls.Load() != 1 {
			t.Fatalf("expected 1 cover fetch and 1 GCS write, got fetches=%d writes=%d", coverFetches.Load(), covers.writeCalls.Load())
		}

		// Calling again must hit books_catalog.cover_gcs_key with zero HTTP or GCS calls.
		cachedURL, err := bookSvc.EnsureCatalogCover(t.Context(), uid)
		if err != nil || cachedURL != wantURL {
			t.Fatalf("second EnsureCatalogCover = (%q, %v), want (%q, nil)", cachedURL, err, wantURL)
		}
		if coverFetches.Load() != 1 || covers.writeCalls.Load() != 1 {
			t.Fatalf("second EnsureCatalogCover triggered fetch/write: fetches=%d writes=%d", coverFetches.Load(), covers.writeCalls.Load())
		}

		// Subsequent search returns the GCS cover URL instead of the ISBNdb source URL.
		req := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: queryText, Limit: 5})
		req.Header().Set("Authorization", "Bearer "+tok)
		resp, err := bookClient.SearchBooks(t.Context(), req)
		if err != nil {
			t.Fatalf("SearchBooks after cover cache: %v", err)
		}
		if got := resp.Msg.GetItems()[0].GetCoverUrl(); got != wantURL {
			t.Fatalf("cover_url = %q, want %q", got, wantURL)
		}
	})

	t.Run("rejects invalid and oversized cover images on EnsureCatalogCover", func(t *testing.T) {
		badCoverCases := []struct {
			name string
			path string
		}{
			{name: "rejects HTML disguised as JPEG", path: "/html"},
			{name: "rejects cover larger than 5 MiB", path: "/huge"},
		}
		for _, tc := range badCoverCases {
			t.Run(tc.name, func(t *testing.T) {
				badID := uuid.NewV7()
				cleanupCatalogByID(badID.String())
				if _, err := pool.Exec(t.Context(),
					"INSERT INTO books_catalog (id, title, author, source_cover_url) VALUES ($1, $2, 'Author', $3)",
					badID.String(), "Bad Cover "+badID.String(), coverSrv.URL+tc.path,
				); err != nil {
					t.Fatalf("seed bad cover book: %v", err)
				}

				if _, err := bookSvc.EnsureCatalogCover(t.Context(), badID); !errors.Is(err, books.ErrInvalidCoverImage) {
					t.Fatalf("EnsureCatalogCover(%s) err = %v, want %v", tc.name, err, books.ErrInvalidCoverImage)
				}
			})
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

func TestBookServiceSuggestSkillsAndConsent(t *testing.T) {
	pool := openAppPool(t)
	fixedNow := time.Date(2026, 12, 2, 19, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return fixedNow })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	suggester := &stubSkillSuggester{
		delay: 40 * time.Millisecond,
		result: &books.SkillSuggestResult{
			Skills:       []string{"Systems Thinking", "Leadership", "Decision Making"},
			Model:        "gemini-3.5-flash-lite",
			InputTokens:  55,
			OutputTokens: 20,
		},
	}

	meSvc := me.NewService(&me.ServiceConfig{Pool: pool, Now: func() time.Time { return fixedNow }})
	bookSvc := books.NewService(&books.ServiceConfig{
		Pool:      pool,
		Suggester: suggester,
		Now:       func() time.Time { return fixedNow },
	})

	srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
		books.RegisterConnectRoutes(mux, bookSvc, signer, meSvc, nil)
	}))
	srv.Config.Protocols = server.NewProtocols()
	srv.Start()
	t.Cleanup(srv.Close)

	httpClient := newH2CClient()
	meClient := reflectionreadv1connect.NewMeServiceClient(httpClient, srv.URL, connect.WithGRPC())
	bookClient := reflectionreadv1connect.NewBookServiceClient(httpClient, srv.URL, connect.WithGRPC())

	userA := seedUser(t, pool, "Skill User A")
	userB := seedUser(t, pool, "Skill User B")
	tokA, err := signer.Issue(userA)
	if err != nil {
		t.Fatalf("Issue tokA: %v", err)
	}
	tokB, err := signer.Issue(userB)
	if err != nil {
		t.Fatalf("Issue tokB: %v", err)
	}

	catalogID := uuid.NewV7()
	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, _ = pool.Exec(cleanupCtx, "DELETE FROM books_catalog WHERE id = $1", catalogID.String())
	})
	if _, err := pool.Exec(t.Context(),
		"INSERT INTO books_catalog (id, title, author) VALUES ($1, 'Thinking in Systems', 'Donella Meadows')",
		catalogID.String(),
	); err != nil {
		t.Fatalf("seed catalog book: %v", err)
	}

	t.Run("blocks unconsented user with FAILED_PRECONDITION consent_required", func(t *testing.T) {
		req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
			CatalogBookId: new(catalogID.String()),
			Title:         "Thinking in Systems",
			Author:        "Donella Meadows",
		})
		req.Header().Set("Authorization", "Bearer "+tokA)
		_, err := bookClient.SuggestSkills(t.Context(), req)
		if got := connect.CodeOf(err); got != connect.CodeFailedPrecondition {
			t.Fatalf("code = %v (err=%v), want CodeFailedPrecondition", got, err)
		}
		connErr, ok := errors.AsType[*connect.Error](err)
		if !ok || connErr.Message() != "consent_required" {
			t.Fatalf("message = %q, want consent_required", err.Error())
		}
		if suggester.calls.Load() != 0 {
			t.Fatalf("suggester called %d times without consent, want 0", suggester.calls.Load())
		}
	})

	// Grant AI consent to both User A and User B.
	for _, tok := range []string{tokA, tokB} {
		req := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "2026-12-01"})
		req.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.RecordAiConsent(t.Context(), req); err != nil {
			t.Fatalf("RecordAiConsent: %v", err)
		}
	}

	t.Run("generates skills once per catalog book, records usage_ledger, and reuses across users", func(t *testing.T) {
		reqA := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
			CatalogBookId: new(catalogID.String()),
			Title:         "Thinking in Systems",
			Author:        "Donella Meadows",
			Subjects:      []string{"Systems Theory"},
		})
		reqA.Header().Set("Authorization", "Bearer "+tokA)
		respA, err := bookClient.SuggestSkills(t.Context(), reqA)
		if err != nil {
			t.Fatalf("SuggestSkills(userA): %v", err)
		}
		wantSkills := []string{"Systems Thinking", "Leadership", "Decision Making"}
		if !slices.Equal(respA.Msg.GetSkills(), wantSkills) || respA.Msg.GetCached() {
			t.Fatalf("respA = (skills=%v, cached=%v), want (%v, false)", respA.Msg.GetSkills(), respA.Msg.GetCached(), wantSkills)
		}
		if suggester.calls.Load() != 1 {
			t.Fatalf("suggester calls = %d, want 1", suggester.calls.Load())
		}

		// Verify usage_ledger recorded suggest_skills for User A.
		var ledgerCount int
		err = db.WithTenantTx(t.Context(), pool, userA, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(),
				"SELECT count(*) FROM usage_ledger WHERE user_id = $1 AND operation = 'suggest_skills' AND model = 'gemini-3.5-flash-lite' AND input_tokens = 55 AND output_tokens = 20",
				userA.String(),
			).Scan(&ledgerCount)
		})
		if err != nil || ledgerCount != 1 {
			t.Fatalf("usage_ledger count = %d (err=%v), want 1", ledgerCount, err)
		}

		// User B gets the globally cached skills without invoking Gemini.
		reqB := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
			CatalogBookId: new(catalogID.String()),
			Title:         "Thinking in Systems",
			Author:        "Donella Meadows",
		})
		reqB.Header().Set("Authorization", "Bearer "+tokB)
		respB, err := bookClient.SuggestSkills(t.Context(), reqB)
		if err != nil {
			t.Fatalf("SuggestSkills(userB): %v", err)
		}
		if !slices.Equal(respB.Msg.GetSkills(), wantSkills) || !respB.Msg.GetCached() {
			t.Fatalf("respB = (skills=%v, cached=%v), want (%v, true)", respB.Msg.GetSkills(), respB.Msg.GetCached(), wantSkills)
		}
		if suggester.calls.Load() != 1 {
			t.Fatalf("suggester calls = %d after cross-user cache hit, want 1", suggester.calls.Load())
		}
	})

	t.Run("coalesces concurrent SuggestSkills cache misses for a catalog book", func(t *testing.T) {
		catID2 := uuid.NewV7()
		t.Cleanup(func() {
			cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_, _ = pool.Exec(cleanupCtx, "DELETE FROM books_catalog WHERE id = $1", catID2.String())
		})
		if _, err := pool.Exec(t.Context(),
			"INSERT INTO books_catalog (id, title, author) VALUES ($1, 'Good Strategy Bad Strategy', 'Richard Rumelt')",
			catID2.String(),
		); err != nil {
			t.Fatalf("seed catID2: %v", err)
		}

		before := suggester.calls.Load()
		var beforeLedger int
		if err := db.WithTenantTx(t.Context(), pool, userA, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(),
				"SELECT count(*) FROM usage_ledger WHERE user_id = $1 AND operation = 'suggest_skills'",
				userA.String(),
			).Scan(&beforeLedger)
		}); err != nil {
			t.Fatalf("count usage_ledger before concurrent misses: %v", err)
		}

		const n = 4
		errs := make([]error, n)
		var wg sync.WaitGroup
		for i := range n {
			wg.Go(func() {
				req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
					CatalogBookId: new(catID2.String()),
					Title:         "Good Strategy Bad Strategy",
					Author:        "Richard Rumelt",
				})
				req.Header().Set("Authorization", "Bearer "+tokA)
				_, errs[i] = bookClient.SuggestSkills(t.Context(), req)
			})
		}
		wg.Wait()
		for i := range n {
			if errs[i] != nil {
				t.Fatalf("concurrent SuggestSkills[%d]: %v", i, errs[i])
			}
		}
		if got := suggester.calls.Load() - before; got != 1 {
			t.Fatalf("concurrent cache misses issued %d Gemini calls, want 1", got)
		}

		var afterLedger int
		if err := db.WithTenantTx(t.Context(), pool, userA, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(),
				"SELECT count(*) FROM usage_ledger WHERE user_id = $1 AND operation = 'suggest_skills'",
				userA.String(),
			).Scan(&afterLedger)
		}); err != nil {
			t.Fatalf("count usage_ledger after concurrent misses: %v", err)
		}
		if got := afterLedger - beforeLedger; got != 1 {
			t.Fatalf("concurrent cache misses recorded %d usage_ledger rows, want 1", got)
		}
	})

	t.Run("suggests skills for manual entry without catalog_book_id", func(t *testing.T) {
		before := suggester.calls.Load()
		req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
			Title:  "Manual Uncataloged Book",
			Author: "Jane Doe",
		})
		req.Header().Set("Authorization", "Bearer "+tokA)
		resp, err := bookClient.SuggestSkills(t.Context(), req)
		if err != nil {
			t.Fatalf("manual SuggestSkills: %v", err)
		}
		if resp.Msg.GetCached() || len(resp.Msg.GetSkills()) == 0 {
			t.Fatalf("manual resp = %+v", resp.Msg)
		}
		if suggester.calls.Load() != before+1 {
			t.Fatalf("expected 1 Gemini call for manual book")
		}
	})

	invalidSuggestCases := []struct {
		name string
		req  *reflectionreadv1.SuggestSkillsRequest
	}{
		{name: "empty title", req: &reflectionreadv1.SuggestSkillsRequest{Author: "Author"}},
		{name: "empty author", req: &reflectionreadv1.SuggestSkillsRequest{Title: "Title"}},
		{name: "malformed catalog_book_id", req: &reflectionreadv1.SuggestSkillsRequest{CatalogBookId: new("not-a-uuid"), Title: "Title", Author: "Author"}},
		{name: "more than 20 subjects", req: &reflectionreadv1.SuggestSkillsRequest{
			Title:    "Title",
			Author:   "Author",
			Subjects: []string{"1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "20", "21"},
		}},
	}
	for _, tc := range invalidSuggestCases {
		t.Run("SuggestSkills rejects "+tc.name, func(t *testing.T) {
			req := connect.NewRequest(tc.req)
			req.Header().Set("Authorization", "Bearer "+tokA)
			_, err := bookClient.SuggestSkills(t.Context(), req)
			if got := connect.CodeOf(err); got != connect.CodeInvalidArgument {
				t.Fatalf("code = %v (err=%v), want CodeInvalidArgument", got, err)
			}
		})
	}
}

func TestSuggestSkillsDailyCostCircuitBreakerAndAccounting(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()
	breakerDay := time.Date(2098, time.May, 12, 12, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", time.Hour, func() time.Time { return breakerDay })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	userA := uuid.NewV7()
	spender := uuid.NewV7()
	cachedCatID := uuid.NewV7()
	for _, uid := range []uuid.UUID{userA, spender} {
		err := db.WithTenantWriteTx(ctx, pool, uid, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Skill Reader', $2)", uid.String(), breakerDay)
			return execErr
		})
		if err != nil {
			t.Fatalf("seed user %s: %v", uid, err)
		}
		t.Cleanup(func() {
			cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanCtx, pool, uid, func(tx pgx.Tx) error {
				_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", uid.String())
				return nil
			})
		})
	}
	t.Cleanup(func() {
		cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, _ = pool.Exec(cleanCtx, "DELETE FROM books_catalog WHERE id = $1", cachedCatID.String())
	})
	if _, err := pool.Exec(ctx,
		"INSERT INTO books_catalog (id, title, author, suggested_skills) VALUES ($1, 'Cached Book', 'Author', ARRAY['Leadership', 'Strategy', 'Focus'])",
		cachedCatID.String(),
	); err != nil {
		t.Fatalf("seed cached catalog book: %v", err)
	}

	suggester := &stubSkillSuggester{
		result: &books.SkillSuggestResult{
			Skills:       []string{"Systems Thinking", "Decision Making", "Strategy"},
			Model:        books.DefaultSkillModel,
			InputTokens:  500,
			OutputTokens: 30,
		},
	}

	meSvc := me.NewService(&me.ServiceConfig{Pool: pool, Now: func() time.Time { return breakerDay }})
	bookSvc := books.NewService(&books.ServiceConfig{
		Pool:                   pool,
		Suggester:              suggester,
		DailyAICostLimitMicros: 20_000,
		Now:                    func() time.Time { return breakerDay },
	})

	h := server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		books.RegisterConnectRoutes(mux, bookSvc, signer, meSvc, nil)
	})
	ts := httptest.NewUnstartedServer(h)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	tokA, err := signer.Issue(userA)
	if err != nil {
		t.Fatalf("Issue tokA: %v", err)
	}
	client := reflectionreadv1connect.NewBookServiceClient(newH2CClient(), ts.URL, connect.WithGRPC())

	// Before daily limit is reached, SuggestSkills calls Gemini and writes positive cost_micros.
	req1 := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
		Title:  "Uncached Strategy Book",
		Author: "Author One",
	})
	req1.Header().Set("Authorization", "Bearer "+tokA)
	if _, err := client.SuggestSkills(ctx, req1); err != nil {
		t.Fatalf("SuggestSkills before cap: %v", err)
	}

	var recordedCost int64
	if err := db.WithTenantTx(ctx, pool, userA, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx,
			"SELECT COALESCE(SUM(cost_micros), 0) FROM usage_ledger WHERE operation = 'suggest_skills'",
		).Scan(&recordedCost)
	}); err != nil {
		t.Fatalf("query suggest_skills cost_micros: %v", err)
	}
	if recordedCost <= 0 {
		t.Fatalf("suggest_skills cost_micros = %d, want > 0", recordedCost)
	}

	// Exhaust daily global spend via another tenant.
	err = db.WithTenantWriteTx(ctx, pool, spender, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(ctx,
			`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
			 VALUES ($1, $2, 'skills-breaker-1', 'reflect', 'gemini-4-hydrogen', 20000, $3)`,
			uuid.NewV7().String(), spender.String(), breakerDay,
		)
		return execErr
	})
	if err != nil {
		t.Fatalf("seed daily spend: %v", err)
	}

	// Cache miss must return CodeUnavailable without calling Gemini again.
	callsBefore := suggester.calls.Load()
	reqMiss := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
		Title:  "Blocked Uncached Book",
		Author: "Author Two",
	})
	reqMiss.Header().Set("Authorization", "Bearer "+tokA)
	_, err = client.SuggestSkills(ctx, reqMiss)
	if got := connect.CodeOf(err); got != connect.CodeUnavailable {
		t.Fatalf("SuggestSkills under daily breaker code = %v (err=%v), want CodeUnavailable", got, err)
	}
	if suggester.calls.Load() != callsBefore {
		t.Fatalf("suggester calls increased under daily breaker: got %d, want %d", suggester.calls.Load(), callsBefore)
	}

	// Globally cached books_catalog.suggested_skills still succeeds without calling Gemini.
	reqCached := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{
		CatalogBookId: new(cachedCatID.String()),
		Title:         "Cached Book",
		Author:        "Author",
	})
	reqCached.Header().Set("Authorization", "Bearer "+tokA)
	respCached, err := client.SuggestSkills(ctx, reqCached)
	if err != nil {
		t.Fatalf("SuggestSkills cached under breaker: %v", err)
	}
	if !respCached.Msg.GetCached() || len(respCached.Msg.GetSkills()) != 3 {
		t.Fatalf("unexpected cached response: %+v", respCached.Msg)
	}
}
