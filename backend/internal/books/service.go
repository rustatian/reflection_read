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
	"net/http"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"golang.org/x/sync/singleflight"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

const (
	// DefaultSearchCacheTTL is the 24-hour TTL for book_search_cache entries.
	DefaultSearchCacheTTL = 24 * time.Hour

	defaultSearchLimit    = 10
	maxSearchLimit        = 20
	minSearchQueryLength  = 2
	maxSearchQueryLength  = 200
	maxBookTitleLength    = 300
	maxBookAuthorLength   = 200
	maxSuggestSubjects    = 20
	maxSubjectLength      = 100
	singleflightTimeout   = 15 * time.Second
	coverCacheTimeout     = 20 * time.Second
	skillSuggestTimeout   = 20 * time.Second
	normalizedCoverMIME   = "image/jpeg"
	normalizedCoverSuffix = ".jpg"

	// Conservative microdollar rates per 1M tokens for gemini-3.5-flash-lite skill suggestions.
	skillInputMicrosPerMillionTokens  int64 = 100_000
	skillOutputMicrosPerMillionTokens int64 = 400_000
)

var (
	// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
	ErrInvalidInput = errors.New("invalid input")
	// ErrCatalogBookNotFound marks a missing books_catalog row.
	ErrCatalogBookNotFound = errors.New("catalog book not found")
)

// CoverWriter writes normalized catalog covers to GCS and builds their public HTTPS URLs.
type CoverWriter interface {
	WriteImmutableObject(ctx context.Context, objectKey, contentType string, data []byte) error
	PublicURL(objectKey string) string
}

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

// SuggestSkillsInput holds parameters for generating or reading cached skill tags.
type SuggestSkillsInput struct {
	CatalogBookID *string
	Title         string
	Author        string
	Subjects      []string
}

// SuggestSkillsOutput holds the suggested skill tags and whether they were served from global cache.
type SuggestSkillsOutput struct {
	Skills []string
	Cached bool
}

// ServiceConfig wires dependencies for the book catalog service.
type ServiceConfig struct {
	Pool                   *pgxpool.Pool
	Provider               BookProvider
	Covers                 CoverWriter
	CoverHTTPClient        *http.Client
	Suggester              SkillSuggester
	SearchCacheTTL         time.Duration
	DailyAICostLimitMicros int64
	Now                    func() time.Time
	Logger                 *slog.Logger
}

// Service coordinates book search caching, ISBNdb coalescing, on-add cover caching, and Gemini skill suggestions.
type Service struct {
	pool                 *pgxpool.Pool
	provider             BookProvider
	covers               CoverWriter
	coverHTTPClient      *http.Client
	suggester            SkillSuggester
	searchCacheTTL       time.Duration
	dailyCostLimitMicros int64
	now                  func() time.Time
	logger               *slog.Logger

	searchGroup singleflight.Group
	coverGroup  singleflight.Group
	skillGroup  singleflight.Group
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
	dailyLimit := cfg.DailyAICostLimitMicros
	if dailyLimit <= 0 {
		dailyLimit = db.DefaultDailyAICostLimitMicros
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.Default()
	}
	coverClient := cfg.CoverHTTPClient
	if coverClient == nil {
		coverClient = newSafeCoverHTTPClient()
	}

	return &Service{
		pool:                 cfg.Pool,
		provider:             cfg.Provider,
		covers:               cfg.Covers,
		coverHTTPClient:      coverClient,
		suggester:            cfg.Suggester,
		searchCacheTTL:       cacheTTL,
		dailyCostLimitMicros: dailyLimit,
		now:                  nowFn,
		logger:               logger,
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
		s.writeSearchCacheBestEffort(ctx, normalized.cacheHash, normalized.cacheKey, local, now)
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

// EnsureCatalogCover fetches, validates, normalizes to 400px JPEG, and writes a catalog book cover
// to GCS once when a user adds the book to their library.
func (s *Service) EnsureCatalogCover(ctx context.Context, catalogBookID uuid.UUID) (string, error) {
	if s.pool == nil || s.covers == nil {
		return "", errors.New("catalog cover caching dependencies are not configured")
	}
	if catalogBookID == uuid.Nil() {
		return "", fmt.Errorf("%w: catalog_book_id is required", ErrInvalidInput)
	}

	idStr := catalogBookID.String()
	fields, err := s.loadCatalogCoverFields(ctx, idStr)
	if err != nil {
		return "", err
	}
	if fields.coverKey != nil && *fields.coverKey != "" {
		return s.covers.PublicURL(*fields.coverKey), nil
	}
	if fields.sourceURL == nil || *fields.sourceURL == "" {
		return "", nil
	}

	resultCh := s.coverGroup.DoChan(idStr, func() (any, error) {
		sfCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), coverCacheTimeout)
		defer cancel()

		latest, loadErr := s.loadCatalogCoverFields(sfCtx, idStr)
		if loadErr != nil {
			return "", loadErr
		}
		if latest.coverKey != nil && *latest.coverKey != "" {
			return s.covers.PublicURL(*latest.coverKey), nil
		}
		if latest.sourceURL == nil || *latest.sourceURL == "" {
			return "", nil
		}

		normalizedBytes, fetchErr := fetchAndNormalizeCover(sfCtx, s.coverHTTPClient, *latest.sourceURL)
		if fetchErr != nil {
			return "", fetchErr
		}

		objectKey := "covers/" + idStr + normalizedCoverSuffix
		if writeErr := s.covers.WriteImmutableObject(sfCtx, objectKey, normalizedCoverMIME, normalizedBytes); writeErr != nil {
			return "", fmt.Errorf("store catalog cover: %w", writeErr)
		}

		if _, execErr := s.pool.Exec(sfCtx,
			"UPDATE books_catalog SET cover_gcs_key = $2 WHERE id = $1 AND cover_gcs_key IS NULL",
			idStr, objectKey,
		); execErr != nil {
			return "", fmt.Errorf("persist catalog cover key: %w", execErr)
		}

		return s.covers.PublicURL(objectKey), nil
	})

	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case res := <-resultCh:
		if res.Err != nil {
			return "", res.Err
		}
		return res.Val.(string), nil
	}
}

// SuggestSkills returns 3 to 4 clean skill tags, cached globally on books_catalog.suggested_skills
// when catalog_book_id is provided and recorded in usage_ledger on Gemini cache misses.
func (s *Service) SuggestSkills(ctx context.Context, userID uuid.UUID, input *SuggestSkillsInput) (*SuggestSkillsOutput, error) {
	if s.pool == nil {
		return nil, errors.New("book service database pool is not configured")
	}

	validated, err := validateSuggestSkillsInput(input)
	if err != nil {
		return nil, err
	}

	if validated.catalogBookID != "" {
		cachedSkills, err := s.loadCatalogSuggestedSkills(ctx, validated.catalogBookID)
		if err != nil {
			return nil, err
		}
		if len(cachedSkills) > 0 {
			return &SuggestSkillsOutput{Skills: cachedSkills, Cached: true}, nil
		}
	}

	if s.suggester == nil {
		return nil, errors.New("skill suggester is not configured")
	}

	resultCh := s.skillGroup.DoChan(validated.coalesceKey, func() (any, error) {
		sfCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), skillSuggestTimeout)
		defer cancel()

		if validated.catalogBookID != "" {
			cachedSkills, loadErr := s.loadCatalogSuggestedSkills(sfCtx, validated.catalogBookID)
			if loadErr != nil {
				return nil, loadErr
			}
			if len(cachedSkills) > 0 {
				return &SuggestSkillsOutput{Skills: cachedSkills, Cached: true}, nil
			}
		}

		if err := db.CheckDailyAICostLimit(sfCtx, s.pool, s.now().UTC(), s.dailyCostLimitMicros); err != nil {
			return nil, err
		}

		res, suggestErr := s.suggester.SuggestSkills(sfCtx, &SkillSuggestInput{
			Title:    validated.title,
			Author:   validated.author,
			Subjects: validated.subjects,
		})
		if suggestErr != nil {
			return nil, suggestErr
		}

		skills := normalizeSuggestedSkills(res.Skills)
		if len(skills) == 0 {
			return nil, errors.New("skill suggester returned empty skills")
		}

		if validated.catalogBookID != "" {
			if _, execErr := s.pool.Exec(sfCtx,
				`UPDATE books_catalog
				 SET suggested_skills = $2
				 WHERE id = $1 AND cardinality(suggested_skills) = 0`,
				validated.catalogBookID, skills,
			); execErr != nil {
				return nil, fmt.Errorf("cache catalog suggested skills: %w", execErr)
			}
		}

		// Record usage once inside singleflight so concurrent misses and leader cancellations still account for Gemini calls.
		if userID != uuid.Nil() {
			s.recordSkillUsageBestEffort(sfCtx, userID, cmp.Or(res.Model, DefaultSkillModel), res.InputTokens, res.OutputTokens)
		}

		return &SuggestSkillsOutput{Skills: skills, Cached: false}, nil
	})

	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case res := <-resultCh:
		if res.Err != nil {
			return nil, res.Err
		}
		return res.Val.(*SuggestSkillsOutput), nil
	}
}

type normalizedSearch struct {
	query     string
	isbn      string
	limit     int
	cacheKey  string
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
			cacheKey:  key,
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
		cacheKey:  key,
		cacheHash: sha256HexString(key),
	}, nil
}

type validatedSuggestSkills struct {
	catalogBookID string
	title         string
	author        string
	subjects      []string
	coalesceKey   string
}

func validateSuggestSkillsInput(input *SuggestSkillsInput) (*validatedSuggestSkills, error) {
	if input == nil {
		return nil, fmt.Errorf("%w: title and author are required", ErrInvalidInput)
	}

	title := strings.TrimSpace(input.Title)
	if n := utf8.RuneCountInString(title); n < 1 || n > maxBookTitleLength {
		return nil, fmt.Errorf("%w: title must be between 1 and %d characters", ErrInvalidInput, maxBookTitleLength)
	}

	author := strings.TrimSpace(input.Author)
	if n := utf8.RuneCountInString(author); n < 1 || n > maxBookAuthorLength {
		return nil, fmt.Errorf("%w: author must be between 1 and %d characters", ErrInvalidInput, maxBookAuthorLength)
	}

	if len(input.Subjects) > maxSuggestSubjects {
		return nil, fmt.Errorf("%w: subjects must contain at most %d items", ErrInvalidInput, maxSuggestSubjects)
	}
	subjects := make([]string, 0, len(input.Subjects))
	for _, raw := range input.Subjects {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		if utf8.RuneCountInString(trimmed) > maxSubjectLength {
			return nil, fmt.Errorf("%w: each subject must be at most %d characters", ErrInvalidInput, maxSubjectLength)
		}
		subjects = append(subjects, trimmed)
	}

	var catalogID string
	if input.CatalogBookID != nil && strings.TrimSpace(*input.CatalogBookID) != "" {
		uid, err := uuid.Parse(strings.TrimSpace(*input.CatalogBookID))
		if err != nil || uid == uuid.Nil() {
			return nil, fmt.Errorf("%w: catalog_book_id must be a valid UUID", ErrInvalidInput)
		}
		catalogID = uid.String()
	}

	coalesceKey := "skills:id:" + catalogID
	if catalogID == "" {
		coalesceKey = "skills:meta:" + sha256HexString(strings.ToLower(title)+"\x00"+strings.ToLower(author)+"\x00"+strings.Join(subjects, "|"))
	}

	return &validatedSuggestSkills{
		catalogBookID: catalogID,
		title:         title,
		author:        author,
		subjects:      subjects,
		coalesceKey:   coalesceKey,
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

	s.writeSearchCacheBestEffort(ctx, req.cacheHash, req.cacheKey, catalogBooks, now)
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

func (s *Service) writeSearchCacheBestEffort(ctx context.Context, queryHash, queryText string, books []*CatalogBook, now time.Time) {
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
		`INSERT INTO book_search_cache (query_hash, query_text, results, created_at, expires_at)
		 VALUES ($1, $2, $3::jsonb, $4, $5)
		 ON CONFLICT (query_hash) DO UPDATE
		 SET query_text = EXCLUDED.query_text,
		     results = EXCLUDED.results,
		     created_at = EXCLUDED.created_at,
		     expires_at = EXCLUDED.expires_at`,
		queryHash, queryText, string(payload), now, expiresAt,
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

type catalogCoverFields struct {
	coverKey  *string
	sourceURL *string
}

func (s *Service) loadCatalogCoverFields(ctx context.Context, catalogBookID string) (catalogCoverFields, error) {
	var fields catalogCoverFields
	err := s.pool.QueryRow(ctx,
		"SELECT cover_gcs_key, source_cover_url FROM books_catalog WHERE id = $1",
		catalogBookID,
	).Scan(&fields.coverKey, &fields.sourceURL)
	if errors.Is(err, pgx.ErrNoRows) {
		return catalogCoverFields{}, ErrCatalogBookNotFound
	}
	if err != nil {
		return catalogCoverFields{}, fmt.Errorf("load catalog cover fields: %w", err)
	}
	return fields, nil
}

func (s *Service) loadCatalogSuggestedSkills(ctx context.Context, catalogBookID string) ([]string, error) {
	var skills []string
	err := s.pool.QueryRow(ctx,
		"SELECT suggested_skills FROM books_catalog WHERE id = $1",
		catalogBookID,
	).Scan(&skills)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrCatalogBookNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("load catalog suggested skills: %w", err)
	}
	return skills, nil
}

func (s *Service) recordSkillUsageBestEffort(ctx context.Context, userID uuid.UUID, model string, inputTokens, outputTokens int32) {
	costMicros := estimateSkillCostMicros(inputTokens, outputTokens)
	now := s.now().UTC()
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(ctx,
			`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, input_tokens, output_tokens, cost_micros, created_at)
			 VALUES ($1, $2, $3, 'suggest_skills', $4, $5, $6, $7, $8)`,
			uuid.NewV7().String(), userID.String(), "suggest-skills:"+uuid.NewV7().String(), model,
			max(0, inputTokens), max(0, outputTokens), costMicros, now,
		)
		return execErr
	})
	if err != nil {
		s.logger.WarnContext(ctx, "record suggest_skills usage_ledger failed", slog.String("error", err.Error()))
	}
}

func estimateSkillCostMicros(inputTokens, outputTokens int32) int64 {
	var total int64
	if inputTokens > 0 {
		total += (int64(inputTokens)*skillInputMicrosPerMillionTokens + 999_999) / 1_000_000
	}
	if outputTokens > 0 {
		total += (int64(outputTokens)*skillOutputMicrosPerMillionTokens + 999_999) / 1_000_000
	}
	return total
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
	if coverKey != nil && *coverKey != "" && s.covers != nil {
		b.CoverURL = new(s.covers.PublicURL(*coverKey))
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
