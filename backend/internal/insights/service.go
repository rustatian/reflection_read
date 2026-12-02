// Package insights computes reading totals, normalized themes, yearly timelines, and cached AI key insights.
package insights

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/library"
)

const (
	minTimelineYear = 2000
	maxTimelineYear = 2100
)

// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
var ErrInvalidInput = errors.New("invalid input")

// MediaSigner signs private user media download URLs for custom covers.
type MediaSigner interface {
	SignGetURL(ctx context.Context, objectKey string, expiresAt time.Time) (string, error)
}

// Totals holds aggregated reading counts for a selected period.
type Totals struct {
	Books            int32
	Pages            int32
	ActionsCompleted int32
}

// ThemeShare represents one case-insensitive skill theme with its normalized integer percentage.
type ThemeShare struct {
	SkillID    string
	Name       string
	Percentage int32
	BookCount  int32
}

// TimelineEntry represents one book entry on the user's yearly reading timeline.
type TimelineEntry struct {
	Year               int32
	Month              int32
	UserBookID         string
	Title              string
	Author             string
	CustomCoverGCSKey  *string
	CatalogCoverGCSKey *string
	SourceCoverURL     *string
	CoverURL           *string
	Skills             []string
	Status             string
	FinishedAt         *time.Time
}

// Snapshot represents a cached insight_snapshots row.
type Snapshot struct {
	ID          string
	Period      string
	Status      string
	KeyInsight  *string
	GeneratedAt *time.Time
	UpdatedAt   time.Time
	DeletedAt   *time.Time
	SyncSeq     int64
}

// Response holds the complete reading insights payload.
type Response struct {
	Period   string
	Year     int32
	Totals   Totals
	Themes   []ThemeShare
	Timeline []*TimelineEntry
	Snapshot *Snapshot
}

// ServiceConfig wires dependencies for InsightService.
type ServiceConfig struct {
	Pool          *pgxpool.Pool
	Media         MediaSigner
	CatalogCovers library.CatalogCoverURLer
	Now           func() time.Time
	Logger        *slog.Logger
}

// Service implements InsightService reading analytics queries.
type Service struct {
	pool          *pgxpool.Pool
	media         MediaSigner
	catalogCovers library.CatalogCoverURLer
	now           func() time.Time
	logger        *slog.Logger
}

// NewService constructs an InsightService with safe defaults.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.Default()
	}

	return &Service{
		pool:          cfg.Pool,
		media:         cfg.Media,
		catalogCovers: cfg.CatalogCovers,
		now:           nowFn,
		logger:        logger,
	}
}

// GetInsights computes totals, normalized case-insensitive theme percentages, yearly timeline entries,
// and loads the latest cached insight snapshot from one consistent MVCC snapshot.
func (s *Service) GetInsights(ctx context.Context, userID uuid.UUID, period string, year *int32) (*Response, error) {
	if s.pool == nil {
		return nil, errors.New("insights database pool is not configured")
	}

	normalizedPeriod := cmp.Or(period, "year")
	if !isValidPeriod(normalizedPeriod) {
		return nil, fmt.Errorf("%w: period must be 3m, year, or all", ErrInvalidInput)
	}

	now := s.now().UTC()
	targetYear := int32(now.Year())
	if year != nil {
		if *year < minTimelineYear || *year > maxTimelineYear {
			return nil, fmt.Errorf("%w: year must be between %d and %d", ErrInvalidInput, minTimelineYear, maxTimelineYear)
		}
		targetYear = *year
	}

	winStart, winEnd := periodWindow(normalizedPeriod, targetYear, now)
	yearStart := time.Date(int(targetYear), time.January, 1, 0, 0, 0, 0, time.UTC)
	yearEnd := time.Date(int(targetYear)+1, time.January, 1, 0, 0, 0, 0, time.UTC)

	out := &Response{
		Period: normalizedPeriod,
		Year:   targetYear,
	}

	err := db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		totals, err := loadTotalsTx(ctx, tx, winStart, winEnd)
		if err != nil {
			return err
		}
		out.Totals = totals

		themes, err := loadThemesTx(ctx, tx, winStart, winEnd)
		if err != nil {
			return err
		}
		out.Themes = themes

		timeline, err := loadTimelineTx(ctx, tx, yearStart, yearEnd)
		if err != nil {
			return err
		}
		out.Timeline = timeline

		snapshot, err := loadLatestSnapshotTx(ctx, tx, normalizedPeriod)
		if err != nil {
			return err
		}
		out.Snapshot = snapshot
		return nil
	})
	if err != nil {
		return nil, err
	}

	expiresAt := now.Add(library.DefaultMediaDownloadTTL)
	for _, entry := range out.Timeline {
		entry.CoverURL = library.ResolveBookCoverURL(
			ctx,
			s.media,
			s.catalogCovers,
			entry.CustomCoverGCSKey,
			entry.CatalogCoverGCSKey,
			entry.SourceCoverURL,
			expiresAt,
			s.logger,
		)
	}

	return out, nil
}

// LoadSnapshotsByIDsTx loads tenant insight_snapshots (including tombstones) in the exact order of ids.
func LoadSnapshotsByIDsTx(ctx context.Context, tx pgx.Tx, ids []string) ([]*Snapshot, error) {
	if len(ids) == 0 {
		return nil, nil
	}

	rows, err := tx.Query(ctx,
		`SELECT id::text, period, status, key_insight, generated_at, updated_at, deleted_at, sync_seq
		 FROM insight_snapshots
		 WHERE id = ANY($1::uuid[])`,
		ids,
	)
	if err != nil {
		return nil, fmt.Errorf("load insight snapshots: %w", err)
	}
	defer rows.Close()

	byID := make(map[string]*Snapshot, len(ids))
	for rows.Next() {
		sn, err := scanSnapshotRow(rows)
		if err != nil {
			return nil, fmt.Errorf("scan insight snapshot: %w", err)
		}
		byID[sn.ID] = sn
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate insight snapshots: %w", err)
	}

	ordered := make([]*Snapshot, 0, len(byID))
	for _, id := range ids {
		if sn, ok := byID[id]; ok {
			ordered = append(ordered, sn)
		}
	}
	return ordered, nil
}

func loadTotalsTx(ctx context.Context, tx pgx.Tx, winStart, winEnd *time.Time) (Totals, error) {
	var tot Totals
	if err := tx.QueryRow(ctx,
		`SELECT count(*)::integer,
		        COALESCE(SUM(COALESCE(page_count, current_page)), 0)::integer
		 FROM user_books
		 WHERE deleted_at IS NULL
		   AND status = 'read'
		   AND ($1::timestamptz IS NULL OR COALESCE(finished_at, updated_at) >= $1)
		   AND ($2::timestamptz IS NULL OR COALESCE(finished_at, updated_at) < $2)`,
		winStart, winEnd,
	).Scan(&tot.Books, &tot.Pages); err != nil {
		return Totals{}, fmt.Errorf("load insight book totals: %w", err)
	}

	if err := tx.QueryRow(ctx,
		`SELECT count(*)::integer
		 FROM reflection_actions ra
		 JOIN user_books ub ON ub.id = ra.user_book_id AND ub.deleted_at IS NULL
		 WHERE ra.deleted_at IS NULL
		   AND ra.is_completed = true
		   AND ($1::timestamptz IS NULL OR COALESCE(ra.completed_at, ra.updated_at) >= $1)
		   AND ($2::timestamptz IS NULL OR COALESCE(ra.completed_at, ra.updated_at) < $2)`,
		winStart, winEnd,
	).Scan(&tot.ActionsCompleted); err != nil {
		return Totals{}, fmt.Errorf("load insight completed actions total: %w", err)
	}

	return tot, nil
}

func loadThemesTx(ctx context.Context, tx pgx.Tx, winStart, winEnd *time.Time) ([]ThemeShare, error) {
	rows, err := tx.Query(ctx,
		`WITH theme_counts AS (
		     SELECT lower(trim(us.name)) AS norm_name,
		            count(DISTINCT ub.id)::integer AS book_count
		     FROM user_book_skills ubs
		     JOIN user_skills us ON us.id = ubs.user_skill_id
		     JOIN user_books ub ON ub.id = ubs.user_book_id
		     WHERE ub.deleted_at IS NULL
		       AND ub.status IN ('read', 'reading')
		       AND (
		           $1::timestamptz IS NULL OR
		           CASE WHEN ub.status = 'read'
		                THEN COALESCE(ub.finished_at, ub.updated_at)
		                ELSE COALESCE(ub.started_at, ub.created_at)
		           END >= $1
		       )
		       AND (
		           $2::timestamptz IS NULL OR
		           CASE WHEN ub.status = 'read'
		                THEN COALESCE(ub.finished_at, ub.updated_at)
		                ELSE COALESCE(ub.started_at, ub.created_at)
		           END < $2
		       )
		     GROUP BY lower(trim(us.name))
		 ),
		 canonical_skills AS (
		     SELECT DISTINCT ON (lower(trim(name)))
		            lower(trim(name)) AS norm_name,
		            id::text AS skill_id,
		            name
		     FROM user_skills
		     ORDER BY lower(trim(name)), (deleted_at IS NULL) DESC, updated_at DESC, id DESC
		 )
		 SELECT cs.skill_id, cs.name, tc.book_count
		 FROM theme_counts tc
		 JOIN canonical_skills cs ON cs.norm_name = tc.norm_name
		 ORDER BY tc.book_count DESC, tc.norm_name ASC`,
		winStart, winEnd,
	)
	if err != nil {
		return nil, fmt.Errorf("load insight themes: %w", err)
	}
	defer rows.Close()

	var raw []ThemeShare
	for rows.Next() {
		var th ThemeShare
		if err := rows.Scan(&th.SkillID, &th.Name, &th.BookCount); err != nil {
			return nil, fmt.Errorf("scan insight theme: %w", err)
		}
		raw = append(raw, th)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate insight themes: %w", err)
	}
	return normalizeThemePercentages(raw), nil
}

// normalizeThemePercentages applies the largest-remainder method so integer theme percentages sum to 100.
func normalizeThemePercentages(themes []ThemeShare) []ThemeShare {
	if len(themes) == 0 {
		return nil
	}

	var total int64
	for _, th := range themes {
		total += int64(th.BookCount)
	}
	if total <= 0 {
		return themes
	}

	type shareCalc struct {
		idx       int
		rem       int64
		bookCount int32
		lowerName string
	}

	calcs := make([]shareCalc, len(themes))
	var sumFloor int32
	for i := range themes {
		num := int64(themes[i].BookCount) * 100
		floorPct := int32(num / total)
		themes[i].Percentage = floorPct
		sumFloor += floorPct
		calcs[i] = shareCalc{
			idx:       i,
			rem:       num % total,
			bookCount: themes[i].BookCount,
			lowerName: strings.ToLower(themes[i].Name),
		}
	}

	slices.SortFunc(calcs, func(a, b shareCalc) int {
		if c := cmp.Compare(b.rem, a.rem); c != 0 {
			return c
		}
		if c := cmp.Compare(b.bookCount, a.bookCount); c != 0 {
			return c
		}
		return cmp.Compare(a.lowerName, b.lowerName)
	})

	remaining := int(100 - sumFloor)
	for i := range remaining {
		themes[calcs[i].idx].Percentage++
	}

	slices.SortFunc(themes, func(a, b ThemeShare) int {
		if c := cmp.Compare(b.Percentage, a.Percentage); c != 0 {
			return c
		}
		if c := cmp.Compare(b.BookCount, a.BookCount); c != 0 {
			return c
		}
		return cmp.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})

	return themes
}

func loadTimelineTx(ctx context.Context, tx pgx.Tx, yearStart, yearEnd time.Time) ([]*TimelineEntry, error) {
	rows, err := tx.Query(ctx,
		`WITH timeline_books AS (
		     SELECT ub.id, ub.title, ub.author, ub.status, ub.finished_at,
		            ub.custom_cover_gcs_key, bc.cover_gcs_key, bc.source_cover_url,
		            CASE WHEN ub.status = 'read'
		                 THEN COALESCE(ub.finished_at, ub.updated_at)
		                 ELSE COALESCE(ub.started_at, ub.created_at)
		            END AS timeline_at
		     FROM user_books ub
		     LEFT JOIN books_catalog bc ON bc.id = ub.catalog_book_id
		     WHERE ub.deleted_at IS NULL
		       AND ub.status IN ('read', 'reading')
		 )
		 SELECT id::text, title, author, status, finished_at,
		        custom_cover_gcs_key, cover_gcs_key, source_cover_url, timeline_at
		 FROM timeline_books
		 WHERE timeline_at >= $1 AND timeline_at < $2
		 ORDER BY timeline_at DESC, id DESC`,
		yearStart, yearEnd,
	)
	if err != nil {
		return nil, fmt.Errorf("load reading timeline: %w", err)
	}
	defer rows.Close()

	var (
		entries []*TimelineEntry
		bookIDs []string
		byID    = map[string]*TimelineEntry{}
	)
	for rows.Next() {
		e := new(TimelineEntry)
		var timelineAt time.Time
		if err := rows.Scan(
			&e.UserBookID,
			&e.Title,
			&e.Author,
			&e.Status,
			&e.FinishedAt,
			&e.CustomCoverGCSKey,
			&e.CatalogCoverGCSKey,
			&e.SourceCoverURL,
			&timelineAt,
		); err != nil {
			return nil, fmt.Errorf("scan timeline entry: %w", err)
		}
		utcAt := timelineAt.UTC()
		e.Year = int32(utcAt.Year())
		e.Month = int32(utcAt.Month())
		entries = append(entries, e)
		bookIDs = append(bookIDs, e.UserBookID)
		byID[e.UserBookID] = e
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate timeline entries: %w", err)
	}
	if len(bookIDs) == 0 {
		return entries, nil
	}

	skillRows, err := tx.Query(ctx,
		`SELECT ubs.user_book_id::text, us.name
		 FROM user_book_skills ubs
		 JOIN user_skills us ON us.id = ubs.user_skill_id
		 WHERE ubs.user_book_id = ANY($1::uuid[]) AND us.deleted_at IS NULL
		 ORDER BY ubs.created_at ASC, us.name ASC`,
		bookIDs,
	)
	if err != nil {
		return nil, fmt.Errorf("load timeline book skills: %w", err)
	}
	defer skillRows.Close()

	for skillRows.Next() {
		var (
			bookID string
			name   string
		)
		if err := skillRows.Scan(&bookID, &name); err != nil {
			return nil, fmt.Errorf("scan timeline skill: %w", err)
		}
		if entry, ok := byID[bookID]; ok {
			entry.Skills = append(entry.Skills, name)
		}
	}
	if err := skillRows.Err(); err != nil {
		return nil, fmt.Errorf("iterate timeline skills: %w", err)
	}

	return entries, nil
}

func loadLatestSnapshotTx(ctx context.Context, tx pgx.Tx, period string) (*Snapshot, error) {
	row := tx.QueryRow(ctx,
		`SELECT id::text, period, status, key_insight, generated_at, updated_at, deleted_at, sync_seq
		 FROM insight_snapshots
		 WHERE period = $1 AND deleted_at IS NULL
		 LIMIT 1`,
		period,
	)
	sn, err := scanSnapshotRow(row)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("load latest insight snapshot: %w", err)
	}
	return sn, nil
}

func scanSnapshotRow(row pgx.Row) (*Snapshot, error) {
	sn := new(Snapshot)
	if err := row.Scan(
		&sn.ID,
		&sn.Period,
		&sn.Status,
		&sn.KeyInsight,
		&sn.GeneratedAt,
		&sn.UpdatedAt,
		&sn.DeletedAt,
		&sn.SyncSeq,
	); err != nil {
		return nil, err
	}
	return sn, nil
}

func periodWindow(period string, year int32, now time.Time) (*time.Time, *time.Time) {
	switch period {
	case "3m":
		start := now.UTC().AddDate(0, -3, 0)
		return new(start), nil
	case "year":
		start := time.Date(int(year), time.January, 1, 0, 0, 0, 0, time.UTC)
		end := time.Date(int(year)+1, time.January, 1, 0, 0, 0, 0, time.UTC)
		return new(start), new(end)
	default:
		return nil, nil
	}
}

func isValidPeriod(period string) bool {
	switch period {
	case "3m", "year", "all":
		return true
	default:
		return false
	}
}
