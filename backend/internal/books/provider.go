package books

import (
	"cmp"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"golang.org/x/time/rate"
)

const (
	// DefaultISBNdbBaseURL is the ISBNdb v2 REST API endpoint.
	DefaultISBNdbBaseURL = "https://api2.isbndb.com"
	// DefaultISBNdbRateLimit enforces the ISBNdb Basic tier ceiling of 2 requests/second.
	DefaultISBNdbRateLimit rate.Limit = 2
	// DefaultISBNdbBurst allows a small burst matching the per-second rate ceiling.
	DefaultISBNdbBurst = 2

	isbndbHTTPTimeout    = 10 * time.Second
	maxISBNdbResponseLen = 2 << 20
	providerNameISBNdb   = "isbndb"
	unknownAuthorLabel   = "Unknown Author"
	minPublishedYear     = 1000
	maxPublishedYear     = 2100
)

var (
	// ErrRateLimited indicates upstream or local token-bucket rate limiting.
	ErrRateLimited = errors.New("book provider rate limited")
	// ErrProviderUnavailable indicates an upstream network or 5xx book provider failure.
	ErrProviderUnavailable = errors.New("book provider unavailable")
)

// ProviderBook is the normalized metadata returned by an upstream BookProvider.
type ProviderBook struct {
	Provider       string
	ProviderBookID string
	ISBN13         *string
	ISBN10         *string
	Title          string
	Author         string
	PublishedYear  *int32
	PageCount      *int32
	SourceCoverURL *string
	Subjects       []string
}

// BookProvider abstracts external book catalog search and ISBN lookup providers.
type BookProvider interface {
	Search(ctx context.Context, query string, limit int) ([]*ProviderBook, error)
	LookupISBN(ctx context.Context, isbn string) (*ProviderBook, error)
}

// ISBNdbConfig configures the ISBNdb v2 BookProvider adapter.
type ISBNdbConfig struct {
	APIKey     string
	BaseURL    string
	HTTPClient *http.Client
	RateLimit  rate.Limit
	Burst      int
}

// ISBNdbProvider queries ISBNdb v2 behind a token-bucket rate limiter.
type ISBNdbProvider struct {
	apiKey     string
	baseURL    string
	httpClient *http.Client
	limiter    *rate.Limiter
}

// NewISBNdbProvider validates cfg and creates a rate-limited ISBNdb BookProvider.
func NewISBNdbProvider(cfg *ISBNdbConfig) (*ISBNdbProvider, error) {
	if cfg == nil {
		return nil, errors.New("isbndb config is required")
	}

	apiKey := strings.TrimSpace(cfg.APIKey)
	if apiKey == "" {
		return nil, errors.New("isbndb api key is required")
	}

	baseURL := strings.TrimRight(cmp.Or(strings.TrimSpace(cfg.BaseURL), DefaultISBNdbBaseURL), "/")
	httpClient := cfg.HTTPClient
	if httpClient == nil {
		httpClient = &http.Client{Timeout: isbndbHTTPTimeout}
	}

	rateLimit := cfg.RateLimit
	if rateLimit <= 0 {
		rateLimit = DefaultISBNdbRateLimit
	}
	burst := cfg.Burst
	if burst <= 0 {
		burst = DefaultISBNdbBurst
	}

	return &ISBNdbProvider{
		apiKey:     apiKey,
		baseURL:    baseURL,
		httpClient: httpClient,
		limiter:    rate.NewLimiter(rateLimit, burst),
	}, nil
}

type isbndbBook struct {
	Title         string   `json:"title"`
	TitleLong     string   `json:"title_long"`
	ISBN          string   `json:"isbn"`
	ISBN10        string   `json:"isbn10"`
	ISBN13        string   `json:"isbn13"`
	Authors       []string `json:"authors"`
	DatePublished any      `json:"date_published"`
	PublishedDate any      `json:"published_date"`
	Pages         int      `json:"pages"`
	Image         string   `json:"image"`
	Subjects      []string `json:"subjects"`
}

// Search queries ISBNdb v2 /books/{query} respecting the configured token bucket.
func (p *ISBNdbProvider) Search(ctx context.Context, query string, limit int) ([]*ProviderBook, error) {
	if err := p.waitRateLimit(ctx); err != nil {
		return nil, err
	}

	endpoint := fmt.Sprintf("%s/books/%s?page=1&pageSize=%d", p.baseURL, url.PathEscape(query), limit)
	body, found, err := p.doGet(ctx, endpoint)
	if err != nil || !found {
		return nil, err
	}

	var payload struct {
		Books []isbndbBook `json:"books"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, fmt.Errorf("%w: decode isbndb search response: %w", ErrProviderUnavailable, err)
	}

	out := make([]*ProviderBook, 0, len(payload.Books))
	for i := range payload.Books {
		if converted := convertISBNdbBook(&payload.Books[i]); converted != nil {
			out = append(out, converted)
		}
	}
	return out, nil
}

// LookupISBN queries ISBNdb v2 /book/{isbn} respecting the configured token bucket.
func (p *ISBNdbProvider) LookupISBN(ctx context.Context, isbn string) (*ProviderBook, error) {
	if err := p.waitRateLimit(ctx); err != nil {
		return nil, err
	}

	endpoint := fmt.Sprintf("%s/book/%s", p.baseURL, url.PathEscape(isbn))
	body, found, err := p.doGet(ctx, endpoint)
	if err != nil || !found {
		return nil, err
	}

	var payload struct {
		Book *isbndbBook `json:"book"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, fmt.Errorf("%w: decode isbndb book response: %w", ErrProviderUnavailable, err)
	}
	if payload.Book == nil {
		return nil, nil
	}
	return convertISBNdbBook(payload.Book), nil
}

func (p *ISBNdbProvider) waitRateLimit(ctx context.Context) error {
	if err := p.limiter.Wait(ctx); err != nil {
		if errors.Is(err, context.Canceled) && ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("%w: %w", ErrRateLimited, err)
	}
	return nil
}

func (p *ISBNdbProvider) doGet(ctx context.Context, endpoint string) ([]byte, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, false, fmt.Errorf("build isbndb request: %w", err)
	}
	req.Header.Set("Authorization", p.apiKey)
	req.Header.Set("Accept", "application/json")

	resp, err := p.httpClient.Do(req)
	if err != nil {
		return nil, false, fmt.Errorf("%w: call isbndb: %w", ErrProviderUnavailable, err)
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxISBNdbResponseLen))
		_ = resp.Body.Close()
	}()

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxISBNdbResponseLen))
	if err != nil {
		return nil, false, fmt.Errorf("%w: read isbndb response: %w", ErrProviderUnavailable, err)
	}

	switch resp.StatusCode {
	case http.StatusOK:
		return body, true, nil
	case http.StatusNotFound:
		return nil, false, nil
	case http.StatusTooManyRequests:
		return nil, false, ErrRateLimited
	default:
		return nil, false, fmt.Errorf("%w: isbndb returned status %d", ErrProviderUnavailable, resp.StatusCode)
	}
}

func convertISBNdbBook(raw *isbndbBook) *ProviderBook {
	title := cmp.Or(strings.TrimSpace(raw.Title), strings.TrimSpace(raw.TitleLong))
	if title == "" {
		return nil
	}

	authors := make([]string, 0, len(raw.Authors))
	for _, a := range raw.Authors {
		if trimmed := strings.TrimSpace(a); trimmed != "" {
			authors = append(authors, trimmed)
		}
	}
	author := unknownAuthorLabel
	if len(authors) > 0 {
		author = strings.Join(authors, ", ")
	}

	isbn13 := normalizeISBN13(raw.ISBN13)
	isbn10 := normalizeISBN10(cmp.Or(raw.ISBN10, raw.ISBN))

	var yearPtr *int32
	if yr, ok := parsePublishedYear(raw.DatePublished, raw.PublishedDate); ok {
		yearPtr = new(yr)
	}

	var pagesPtr *int32
	if raw.Pages >= 1 {
		pagesPtr = new(int32(raw.Pages))
	}

	var coverPtr *string
	if coverURL := strings.TrimSpace(raw.Image); isHTTPURL(coverURL) {
		coverPtr = new(coverURL)
	}

	providerID := ""
	if isbn13 != nil {
		providerID = *isbn13
	} else if isbn10 != nil {
		providerID = *isbn10
	}

	return &ProviderBook{
		Provider:       providerNameISBNdb,
		ProviderBookID: providerID,
		ISBN13:         isbn13,
		ISBN10:         isbn10,
		Title:          title,
		Author:         author,
		PublishedYear:  yearPtr,
		PageCount:      pagesPtr,
		SourceCoverURL: coverPtr,
		Subjects:       raw.Subjects,
	}
}

func normalizeISBN13(raw string) *string {
	clean := cleanISBN(raw)
	if len(clean) != 13 {
		return nil
	}
	for i := range len(clean) {
		if clean[i] < '0' || clean[i] > '9' {
			return nil
		}
	}
	return new(clean)
}

func normalizeISBN10(raw string) *string {
	clean := cleanISBN(raw)
	if len(clean) != 10 {
		return nil
	}
	for i := range 9 {
		if clean[i] < '0' || clean[i] > '9' {
			return nil
		}
	}
	last := clean[9]
	if (last < '0' || last > '9') && last != 'X' {
		return nil
	}
	return new(clean)
}

func cleanISBN(raw string) string {
	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range strings.ToUpper(strings.TrimSpace(raw)) {
		if r == '-' || r == ' ' {
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

func parsePublishedYear(values ...any) (int32, bool) {
	for _, v := range values {
		switch val := v.(type) {
		case float64:
			yr := int32(val)
			if yr >= minPublishedYear && yr <= maxPublishedYear {
				return yr, true
			}
		case string:
			if yr, ok := extractFourDigitYear(val); ok {
				return yr, true
			}
		}
	}
	return 0, false
}

func extractFourDigitYear(s string) (int32, bool) {
	digits := 0
	start := 0
	for i := range len(s) {
		if s[i] >= '0' && s[i] <= '9' {
			if digits == 0 {
				start = i
			}
			digits++
			if digits == 4 {
				yr, err := strconv.Atoi(s[start : i+1])
				if err == nil && yr >= minPublishedYear && yr <= maxPublishedYear {
					return int32(yr), true
				}
				digits = 0
			}
			continue
		}
		digits = 0
	}
	return 0, false
}

func isHTTPURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && u.Host != "" && (u.Scheme == "https" || u.Scheme == "http")
}
