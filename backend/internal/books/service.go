// Package books implements shared book catalog search, ISBNdb coalescing, and 24-hour query caching.
package books

import (
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json/v2"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"golang.org/x/sync/singleflight"
)

const (
	// DefaultSearchCacheTTL is the 24-hour TTL for book_search_cache entries.
	DefaultSearchCacheTTL = 24 * time.Hour

	defaultSearchLimit   = 10
	maxSearchLimit       = 20
	minSearchQueryLength = 2
	maxSearchQueryLength = 200
	singleflightTimeout  = 15 * time.Second
)

// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
var ErrInvalidInput = errors.New("invalid input")

// SearchBooksInput holds parameters for catalog and upstream book search.
type SearchBooksInput struct {
	Query string
	ISBN  *string
	Limit int
}

// CatalogBook represents a shared books_catalog entry returned by SearchBooks.
type CatalogBook struct {
	ID              string
	ISBN13          *string
	ISBN10          *string
	Title           string
	Author          string
	PublishedYear   *int32
	PageCount       *int32
	CoverURL        *string
	SuggestedSkills []string
}

// ServiceConfig wires dependencies for the book catalog service.
type ServiceConfig struct {
	Pool                *pgxpool.Pool
	Provider            BookProvider
	CatalogCoversBucket string
	SearchCacheTTL      time.Duration
	Now                 func() time.Time
	Logger              *slog.Logger
}

// Service coordinates book search caching and ISBNdb coalescing.
type Service struct {
	pool                *pgxpool.Pool
	provider            BookProvider
	catalogCoversBucket string
	searchCacheTTL      time.Duration
	now                 func() time.Time
	logger              *slog.Logger

	searchGroup singleflight.Group
}

// NewService constructs a book catalog Service with safe defaults.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
	}

	cacheTTL := cfg.SearchCacheTTL
	if cacheTTL <= 0 {
		cacheTTL = DefaultSearchCacheTTL
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	return &Service{
		pool:                cfg.Pool,
		provider:            cfg.Provider,
		catalogCoversBucket: strings.Trim(strings.TrimSpace(cfg.CatalogCoversBucket), "/"),
		searchCacheTTL:      cacheTTL,
		now:                 nowFn,
		logger:              cmp.Or(cfg.Logger, slog.Default()),
	}
}

// SearchBooks checks 24-hour book_search_cache and local books_catalog (exact ISBN or pg_trgm)
// before coalescing an upstream BookProvider lookup via singleflight.
// SearchBooks never fetches or stores cover images.
func (s *Service) SearchBooks(ctx context.Context, input *SearchBooksInput) ([]*CatalogBook, error) {
	if s.pool == nil {
		return nil, errors.New("book service database pool is not configured")
	}

	normalized, err := validateSearchInput(input)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	cached, hit, err := s.lookupSearchCache(ctx, normalized.cacheHash, now, normalized.limit)
	if err != nil {
		return nil, err
	}
	if hit {
		return cached, nil
	}

	local, hit, err := s.lookupLocalCatalog(ctx, normalized)
	if err != nil {
		return nil, err
	}
	if hit {
		s.writeSearchCacheBestEffort(ctx, normalized.cacheHash, local, now)
		if len(local) > normalized.limit {
			return local[:normalized.limit], nil
		}
		return local, nil
	}

	if s.provider == nil {
		return nil, ErrProviderUnavailable
	}

	resultCh := s.searchGroup.DoChan(normalized.cacheHash, func() (any, error) {
		sfCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), singleflightTimeout)
		defer cancel()
		return s.resolveUpstreamSearch(sfCtx, normalized)
	})

	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case res := <-resultCh:
		if res.Err != nil {
			return nil, res.Err
		}
		all := res.Val.([]*CatalogBook)
		if len(all) > normalized.limit {
			return all[:normalized.limit], nil
		}
		return all, nil
	}
}

type normalizedSearch struct {
	query     string
	isbn      string
	limit     int
	cacheHash string
}

func validateSearchInput(input *SearchBooksInput) (*normalizedSearch, error) {
	if input == nil {
		return nil, fmt.Errorf("%w: query or isbn is required", ErrInvalidInput)
	}

	limit := cmp.Or(input.Limit, defaultSearchLimit)
	if limit < 1 || limit > maxSearchLimit {
		return nil, fmt.Errorf("%w: limit must be between 1 and %d", ErrInvalidInput, maxSearchLimit)
	}

	if input.ISBN != nil && strings.TrimSpace(*input.ISBN) != "" {
		rawISBN := *input.ISBN
		var canonical string
		if p := normalizeISBN13(rawISBN); p != nil {
			canonical = *p
		} else if p := normalizeISBN10(rawISBN); p != nil {
			canonical = *p
		} else {
			return nil, fmt.Errorf("%w: isbn must be a valid ISBN-10 or ISBN-13", ErrInvalidInput)
		}
		key := "isbn:" + canonical
		return &normalizedSearch{
			isbn:      canonical,
			limit:     limit,
			cacheHash: sha256HexString(key),
		}, nil
	}

	trimmed := collapseSpaces(input.Query)
	n := utf8.RuneCountInString(trimmed)
	if n < minSearchQueryLength || n > maxSearchQueryLength {
		return nil, fmt.Errorf("%w: query must be between %d and %d characters", ErrInvalidInput, minSearchQueryLength, maxSearchQueryLength)
	}

	key := "q:" + strings.ToLower(trimmed)
	return &normalizedSearch{
		query:     trimmed,
		limit:     limit,
		cacheHash: sha256HexString(key),
	}, nil
}

func (s *Service) resolveUpstreamSearch(ctx context.Context, req *normalizedSearch) ([]*CatalogBook, error) {
	now := s.now().UTC()
	cached, hit, err := s.lookupSearchCache(ctx, req.cacheHash, now, maxSearchLimit)
	if err != nil {
		return nil, err
	}
	if hit {
		return cached, nil
	}

	rawBooks, err := s.fetchProviderBooks(ctx, req)
	if err != nil {
		return nil, err
	}

	catalogBooks := make([]*CatalogBook, 0, len(rawBooks))
	for _, pb := range rawBooks {
		book, upsertErr := s.upsertCatalogBook(ctx, pb)
		if upsertErr != nil {
			return nil, upsertErr
		}
		catalogBooks = append(catalogBooks, book)
	}

	s.writeSearchCacheBestEffort(ctx, req.cacheHash, catalogBooks, now)
	return catalogBooks, nil
}

func (s *Service) fetchProviderBooks(ctx context.Context, req *normalizedSearch) ([]*ProviderBook, error) {
	if req.isbn != "" {
		one, err := s.provider.LookupISBN(ctx, req.isbn)
		if err != nil || one == nil {
			return nil, err
		}
		return []*ProviderBook{one}, nil
	}
	return s.provider.Search(ctx, req.query, maxSearchLimit)
}

func (s *Service) lookupSearchCache(ctx context.Context, queryHash string, now time.Time, limit int) ([]*CatalogBook, bool, error) {
	var rawResults []byte
	err := s.pool.QueryRow(ctx,
		"SELECT results FROM book_search_cache WHERE query_hash = $1 AND expires_at > $2",
		queryHash, now,
	).Scan(&rawResults)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, fmt.Errorf("read book_search_cache: %w", err)
	}

	var ids []string
	if err := json.Unmarshal(rawResults, &ids); err != nil {
		s.logger.WarnContext(ctx, "ignoring corrupt book_search_cache entry", slog.String("error", err.Error()))
		return nil, false, nil
	}
	if len(ids) == 0 {
		return []*CatalogBook{}, true, nil
	}
	if len(ids) > limit {
		ids = ids[:limit]
	}

	books, err := s.loadCatalogBooksByIDs(ctx, ids)
	if err != nil {
		return nil, false, err
	}
	if len(books) == 0 {
		return nil, false, nil
	}
	return books, true, nil
}

func (s *Service) writeSearchCacheBestEffort(ctx context.Context, queryHash string, books []*CatalogBook, now time.Time) {
	ids := make([]string, 0, len(books))
	for _, b := range books {
		ids = append(ids, b.ID)
	}
	payload, err := json.Marshal(ids)
	if err != nil {
		s.logger.WarnContext(ctx, "marshal book_search_cache payload failed", slog.String("error", err.Error()))
		return
	}

	expiresAt := now.Add(s.searchCacheTTL)
	if _, err := s.pool.Exec(ctx,
		`INSERT INTO book_search_cache (query_hash, results, created_at, expires_at)
		 VALUES ($1, $2::jsonb, $3, $4)
		 ON CONFLICT (query_hash) DO UPDATE
		 SET results = EXCLUDED.results,
		     created_at = EXCLUDED.created_at,
		     expires_at = EXCLUDED.expires_at`,
		queryHash, string(payload), now, expiresAt,
	); err != nil {
		s.logger.WarnContext(ctx, "write book_search_cache failed", slog.String("error", err.Error()))
	}
}

func (s *Service) lookupLocalCatalog(ctx context.Context, req *normalizedSearch) ([]*CatalogBook, bool, error) {
	if req.isbn != "" {
		rows, err := s.pool.Query(ctx,
			`SELECT id::text, isbn13, isbn10, title, author, published_year, page_count, cover_gcs_key, source_cover_url, suggested_skills
			 FROM books_catalog
			 WHERE isbn13 = $1 OR isbn10 = $1
			 LIMIT 1`,
			req.isbn,
		)
		if err != nil {
			return nil, false, fmt.Errorf("query books_catalog by isbn: %w", err)
		}
		defer rows.Close()
		books, err := s.scanCatalogBooks(rows)
		return books, len(books) > 0, err
	}

	// Load up to maxSearchLimit so writing to limit-agnostic book_search_cache never truncates larger follow-up requests.
	rows, err := s.pool.Query(ctx,
		`SELECT id::text, isbn13, isbn10, title, author, published_year, page_count, cover_gcs_key, source_cover_url, suggested_skills
		 FROM books_catalog
		 WHERE title % $1 OR author % $1
		 ORDER BY GREATEST(similarity(title, $1), similarity(author, $1)) DESC, updated_at DESC
		 LIMIT $2`,
		req.query, maxSearchLimit,
	)
	if err != nil {
		return nil, false, fmt.Errorf("query books_catalog: %w", err)
	}
	defer rows.Close()

	books, err := s.scanCatalogBooks(rows)
	return books, len(books) > 0, err
}

func (s *Service) loadCatalogBooksByIDs(ctx context.Context, ids []string) ([]*CatalogBook, error) {
	rows, err := s.pool.Query(ctx,
		`SELECT id::text, isbn13, isbn10, title, author, published_year, page_count, cover_gcs_key, source_cover_url, suggested_skills
		 FROM books_catalog
		 WHERE id = ANY($1::uuid[])`,
		ids,
	)
	if err != nil {
		return nil, fmt.Errorf("load catalog books by ids: %w", err)
	}
	defer rows.Close()

	loaded, err := s.scanCatalogBooks(rows)
	if err != nil {
		return nil, err
	}

	byID := make(map[string]*CatalogBook, len(loaded))
	for _, b := range loaded {
		byID[b.ID] = b
	}
	ordered := make([]*CatalogBook, 0, len(ids))
	for _, id := range ids {
		if b, ok := byID[id]; ok {
			ordered = append(ordered, b)
		}
	}
	return ordered, nil
}

func (s *Service) upsertCatalogBook(ctx context.Context, pb *ProviderBook) (*CatalogBook, error) {
	newID := uuid.NewV7().String()
	provider := cmp.Or(pb.Provider, providerNameISBNdb)

	if pb.ISBN13 != nil {
		row := s.pool.QueryRow(ctx,
			`INSERT INTO books_catalog (id, isbn13, isbn10, title, author, published_year, page_count, source_cover_url, provider, provider_book_id)
			 VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, NULLIF($10, ''))
			 ON CONFLICT (isbn13) DO UPDATE
			 SET isbn10 = COALESCE(books_catalog.isbn10, EXCLUDED.isbn10),
			     published_year = COALESCE(books_catalog.published_year, EXCLUDED.published_year),
			     page_count = COALESCE(books_catalog.page_count, EXCLUDED.page_count),
			     source_cover_url = COALESCE(books_catalog.source_cover_url, EXCLUDED.source_cover_url)
			 RETURNING id::text, isbn13, isbn10, title, author, published_year, page_count, cover_gcs_key, source_cover_url, suggested_skills`,
			newID, pb.ISBN13, pb.ISBN10, pb.Title, pb.Author, pb.PublishedYear, pb.PageCount, pb.SourceCoverURL, provider, pb.ProviderBookID,
		)
		return s.scanCatalogBookRow(row)
	}

	if pb.ISBN10 != nil {
		existing, err := s.scanCatalogBookRow(s.pool.QueryRow(ctx,
			`SELECT id::text, isbn13, isbn10, title, author, published_year, page_count, cover_gcs_key, source_cover_url, suggested_skills
			 FROM books_catalog
			 WHERE isbn10 = $1
			 LIMIT 1`,
			*pb.ISBN10,
		))
		if err == nil {
			return existing, nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return nil, fmt.Errorf("lookup catalog book by isbn10: %w", err)
		}
	}

	row := s.pool.QueryRow(ctx,
		`INSERT INTO books_catalog (id, isbn13, isbn10, title, author, published_year, page_count, source_cover_url, provider, provider_book_id)
		 VALUES ($1, NULL, $2, $3, $4, $5, $6, $7, $8, NULLIF($9, ''))
		 RETURNING id::text, isbn13, isbn10, title, author, published_year, page_count, cover_gcs_key, source_cover_url, suggested_skills`,
		newID, pb.ISBN10, pb.Title, pb.Author, pb.PublishedYear, pb.PageCount, pb.SourceCoverURL, provider, pb.ProviderBookID,
	)
	return s.scanCatalogBookRow(row)
}

func (s *Service) scanCatalogBooks(rows pgx.Rows) ([]*CatalogBook, error) {
	var out []*CatalogBook
	for rows.Next() {
		b, err := s.scanCatalogBookRow(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate catalog books: %w", err)
	}
	return out, nil
}

func (s *Service) scanCatalogBookRow(row pgx.Row) (*CatalogBook, error) {
	b := new(CatalogBook)
	var (
		publishedYear *int16
		coverKey      *string
		sourceCover   *string
	)
	if err := row.Scan(
		&b.ID,
		&b.ISBN13,
		&b.ISBN10,
		&b.Title,
		&b.Author,
		&publishedYear,
		&b.PageCount,
		&coverKey,
		&sourceCover,
		&b.SuggestedSkills,
	); err != nil {
		return nil, err
	}
	if publishedYear != nil {
		b.PublishedYear = new(int32(*publishedYear))
	}
	if coverKey != nil && *coverKey != "" && s.catalogCoversBucket != "" {
		b.CoverURL = new("https://storage.googleapis.com/" + s.catalogCoversBucket + "/" + strings.TrimPrefix(*coverKey, "/"))
	} else if sourceCover != nil && *sourceCover != "" {
		b.CoverURL = sourceCover
	}
	return b, nil
}

func collapseSpaces(s string) string {
	return strings.Join(strings.Fields(s), " ")
}

func sha256HexString(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}
