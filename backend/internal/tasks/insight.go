package tasks

import (
	"cmp"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/genai"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

const (
	maxKeyInsightRunes   = 1000
	maxInsightBooks      = 15
	maxInsightReflection = 10
)

// InsightTaskPayload is the JSON request body delivered by Cloud Tasks to POST /internal/tasks/insight.
type InsightTaskPayload struct {
	UserID         string `json:"user_id"`
	SnapshotID     string `json:"snapshot_id"`
	Period         string `json:"period"`
	IdempotencyKey string `json:"idempotency_key"`
}

// InsightThemeContext holds one theme skill and its normalized share in the selected period.
type InsightThemeContext struct {
	Name       string
	Percentage int32
	BookCount  int32
}

// InsightInput holds reader profile, period reading totals, themes, and reflection summaries for Gemini.
type InsightInput struct {
	Period           string
	Profile          ReaderProfileContext
	BooksRead        int32
	PagesRead        int32
	ActionsCompleted int32
	Themes           []InsightThemeContext
	RecentBooks      []string
	Reflections      []PriorReflectionSummary
}

// InsightResult holds the generated period key insight and token/cost accounting.
type InsightResult struct {
	KeyInsight   string
	Model        string
	InputTokens  int32
	OutputTokens int32
	CostMicros   int64
}

// InsightGenerator produces the period "Your key insight" synthesis.
type InsightGenerator interface {
	GenerateInsight(ctx context.Context, input *InsightInput) (*InsightResult, error)
}

type structuredInsightJSON struct {
	KeyInsight string `json:"key_insight"`
}

// GenerateInsight calls Vertex AI Gemini with strict JSON Schema output for period insights.
func (g *GeminiClient) GenerateInsight(ctx context.Context, input *InsightInput) (*InsightResult, error) {
	if input == nil || !isValidInsightPeriod(input.Period) {
		return nil, errors.New("insight input with valid period is required")
	}

	prompt := buildInsightPrompt(input)
	genCfg := &genai.GenerateContentConfig{
		Temperature:      new(float32(0.3)),
		MaxOutputTokens:  4096,
		ThinkingConfig:   &genai.ThinkingConfig{ThinkingBudget: new(int32(512))},
		ResponseMIMEType: "application/json",
		ResponseSchema: &genai.Schema{
			Type: genai.TypeObject,
			Properties: map[string]*genai.Schema{
				"key_insight": {
					Type:        genai.TypeString,
					Description: "2 to 3 concise sentences synthesizing patterns across the reader's books, themes, actions, and reflections.",
				},
			},
			Required: []string{"key_insight"},
		},
	}

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.model,
		[]*genai.Content{genai.NewContentFromText(prompt, genai.RoleUser)},
		genCfg,
	)
	if err != nil {
		return nil, fmt.Errorf("gemini generate insight: %w", err)
	}

	var parsed structuredInsightJSON
	if err := json.Unmarshal([]byte(resp.Text()), &parsed); err != nil {
		return nil, fmt.Errorf("decode gemini insight output: %w", err)
	}

	keyInsight := truncateRunes(strings.TrimSpace(parsed.KeyInsight), maxKeyInsightRunes)
	if keyInsight == "" {
		return nil, errors.New("gemini returned empty key insight")
	}

	usage := g.usageFromResponse(resp)
	return &InsightResult{
		KeyInsight:   keyInsight,
		Model:        g.model,
		InputTokens:  usage.inputTokens,
		OutputTokens: usage.outputTokens,
		CostMicros:   usage.costMicros,
	}, nil
}

func buildInsightPrompt(input *InsightInput) string {
	var b strings.Builder
	b.WriteString("You are a reading insights assistant. Write a concise 2 to 3 sentence key insight about the reader's patterns for this period.\n")
	b.WriteString("Stay strictly grounded in the reader's actual totals, themes, books, and reflection summaries. Do not use markdown bullets or headings.\n\n")

	fmt.Fprintf(&b, "Period: %s\n", input.Period)
	if input.Profile.RoleHeadline != "" {
		fmt.Fprintf(&b, "Reader role: %s\n", input.Profile.RoleHeadline)
	}
	if len(input.Profile.FocusSkills) > 0 {
		fmt.Fprintf(&b, "Focus skills: %s\n", strings.Join(input.Profile.FocusSkills, ", "))
	}
	fmt.Fprintf(&b, "Totals: %d finished books, %d pages, %d completed actions\n", input.BooksRead, input.PagesRead, input.ActionsCompleted)

	if len(input.Themes) > 0 {
		b.WriteString("Top themes:\n")
		for _, th := range input.Themes {
			fmt.Fprintf(&b, "- %s: %d%% (%d books)\n", th.Name, th.Percentage, th.BookCount)
		}
	}
	if len(input.RecentBooks) > 0 {
		b.WriteString("Books in period:\n")
		for _, book := range input.RecentBooks {
			fmt.Fprintf(&b, "- %s\n", book)
		}
	}
	if len(input.Reflections) > 0 {
		b.WriteString("Recent book reflection summaries:\n")
		for _, r := range input.Reflections {
			fmt.Fprintf(&b, "- %s by %s: %s\n", r.BookTitle, r.BookAuthor, r.SummaryShort)
		}
	}

	return b.String()
}

// InsightWorkerConfig wires dependencies for executing period insight Cloud Tasks.
type InsightWorkerConfig struct {
	Pool                   *pgxpool.Pool
	Generator              InsightGenerator
	EnvelopeCipher         *envelope.Cipher
	MaxRetries             int
	DailyAICostLimitMicros int64
	Now                    func() time.Time
	Logger                 *slog.Logger
}

// InsightWorker executes asynchronous period key insight jobs with cost guards and idempotency.
type InsightWorker struct {
	pool                 *pgxpool.Pool
	generator            InsightGenerator
	envelopeCipher       *envelope.Cipher
	maxRetries           int
	dailyCostLimitMicros int64
	now                  func() time.Time
	logger               *slog.Logger
}

// NewInsightWorker constructs an InsightWorker with safe defaults.
func NewInsightWorker(cfg *InsightWorkerConfig) *InsightWorker {
	if cfg == nil {
		cfg = &InsightWorkerConfig{}
	}
	maxRetries := cfg.MaxRetries
	if maxRetries <= 0 {
		maxRetries = DefaultMaxTaskRetries
	}
	dailyLimit := cfg.DailyAICostLimitMicros
	if dailyLimit <= 0 {
		dailyLimit = db.DefaultDailyAICostLimitMicros
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	logger := cmp.Or(cfg.Logger, slog.Default())

	return &InsightWorker{
		pool:                 cfg.Pool,
		generator:            cfg.Generator,
		envelopeCipher:       cfg.EnvelopeCipher,
		maxRetries:           maxRetries,
		dailyCostLimitMicros: dailyLimit,
		now:                  nowFn,
		logger:               logger,
	}
}

type insightTaskIDs struct {
	userID     uuid.UUID
	snapshotID uuid.UUID
	period     string
}

type loadedInsightJob struct {
	status          string
	storedWatermark int64
	sourceWatermark int64
	hasAIConsent    bool
	alreadyBilled   bool
	missingOrStale  bool
	activeBookCount int
	input           InsightInput
}

type persistInsightInput struct {
	ids             insightTaskIDs
	idempotencyKey  string
	model           string
	keyInsight      string
	sourceWatermark int64
	inputTokens     int32
	outputTokens    int32
	costMicros      int64
}

// Handle processes one Cloud Tasks period insight delivery idempotently.
func (w *InsightWorker) Handle(ctx context.Context, payload *InsightTaskPayload, retryCount int) error {
	if w.pool == nil || w.generator == nil {
		return errors.New("insight worker dependencies are not configured")
	}
	ids, err := parseInsightPayload(payload)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrInvalidTask, err)
	}

	err = w.processInsight(ctx, ids, payload.IdempotencyKey, retryCount)
	if err != nil && !errors.Is(err, ErrInvalidTask) && retryCount >= w.maxRetries {
		w.markFailedBestEffort(ctx, ids.userID, ids.snapshotID)
	}
	return err
}

func (w *InsightWorker) processInsight(ctx context.Context, ids insightTaskIDs, idempotencyKey string, retryCount int) error {
	loaded, err := w.loadInsightContext(ctx, ids, idempotencyKey)
	if err != nil {
		return err
	}
	if loaded.missingOrStale || loaded.alreadyBilled {
		return nil
	}
	if loaded.status == "ready" && loaded.storedWatermark >= loaded.sourceWatermark {
		return nil
	}
	if !loaded.hasAIConsent {
		w.markFailedBestEffort(ctx, ids.userID, ids.snapshotID)
		return fmt.Errorf("%w: ai consent is required for insights generation", ErrInvalidTask)
	}
	if loaded.activeBookCount == 0 && len(loaded.input.Reflections) == 0 {
		return w.markInsufficientDataTx(ctx, ids.userID, ids.snapshotID, loaded.sourceWatermark)
	}

	if err := db.CheckDailyAICostLimit(ctx, w.pool, w.now().UTC(), w.dailyCostLimitMicros); err != nil {
		return err
	}

	if loaded.status == "queued" {
		marked, err := w.markProcessingTx(ctx, ids.userID, ids.snapshotID)
		if err != nil {
			return err
		}
		if !marked {
			return nil
		}
	}

	res, err := w.generator.GenerateInsight(ctx, &loaded.input)
	if err != nil {
		return err
	}

	keyInsight := truncateRunes(strings.TrimSpace(res.KeyInsight), maxKeyInsightRunes)
	if keyInsight == "" {
		return errors.New("insight generator returned empty key insight")
	}

	model := cmp.Or(strings.TrimSpace(res.Model), DefaultAIModel)
	if err := w.persistInsightTx(ctx, &persistInsightInput{
		ids:             ids,
		idempotencyKey:  idempotencyKey,
		model:           model,
		keyInsight:      keyInsight,
		sourceWatermark: loaded.sourceWatermark,
		inputTokens:     res.InputTokens,
		outputTokens:    res.OutputTokens,
		costMicros:      res.CostMicros,
	}); err != nil {
		return err
	}

	// Never log key_insight text, book titles, or reader profile text.
	w.logger.InfoContext(ctx, "period insight completed",
		slog.String("user_id", ids.userID.String()),
		slog.String("snapshot_id", ids.snapshotID.String()),
		slog.String("period", ids.period),
		slog.String("model", model),
		slog.Int("input_tokens", int(res.InputTokens)),
		slog.Int("output_tokens", int(res.OutputTokens)),
		slog.Int64("cost_micros", res.CostMicros),
		slog.Int("retry_count", retryCount),
	)
	return nil
}

func (w *InsightWorker) loadInsightContext(ctx context.Context, ids insightTaskIDs, idempotencyKey string) (*loadedInsightJob, error) {
	now := w.now().UTC()
	winStart, winEnd := insightPeriodWindow(ids.period, now)

	out := &loadedInsightJob{
		input: InsightInput{Period: ids.period},
	}

	err := db.WithTenantSnapshotTx(ctx, w.pool, ids.userID, func(tx pgx.Tx) error {
		var (
			roleHeadline *string
			bio          *string
		)
		rowErr := tx.QueryRow(ctx,
			`SELECT s.status, s.source_watermark,
			        u.display_name, u.role_headline, u.bio, u.ai_consent_at IS NOT NULL
			 FROM insight_snapshots s
			 JOIN users u ON u.id = s.user_id
			 WHERE s.id = $1 AND s.period = $2 AND s.deleted_at IS NULL`,
			ids.snapshotID.String(), ids.period,
		).Scan(
			&out.status,
			&out.storedWatermark,
			&out.input.Profile.DisplayName,
			&roleHeadline,
			&bio,
			&out.hasAIConsent,
		)
		if errors.Is(rowErr, pgx.ErrNoRows) {
			out.missingOrStale = true
			return nil
		}
		if rowErr != nil {
			return fmt.Errorf("load insight snapshot job: %w", rowErr)
		}
		if out.input.Profile.DisplayName, rowErr = w.envelopeCipher.DecryptStringTx(ctx, tx, ids.userID, envelope.FieldAAD(ids.userID, "users", ids.userID.String(), "display_name"), out.input.Profile.DisplayName); rowErr != nil {
			return fmt.Errorf("decrypt display name for insight: %w", rowErr)
		}
		if roleHeadline, rowErr = w.envelopeCipher.DecryptOptionalStringTx(ctx, tx, ids.userID, envelope.FieldAAD(ids.userID, "users", ids.userID.String(), "role_headline"), roleHeadline); rowErr != nil {
			return fmt.Errorf("decrypt role headline for insight: %w", rowErr)
		}
		if bio, rowErr = w.envelopeCipher.DecryptOptionalStringTx(ctx, tx, ids.userID, envelope.FieldAAD(ids.userID, "users", ids.userID.String(), "bio"), bio); rowErr != nil {
			return fmt.Errorf("decrypt bio for insight: %w", rowErr)
		}
		if roleHeadline != nil {
			out.input.Profile.RoleHeadline = strings.TrimSpace(*roleHeadline)
		}
		if bio != nil {
			out.input.Profile.Bio = strings.TrimSpace(*bio)
		}

		var billed int
		ledgerErr := tx.QueryRow(ctx,
			"SELECT 1 FROM usage_ledger WHERE idempotency_key = $1",
			idempotencyKey,
		).Scan(&billed)
		if ledgerErr == nil {
			out.alreadyBilled = true
			return nil
		}
		if !errors.Is(ledgerErr, pgx.ErrNoRows) {
			return fmt.Errorf("check insight usage_ledger idempotency: %w", ledgerErr)
		}

		return loadInsightPeriodMetricsTx(ctx, tx, ids.userID, winStart, winEnd, w.envelopeCipher, out)
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func loadInsightPeriodMetricsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, winStart, winEnd *time.Time, cipher *envelope.Cipher, out *loadedInsightJob) error {
	if err := tx.QueryRow(ctx,
		`SELECT GREATEST(
		     COALESCE((SELECT MAX(sync_seq) FROM user_books), 0),
		     COALESCE((SELECT MAX(sync_seq) FROM reflections), 0),
		     COALESCE((SELECT MAX(sync_seq) FROM reflection_actions), 0)
		 )`,
	).Scan(&out.sourceWatermark); err != nil {
		return fmt.Errorf("load insight source watermark: %w", err)
	}

	focusSkills, err := loadStringColumnTx(ctx, tx,
		`SELECT us.name
		 FROM user_focus_skills ufs
		 JOIN user_skills us ON us.id = ufs.user_skill_id AND us.deleted_at IS NULL
		 ORDER BY ufs.created_at ASC, us.name ASC`,
	)
	if err != nil {
		return fmt.Errorf("load insight focus skills: %w", err)
	}
	out.input.Profile.FocusSkills = focusSkills

	if err := tx.QueryRow(ctx,
		`SELECT count(*)::integer,
		        COALESCE(SUM(COALESCE(page_count, current_page)), 0)::integer
		 FROM user_books
		 WHERE deleted_at IS NULL
		   AND status = 'read'
		   AND ($1::timestamptz IS NULL OR COALESCE(finished_at, updated_at) >= $1)
		   AND ($2::timestamptz IS NULL OR COALESCE(finished_at, updated_at) < $2)`,
		winStart, winEnd,
	).Scan(&out.input.BooksRead, &out.input.PagesRead); err != nil {
		return fmt.Errorf("load insight books read totals: %w", err)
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
	).Scan(&out.input.ActionsCompleted); err != nil {
		return fmt.Errorf("load insight completed actions: %w", err)
	}

	bookRows, err := tx.Query(ctx,
		`SELECT title, author
		 FROM user_books
		 WHERE deleted_at IS NULL
		   AND status IN ('read', 'reading')
		   AND (
		       $1::timestamptz IS NULL OR
		       CASE WHEN status = 'read'
		            THEN COALESCE(finished_at, updated_at)
		            ELSE COALESCE(started_at, created_at)
		       END >= $1
		   )
		   AND (
		       $2::timestamptz IS NULL OR
		       CASE WHEN status = 'read'
		            THEN COALESCE(finished_at, updated_at)
		            ELSE COALESCE(started_at, created_at)
		       END < $2
		   )
		 ORDER BY COALESCE(finished_at, started_at, updated_at) DESC
		 LIMIT $3`,
		winStart, winEnd, maxInsightBooks,
	)
	if err != nil {
		return fmt.Errorf("load insight period books: %w", err)
	}
	defer bookRows.Close()

	for bookRows.Next() {
		var title, author string
		if err := bookRows.Scan(&title, &author); err != nil {
			return fmt.Errorf("scan insight book: %w", err)
		}
		out.activeBookCount++
		out.input.RecentBooks = append(out.input.RecentBooks, title+" by "+author)
	}
	if err := bookRows.Err(); err != nil {
		return fmt.Errorf("iterate insight books: %w", err)
	}

	themes, err := loadInsightThemesTx(ctx, tx, winStart, winEnd)
	if err != nil {
		return err
	}
	out.input.Themes = themes

	refRows, err := tx.Query(ctx,
		`WITH latest_per_book AS (
		     SELECT DISTINCT ON (r.user_book_id)
		            r.id::text AS reflection_id,
		            ub.title, ub.author, r.summary_short,
		            COALESCE(r.generated_at, r.updated_at) AS ref_at
		     FROM reflections r
		     JOIN user_books ub ON ub.id = r.user_book_id AND ub.deleted_at IS NULL
		     WHERE r.deleted_at IS NULL
		       AND r.status = 'ready'
		       AND r.summary_short IS NOT NULL
		       AND char_length(trim(r.summary_short)) > 0
		       AND ($1::timestamptz IS NULL OR COALESCE(r.generated_at, r.updated_at) >= $1)
		       AND ($2::timestamptz IS NULL OR COALESCE(r.generated_at, r.updated_at) < $2)
		     ORDER BY r.user_book_id, r.version DESC
		 )
		 SELECT reflection_id, title, author, summary_short
		 FROM latest_per_book
		 ORDER BY ref_at DESC
		 LIMIT $3`,
		winStart, winEnd, maxInsightReflection,
	)
	if err != nil {
		return fmt.Errorf("load insight reflection summaries: %w", err)
	}
	defer refRows.Close()

	type rawInsightReflection struct {
		id      string
		summary PriorReflectionSummary
	}
	var rawRefs []rawInsightReflection
	for refRows.Next() {
		var rr rawInsightReflection
		if err := refRows.Scan(&rr.id, &rr.summary.BookTitle, &rr.summary.BookAuthor, &rr.summary.SummaryShort); err != nil {
			return fmt.Errorf("scan insight reflection summary: %w", err)
		}
		rawRefs = append(rawRefs, rr)
	}
	refRows.Close()
	if err := refRows.Err(); err != nil {
		return err
	}
	for _, rr := range rawRefs {
		plain, decErr := cipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "reflections", rr.id, "summary_short"), rr.summary.SummaryShort)
		if decErr != nil {
			return fmt.Errorf("decrypt insight reflection summary: %w", decErr)
		}
		if strings.TrimSpace(plain) == "" {
			continue
		}
		rr.summary.SummaryShort = plain
		out.input.Reflections = append(out.input.Reflections, rr.summary)
	}
	return nil
}

func loadInsightThemesTx(ctx context.Context, tx pgx.Tx, winStart, winEnd *time.Time) ([]InsightThemeContext, error) {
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
		            name
		     FROM user_skills
		     ORDER BY lower(trim(name)), (deleted_at IS NULL) DESC, updated_at DESC, id DESC
		 )
		 SELECT cs.name, tc.book_count
		 FROM theme_counts tc
		 JOIN canonical_skills cs ON cs.norm_name = tc.norm_name
		 ORDER BY tc.book_count DESC, tc.norm_name ASC`,
		winStart, winEnd,
	)
	if err != nil {
		return nil, fmt.Errorf("load insight themes: %w", err)
	}
	defer rows.Close()

	var (
		themes []InsightThemeContext
		total  int64
	)
	for rows.Next() {
		var th InsightThemeContext
		if err := rows.Scan(&th.Name, &th.BookCount); err != nil {
			return nil, fmt.Errorf("scan insight theme: %w", err)
		}
		total += int64(th.BookCount)
		themes = append(themes, th)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate insight themes: %w", err)
	}
	if total == 0 {
		return nil, nil
	}

	var sumFloor int32
	type remEntry struct {
		idx int
		rem int64
	}
	rems := make([]remEntry, len(themes))
	for i := range themes {
		num := int64(themes[i].BookCount) * 100
		themes[i].Percentage = int32(num / total)
		sumFloor += themes[i].Percentage
		rems[i] = remEntry{idx: i, rem: num % total}
	}
	slices.SortFunc(rems, func(a, b remEntry) int {
		if c := cmp.Compare(b.rem, a.rem); c != 0 {
			return c
		}
		return cmp.Compare(a.idx, b.idx)
	})
	for i := range int(100 - sumFloor) {
		themes[rems[i].idx].Percentage++
	}
	return themes, nil
}

func insightPeriodWindow(period string, now time.Time) (*time.Time, *time.Time) {
	utcNow := now.UTC()
	switch period {
	case "3m":
		return new(utcNow.AddDate(0, -3, 0)), nil
	case "year":
		start := time.Date(utcNow.Year(), time.January, 1, 0, 0, 0, 0, time.UTC)
		end := time.Date(utcNow.Year()+1, time.January, 1, 0, 0, 0, 0, time.UTC)
		return new(start), new(end)
	default:
		return nil, nil
	}
}

func (w *InsightWorker) markProcessingTx(ctx context.Context, userID, snapshotID uuid.UUID) (bool, error) {
	var marked bool
	err := db.WithTenantWriteTx(ctx, w.pool, userID, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx,
			`UPDATE insight_snapshots
			 SET status = 'processing'
			 WHERE id = $1
			   AND deleted_at IS NULL
			   AND status = 'queued'
			   AND EXISTS (SELECT 1 FROM users WHERE id = $2 AND ai_consent_at IS NOT NULL)`,
			snapshotID.String(),
			userID.String(),
		)
		if err != nil {
			return err
		}
		marked = tag.RowsAffected() == 1
		return nil
	})
	return marked, err
}

func (w *InsightWorker) markInsufficientDataTx(ctx context.Context, userID, snapshotID uuid.UUID, watermark int64) error {
	return db.WithTenantWriteTx(ctx, w.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx,
			`UPDATE insight_snapshots
			 SET status = 'insufficient_data',
			     key_insight = NULL,
			     source_watermark = $2,
			     generated_at = NULL
			 WHERE id = $1 AND deleted_at IS NULL AND status IN ('queued', 'processing')`,
			snapshotID.String(), watermark,
		)
		return err
	})
}

func (w *InsightWorker) persistInsightTx(ctx context.Context, in *persistInsightInput) error {
	now := w.now().UTC()
	return db.WithTenantWriteTx(ctx, w.pool, in.ids.userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx,
			`INSERT INTO usage_ledger (
			     id, user_id, idempotency_key, operation, model,
			     input_tokens, output_tokens, cost_micros, created_at
			 ) VALUES ($1, $2, $3, 'insight', $4, $5, $6, $7, $8)
			 ON CONFLICT (user_id, idempotency_key) DO NOTHING`,
			uuid.NewV7().String(),
			in.ids.userID.String(),
			in.idempotencyKey,
			in.model,
			max(0, in.inputTokens),
			max(0, in.outputTokens),
			max(int64(0), in.costMicros),
			now,
		); err != nil {
			return fmt.Errorf("insert insight usage_ledger: %w", err)
		}

		storedInsight := in.keyInsight
		if w.envelopeCipher != nil {
			key, err := w.envelopeCipher.WriteKeyTx(ctx, tx, in.ids.userID)
			if err != nil {
				return fmt.Errorf("load user encryption key for insight: %w", err)
			}
			storedInsight, err = key.EncryptString(envelope.FieldAAD(in.ids.userID, "insight_snapshots", in.ids.snapshotID.String(), "key_insight"), in.keyInsight)
			if err != nil {
				return fmt.Errorf("encrypt key insight: %w", err)
			}
		}

		if _, err := tx.Exec(ctx,
			`UPDATE insight_snapshots
			 SET status = 'ready',
			     key_insight = $2,
			     source_watermark = $3,
			     generated_at = $4
			 WHERE id = $1
			   AND deleted_at IS NULL
			   AND status != 'failed'
			   AND (status IS DISTINCT FROM 'ready' OR source_watermark <= $3)
			   AND EXISTS (SELECT 1 FROM users WHERE id = $5 AND ai_consent_at IS NOT NULL)`,
			in.ids.snapshotID.String(),
			storedInsight,
			in.sourceWatermark,
			now,
			in.ids.userID.String(),
		); err != nil {
			return fmt.Errorf("persist insight snapshot: %w", err)
		}
		return nil
	})
}

func (w *InsightWorker) markFailedBestEffort(ctx context.Context, userID, snapshotID uuid.UUID) {
	failCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()

	err := db.WithTenantWriteTx(failCtx, w.pool, userID, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(failCtx,
			`UPDATE insight_snapshots
			 SET status = 'failed'
			 WHERE id = $1 AND deleted_at IS NULL AND status IS DISTINCT FROM 'ready'`,
			snapshotID.String(),
		)
		return execErr
	})
	if err != nil {
		w.logger.WarnContext(ctx, "failed to mark insight snapshot as failed",
			slog.String("user_id", userID.String()),
			slog.String("snapshot_id", snapshotID.String()),
			slog.String("error", err.Error()),
		)
	}
}

func validateInsightPayload(p *InsightTaskPayload) error {
	_, err := parseInsightPayload(p)
	return err
}

func parseInsightPayload(p *InsightTaskPayload) (insightTaskIDs, error) {
	if p == nil {
		return insightTaskIDs{}, errors.New("payload is required")
	}
	userID, err := parseUUIDv7("user_id", p.UserID)
	if err != nil {
		return insightTaskIDs{}, err
	}
	snapshotID, err := parseUUIDv7("snapshot_id", p.SnapshotID)
	if err != nil {
		return insightTaskIDs{}, err
	}
	if !isValidInsightPeriod(p.Period) {
		return insightTaskIDs{}, errors.New("period must be 3m, year, or all")
	}
	if err := validateTaskIdempotencyKey(p.IdempotencyKey); err != nil {
		return insightTaskIDs{}, err
	}
	return insightTaskIDs{
		userID:     userID,
		snapshotID: snapshotID,
		period:     p.Period,
	}, nil
}
