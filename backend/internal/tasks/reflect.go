package tasks

import (
	"cmp"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"log/slog"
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
	maxPriorReflections      = 10
	minSuggestedActionsCount = 1
	maxSuggestedActionsCount = 3
	maxActionTextRunes       = 500
	maxSectionTextRunes      = 4000
	maxSummaryShortRunes     = 1000
)

// ReflectTaskPayload is the JSON request body delivered by Cloud Tasks to POST /internal/tasks/reflect.
type ReflectTaskPayload struct {
	UserID         string `json:"user_id"`
	UserBookID     string `json:"user_book_id"`
	ReflectionID   string `json:"reflection_id"`
	IdempotencyKey string `json:"idempotency_key"`
}

// ReaderProfileContext holds the reader's profile fields included in reflection and insight prompts.
type ReaderProfileContext struct {
	DisplayName  string
	RoleHeadline string
	Bio          string
	FocusSkills  []string
}

// BookNoteContext holds one active reading note included in a book reflection prompt.
type BookNoteContext struct {
	Kind      string
	Content   string
	CreatedAt time.Time
}

// PriorReflectionSummary holds a cross-book summary_short from another book's reflection.
type PriorReflectionSummary struct {
	BookTitle    string
	BookAuthor   string
	SummaryShort string
}

// ReflectInput holds all reader, book, note, action, and cross-book memory context for reflection generation.
type ReflectInput struct {
	Profile          ReaderProfileContext
	BookTitle        string
	BookAuthor       string
	BookSkills       []string
	Notes            []BookNoteContext
	PriorReflections []PriorReflectionSummary
	ExistingActions  []string
}

// ReflectResult holds the structured reflection sections, suggested actions, summary, and token accounting.
type ReflectResult struct {
	WhatStayed          string
	WhereStuck          string
	AhaMoments          string
	PersonalConnections string
	SuggestedActions    []string
	SummaryShort        string
	Model               string
	InputTokens         int32
	OutputTokens        int32
	CostMicros          int64
}

// Reflector generates a structured book reflection with cross-book memory.
type Reflector interface {
	GenerateReflection(ctx context.Context, input *ReflectInput) (*ReflectResult, error)
}

type structuredReflectionJSON struct {
	WhatStayed          string   `json:"what_stayed"`
	WhereStuck          string   `json:"where_stuck"`
	AhaMoments          string   `json:"aha_moments"`
	PersonalConnections string   `json:"personal_connections"`
	SuggestedActions    []string `json:"suggested_actions"`
	SummaryShort        string   `json:"summary_short"`
}

type reflectionSectionsJSON struct {
	WhatStayed          string `json:"what_stayed"`
	WhereStuck          string `json:"where_stuck"`
	AhaMoments          string `json:"aha_moments"`
	PersonalConnections string `json:"personal_connections"`
}

// GenerateReflection calls Vertex AI Gemini with strict JSON Schema structured outputs.
func (g *GeminiClient) GenerateReflection(ctx context.Context, input *ReflectInput) (*ReflectResult, error) {
	if input == nil || len(input.Notes) == 0 {
		return nil, errors.New("reflection input with at least one note is required")
	}

	prompt := buildReflectionPrompt(input)
	genCfg := &genai.GenerateContentConfig{
		Temperature:      new(float32(0.3)),
		MaxOutputTokens:  4096,
		ThinkingConfig:   &genai.ThinkingConfig{ThinkingBudget: new(int32(512))},
		ResponseMIMEType: "application/json",
		ResponseSchema:   reflectionResponseSchema(),
	}

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.model,
		[]*genai.Content{genai.NewContentFromText(prompt, genai.RoleUser)},
		genCfg,
	)
	if err != nil {
		return nil, fmt.Errorf("gemini generate reflection: %w", err)
	}

	var parsed structuredReflectionJSON
	if err := json.Unmarshal([]byte(resp.Text()), &parsed); err != nil {
		return nil, fmt.Errorf("decode gemini reflection output: %w", err)
	}

	out, err := normalizeReflectResult(&parsed, g.model, g.usageFromResponse(resp))
	if err != nil {
		return nil, err
	}
	return out, nil
}

func reflectionResponseSchema() *genai.Schema {
	return &genai.Schema{
		Type: genai.TypeObject,
		Properties: map[string]*genai.Schema{
			"what_stayed": {
				Type:        genai.TypeString,
				Description: "Core ideas from the reader's notes that clearly resonated.",
			},
			"where_stuck": {
				Type:        genai.TypeString,
				Description: "Questions, tensions, or friction points reflected in the notes.",
			},
			"aha_moments": {
				Type:        genai.TypeString,
				Description: "Key realizations or shifts in perspective from the notes.",
			},
			"personal_connections": {
				Type:        genai.TypeString,
				Description: "Connections to the reader's profile, focus skills, and prior book reflections.",
			},
			"suggested_actions": {
				Type:        genai.TypeArray,
				Description: "1 to 3 concrete, actionable next steps grounded in the reader's notes.",
				MinItems:    new(int64(minSuggestedActionsCount)),
				MaxItems:    new(int64(maxSuggestedActionsCount)),
				Items: &genai.Schema{
					Type: genai.TypeString,
				},
			},
			"summary_short": {
				Type:        genai.TypeString,
				Description: "2 to 3 concise sentences summarizing this book reflection for cross-book memory.",
			},
		},
		Required: []string{
			"what_stayed",
			"where_stuck",
			"aha_moments",
			"personal_connections",
			"suggested_actions",
			"summary_short",
		},
	}
}

func buildReflectionPrompt(input *ReflectInput) string {
	var b strings.Builder
	b.WriteString("You are a thoughtful reading reflection assistant. Synthesize the reader's own notes into a structured reflection.\n")
	b.WriteString("Stay strictly grounded in the reader's notes and context. Match the primary language of the notes.\n")
	b.WriteString("Produce concise prose for each section, 1 to 3 concrete suggested_actions (do not repeat existing actions), and a 2 to 3 sentence summary_short.\n\n")

	b.WriteString("Reader Profile:\n")
	if input.Profile.DisplayName != "" {
		fmt.Fprintf(&b, "- Name: %s\n", input.Profile.DisplayName)
	}
	if input.Profile.RoleHeadline != "" {
		fmt.Fprintf(&b, "- Role: %s\n", input.Profile.RoleHeadline)
	}
	if input.Profile.Bio != "" {
		fmt.Fprintf(&b, "- Bio: %s\n", input.Profile.Bio)
	}
	if len(input.Profile.FocusSkills) > 0 {
		fmt.Fprintf(&b, "- Focus skills: %s\n", strings.Join(input.Profile.FocusSkills, ", "))
	}

	b.WriteString("\nBook:\n")
	fmt.Fprintf(&b, "- Title: %s\n- Author: %s\n", input.BookTitle, input.BookAuthor)
	if len(input.BookSkills) > 0 {
		fmt.Fprintf(&b, "- Book skills: %s\n", strings.Join(input.BookSkills, ", "))
	}

	b.WriteString("\nReader Notes for This Book:\n")
	for i, n := range input.Notes {
		fmt.Fprintf(&b, "%d. [%s] %s\n", i+1, n.Kind, n.Content)
	}

	if len(input.PriorReflections) > 0 {
		b.WriteString("\nRecent Reflections from Other Books (Cross-Book Memory):\n")
		for _, pr := range input.PriorReflections {
			fmt.Fprintf(&b, "- %s by %s: %s\n", pr.BookTitle, pr.BookAuthor, pr.SummaryShort)
		}
	}

	if len(input.ExistingActions) > 0 {
		b.WriteString("\nExisting Preserved Actions (Avoid Repeating):\n")
		for _, act := range input.ExistingActions {
			fmt.Fprintf(&b, "- %s\n", act)
		}
	}

	return b.String()
}

func normalizeReflectResult(parsed *structuredReflectionJSON, model string, usage tokenUsage) (*ReflectResult, error) {
	whatStayed := truncateRunes(strings.TrimSpace(parsed.WhatStayed), maxSectionTextRunes)
	whereStuck := truncateRunes(strings.TrimSpace(parsed.WhereStuck), maxSectionTextRunes)
	ahaMoments := truncateRunes(strings.TrimSpace(parsed.AhaMoments), maxSectionTextRunes)
	personalConn := truncateRunes(strings.TrimSpace(parsed.PersonalConnections), maxSectionTextRunes)
	summaryShort := truncateRunes(strings.TrimSpace(parsed.SummaryShort), maxSummaryShortRunes)
	actions := normalizeSuggestedActions(parsed.SuggestedActions, maxSuggestedActionsCount, maxActionTextRunes)

	if whatStayed == "" || whereStuck == "" || ahaMoments == "" || personalConn == "" || summaryShort == "" {
		return nil, errors.New("gemini reflection output missed required sections")
	}
	if len(actions) == 0 {
		return nil, errors.New("gemini reflection output contained no valid suggested actions")
	}

	return &ReflectResult{
		WhatStayed:          whatStayed,
		WhereStuck:          whereStuck,
		AhaMoments:          ahaMoments,
		PersonalConnections: personalConn,
		SuggestedActions:    actions,
		SummaryShort:        summaryShort,
		Model:               model,
		InputTokens:         usage.inputTokens,
		OutputTokens:        usage.outputTokens,
		CostMicros:          usage.costMicros,
	}, nil
}

// ReflectWorkerConfig wires dependencies for executing book reflection Cloud Tasks.
type ReflectWorkerConfig struct {
	Pool                   *pgxpool.Pool
	Reflector              Reflector
	EnvelopeCipher         *envelope.Cipher
	MaxRetries             int
	DailyAICostLimitMicros int64
	Now                    func() time.Time
	Logger                 *slog.Logger
}

// ReflectWorker executes asynchronous book reflection jobs with action preservation and cost guards.
type ReflectWorker struct {
	pool                 *pgxpool.Pool
	reflector            Reflector
	envelopeCipher       *envelope.Cipher
	maxRetries           int
	dailyCostLimitMicros int64
	now                  func() time.Time
	logger               *slog.Logger
}

// NewReflectWorker constructs a ReflectWorker with safe defaults.
func NewReflectWorker(cfg *ReflectWorkerConfig) *ReflectWorker {
	if cfg == nil {
		cfg = &ReflectWorkerConfig{}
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

	return &ReflectWorker{
		pool:                 cfg.Pool,
		reflector:            cfg.Reflector,
		envelopeCipher:       cfg.EnvelopeCipher,
		maxRetries:           maxRetries,
		dailyCostLimitMicros: dailyLimit,
		now:                  nowFn,
		logger:               logger,
	}
}

type reflectTaskIDs struct {
	userID       uuid.UUID
	userBookID   uuid.UUID
	reflectionID uuid.UUID
}

type loadedReflectJob struct {
	status         string
	hasAIConsent   bool
	alreadyBilled  bool
	missingOrStale bool
	notesWatermark int64
	input          ReflectInput
}

type persistReflectionInput struct {
	ids            reflectTaskIDs
	idempotencyKey string
	model          string
	notesWatermark int64
	result         *ReflectResult
}

// Handle processes one Cloud Tasks book reflection delivery idempotently.
func (w *ReflectWorker) Handle(ctx context.Context, payload *ReflectTaskPayload, retryCount int) error {
	if w.pool == nil || w.reflector == nil {
		return errors.New("reflect worker dependencies are not configured")
	}
	ids, err := parseReflectPayload(payload)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrInvalidTask, err)
	}

	err = w.processReflect(ctx, ids, payload.IdempotencyKey, retryCount)
	if err != nil && !errors.Is(err, ErrInvalidTask) && retryCount >= w.maxRetries {
		w.markFailedBestEffort(ctx, ids.userID, ids.reflectionID)
	}
	return err
}

func (w *ReflectWorker) processReflect(ctx context.Context, ids reflectTaskIDs, idempotencyKey string, retryCount int) error {
	loaded, err := w.loadReflectContext(ctx, ids, idempotencyKey)
	if err != nil {
		return err
	}
	if loaded.missingOrStale || loaded.alreadyBilled || loaded.status == "ready" {
		return nil
	}
	if !loaded.hasAIConsent {
		w.markFailedBestEffort(ctx, ids.userID, ids.reflectionID)
		return fmt.Errorf("%w: ai consent is required for book reflection", ErrInvalidTask)
	}
	if len(loaded.input.Notes) == 0 {
		w.markFailedBestEffort(ctx, ids.userID, ids.reflectionID)
		return nil
	}

	if err := db.CheckDailyAICostLimit(ctx, w.pool, w.now().UTC(), w.dailyCostLimitMicros); err != nil {
		return err
	}

	if loaded.status == "queued" {
		marked, err := w.markProcessingTx(ctx, ids.userID, ids.reflectionID)
		if err != nil {
			return err
		}
		if !marked {
			return nil
		}
	}

	res, err := w.reflector.GenerateReflection(ctx, &loaded.input)
	if err != nil {
		return err
	}

	model := cmp.Or(strings.TrimSpace(res.Model), DefaultAIModel)
	actions := normalizeSuggestedActions(res.SuggestedActions, maxSuggestedActionsCount, maxActionTextRunes)
	if len(actions) == 0 {
		return errors.New("reflector returned no valid suggested actions")
	}
	normalizedRes := *res
	normalizedRes.SuggestedActions = actions

	if err := w.persistReflectionTx(ctx, &persistReflectionInput{
		ids:            ids,
		idempotencyKey: idempotencyKey,
		model:          model,
		notesWatermark: loaded.notesWatermark,
		result:         &normalizedRes,
	}); err != nil {
		return err
	}

	// Never log reflection text, summaries, book titles, notes, or reader profile text.
	w.logger.InfoContext(ctx, "book reflection completed",
		slog.String("user_id", ids.userID.String()),
		slog.String("user_book_id", ids.userBookID.String()),
		slog.String("reflection_id", ids.reflectionID.String()),
		slog.String("model", model),
		slog.Int("action_count", len(actions)),
		slog.Int("input_tokens", int(res.InputTokens)),
		slog.Int("output_tokens", int(res.OutputTokens)),
		slog.Int64("cost_micros", res.CostMicros),
		slog.Int("retry_count", retryCount),
	)
	return nil
}

func (w *ReflectWorker) loadReflectContext(ctx context.Context, ids reflectTaskIDs, idempotencyKey string) (*loadedReflectJob, error) {
	out := new(loadedReflectJob)
	err := db.WithTenantSnapshotTx(ctx, w.pool, ids.userID, func(tx pgx.Tx) error {
		var (
			roleHeadline *string
			bio          *string
		)
		rowErr := tx.QueryRow(ctx,
			`SELECT r.status, ub.title, ub.author,
			        u.display_name, u.role_headline, u.bio, u.ai_consent_at IS NOT NULL
			 FROM reflections r
			 JOIN user_books ub ON ub.id = r.user_book_id AND ub.deleted_at IS NULL
			 JOIN users u ON u.id = r.user_id
			 WHERE r.id = $1 AND r.user_book_id = $2 AND r.deleted_at IS NULL`,
			ids.reflectionID.String(), ids.userBookID.String(),
		).Scan(
			&out.status,
			&out.input.BookTitle,
			&out.input.BookAuthor,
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
			return fmt.Errorf("load reflection job: %w", rowErr)
		}
		if out.input.Profile.DisplayName, rowErr = w.envelopeCipher.DecryptStringTx(ctx, tx, ids.userID, envelope.FieldAAD(ids.userID, "users", ids.userID.String(), "display_name"), out.input.Profile.DisplayName); rowErr != nil {
			return fmt.Errorf("decrypt display name for reflection: %w", rowErr)
		}
		if roleHeadline, rowErr = w.envelopeCipher.DecryptOptionalStringTx(ctx, tx, ids.userID, envelope.FieldAAD(ids.userID, "users", ids.userID.String(), "role_headline"), roleHeadline); rowErr != nil {
			return fmt.Errorf("decrypt role headline for reflection: %w", rowErr)
		}
		if bio, rowErr = w.envelopeCipher.DecryptOptionalStringTx(ctx, tx, ids.userID, envelope.FieldAAD(ids.userID, "users", ids.userID.String(), "bio"), bio); rowErr != nil {
			return fmt.Errorf("decrypt bio for reflection: %w", rowErr)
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
			return fmt.Errorf("check reflect usage_ledger idempotency: %w", ledgerErr)
		}

		return loadReflectPromptDataTx(ctx, tx, ids.userID, ids.userBookID.String(), w.envelopeCipher, out)
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func loadReflectPromptDataTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, bookID string, cipher *envelope.Cipher, out *loadedReflectJob) error {
	focusSkills, err := loadStringColumnTx(ctx, tx,
		`SELECT us.name
		 FROM user_focus_skills ufs
		 JOIN user_skills us ON us.id = ufs.user_skill_id AND us.deleted_at IS NULL
		 ORDER BY ufs.created_at ASC, us.name ASC`,
	)
	if err != nil {
		return fmt.Errorf("load focus skills: %w", err)
	}
	out.input.Profile.FocusSkills = focusSkills

	bookSkills, err := loadStringColumnTx(ctx, tx,
		`SELECT us.name
		 FROM user_book_skills ubs
		 JOIN user_skills us ON us.id = ubs.user_skill_id AND us.deleted_at IS NULL
		 WHERE ubs.user_book_id = $1
		 ORDER BY ubs.created_at ASC, us.name ASC`,
		bookID,
	)
	if err != nil {
		return fmt.Errorf("load book skills: %w", err)
	}
	out.input.BookSkills = bookSkills

	if err := tx.QueryRow(ctx,
		"SELECT COALESCE(MAX(sync_seq), 0) FROM notes WHERE user_book_id = $1",
		bookID,
	).Scan(&out.notesWatermark); err != nil {
		return fmt.Errorf("load book notes watermark: %w", err)
	}

	noteRows, err := tx.Query(ctx,
		`SELECT id::text, kind, content, created_at
		 FROM notes
		 WHERE user_book_id = $1
		   AND deleted_at IS NULL
		   AND char_length(trim(content)) > 0
		 ORDER BY created_at ASC, id ASC`,
		bookID,
	)
	if err != nil {
		return fmt.Errorf("load book notes for reflection: %w", err)
	}
	defer noteRows.Close()

	type rawBookNote struct {
		id   string
		note BookNoteContext
	}
	var rawNotes []rawBookNote
	for noteRows.Next() {
		var rn rawBookNote
		if err := noteRows.Scan(&rn.id, &rn.note.Kind, &rn.note.Content, &rn.note.CreatedAt); err != nil {
			return fmt.Errorf("scan book note: %w", err)
		}
		rawNotes = append(rawNotes, rn)
	}
	noteRows.Close()
	if err := noteRows.Err(); err != nil {
		return fmt.Errorf("iterate book notes: %w", err)
	}
	for _, rn := range rawNotes {
		plain, decErr := cipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "notes", rn.id, "content"), rn.note.Content)
		if decErr != nil {
			return fmt.Errorf("decrypt book note content: %w", decErr)
		}
		if strings.TrimSpace(plain) == "" {
			continue
		}
		rn.note.Content = plain
		out.input.Notes = append(out.input.Notes, rn.note)
	}

	priorRows, err := tx.Query(ctx,
		`WITH latest_per_book AS (
		     SELECT DISTINCT ON (r.user_book_id)
		            r.id::text AS reflection_id,
		            ub.title, ub.author, r.summary_short,
		            COALESCE(r.generated_at, r.updated_at) AS ref_at
		     FROM reflections r
		     JOIN user_books ub ON ub.id = r.user_book_id AND ub.deleted_at IS NULL
		     WHERE r.deleted_at IS NULL
		       AND r.status = 'ready'
		       AND r.user_book_id <> $1
		       AND r.summary_short IS NOT NULL
		       AND char_length(trim(r.summary_short)) > 0
		     ORDER BY r.user_book_id, r.version DESC
		 )
		 SELECT reflection_id, title, author, summary_short
		 FROM latest_per_book
		 ORDER BY ref_at DESC
		 LIMIT $2`,
		bookID, maxPriorReflections,
	)
	if err != nil {
		return fmt.Errorf("load prior reflection summaries: %w", err)
	}
	defer priorRows.Close()

	type rawPriorReflection struct {
		id      string
		summary PriorReflectionSummary
	}
	var rawPriors []rawPriorReflection
	for priorRows.Next() {
		var rp rawPriorReflection
		if err := priorRows.Scan(&rp.id, &rp.summary.BookTitle, &rp.summary.BookAuthor, &rp.summary.SummaryShort); err != nil {
			return fmt.Errorf("scan prior reflection summary: %w", err)
		}
		rawPriors = append(rawPriors, rp)
	}
	priorRows.Close()
	if err := priorRows.Err(); err != nil {
		return fmt.Errorf("iterate prior reflection summaries: %w", err)
	}
	for _, rp := range rawPriors {
		plain, decErr := cipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "reflections", rp.id, "summary_short"), rp.summary.SummaryShort)
		if decErr != nil {
			return fmt.Errorf("decrypt prior reflection summary: %w", decErr)
		}
		if strings.TrimSpace(plain) == "" {
			continue
		}
		rp.summary.SummaryShort = plain
		out.input.PriorReflections = append(out.input.PriorReflections, rp.summary)
	}

	actionRows, err := tx.Query(ctx,
		`SELECT id::text, text
		 FROM reflection_actions
		 WHERE user_book_id = $1
		   AND deleted_at IS NULL
		   AND (is_completed = true OR is_user_edited = true)
		 ORDER BY sort_order ASC, created_at ASC`,
		bookID,
	)
	if err != nil {
		return fmt.Errorf("load preserved book actions: %w", err)
	}
	defer actionRows.Close()

	type rawActionText struct {
		id   string
		text string
	}
	var rawActions []rawActionText
	for actionRows.Next() {
		var ra rawActionText
		if err := actionRows.Scan(&ra.id, &ra.text); err != nil {
			return fmt.Errorf("scan preserved book action: %w", err)
		}
		rawActions = append(rawActions, ra)
	}
	actionRows.Close()
	if err := actionRows.Err(); err != nil {
		return fmt.Errorf("iterate preserved book actions: %w", err)
	}
	for _, ra := range rawActions {
		plain, decErr := cipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "reflection_actions", ra.id, "text"), ra.text)
		if decErr != nil {
			return fmt.Errorf("decrypt preserved book action: %w", decErr)
		}
		if trimmed := strings.TrimSpace(plain); trimmed != "" {
			out.input.ExistingActions = append(out.input.ExistingActions, trimmed)
		}
	}
	return nil
}

func loadStringColumnTx(ctx context.Context, tx pgx.Tx, query string, args ...any) ([]string, error) {
	rows, err := tx.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			return nil, err
		}
		if trimmed := strings.TrimSpace(s); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out, rows.Err()
}

func (w *ReflectWorker) markProcessingTx(ctx context.Context, userID, reflectionID uuid.UUID) (bool, error) {
	var marked bool
	err := db.WithTenantWriteTx(ctx, w.pool, userID, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx,
			`UPDATE reflections
			 SET status = 'processing'
			 WHERE id = $1
			   AND deleted_at IS NULL
			   AND status = 'queued'
			   AND EXISTS (SELECT 1 FROM users WHERE id = $2 AND ai_consent_at IS NOT NULL)`,
			reflectionID.String(),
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

func (w *ReflectWorker) persistReflectionTx(ctx context.Context, in *persistReflectionInput) error {
	sectionsRaw, err := json.Marshal(reflectionSectionsJSON{
		WhatStayed:          in.result.WhatStayed,
		WhereStuck:          in.result.WhereStuck,
		AhaMoments:          in.result.AhaMoments,
		PersonalConnections: in.result.PersonalConnections,
	})
	if err != nil {
		return fmt.Errorf("encode reflection sections: %w", err)
	}

	now := w.now().UTC()
	return db.WithTenantWriteTx(ctx, w.pool, in.ids.userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx,
			`INSERT INTO usage_ledger (
			     id, user_id, idempotency_key, operation, model,
			     input_tokens, output_tokens, cost_micros, created_at
			 ) VALUES ($1, $2, $3, 'reflect', $4, $5, $6, $7, $8)
			 ON CONFLICT (user_id, idempotency_key) DO NOTHING`,
			uuid.NewV7().String(),
			in.ids.userID.String(),
			in.idempotencyKey,
			in.model,
			max(0, in.result.InputTokens),
			max(0, in.result.OutputTokens),
			max(int64(0), in.result.CostMicros),
			now,
		); err != nil {
			return fmt.Errorf("insert reflect usage_ledger: %w", err)
		}

		var key *envelope.UserKey
		if w.envelopeCipher != nil {
			key, err = w.envelopeCipher.WriteKeyTx(ctx, tx, in.ids.userID)
			if err != nil {
				return fmt.Errorf("load user encryption key for reflection: %w", err)
			}
		}

		storedSections := sectionsRaw
		storedSummary := in.result.SummaryShort
		if key != nil {
			storedSections, err = key.EncryptJSONB(envelope.FieldAAD(in.ids.userID, "reflections", in.ids.reflectionID.String(), "sections"), sectionsRaw)
			if err != nil {
				return fmt.Errorf("encrypt reflection sections: %w", err)
			}
			storedSummary, err = key.EncryptString(envelope.FieldAAD(in.ids.userID, "reflections", in.ids.reflectionID.String(), "summary_short"), in.result.SummaryShort)
			if err != nil {
				return fmt.Errorf("encrypt reflection summary_short: %w", err)
			}
		}

		tag, err := tx.Exec(ctx,
			`UPDATE reflections
			 SET status = 'ready',
			     sections = $2::jsonb,
			     summary_short = $3,
			     source_notes_watermark = $4,
			     generated_at = $5
			 WHERE id = $1
			   AND deleted_at IS NULL
			   AND status IN ('queued', 'processing')
			   AND EXISTS (SELECT 1 FROM users WHERE id = $6 AND ai_consent_at IS NOT NULL)`,
			in.ids.reflectionID.String(),
			storedSections,
			storedSummary,
			in.notesWatermark,
			now,
			in.ids.userID.String(),
		)
		if err != nil {
			return fmt.Errorf("persist book reflection: %w", err)
		}
		if tag.RowsAffected() == 0 {
			return nil
		}

		// Preserve every completed or user-edited action; soft-delete only uncompleted AI suggestions.
		if _, err := tx.Exec(ctx,
			`UPDATE reflection_actions
			 SET deleted_at = $2
			 WHERE user_book_id = $1
			   AND deleted_at IS NULL
			   AND is_completed = false
			   AND is_user_edited = false`,
			in.ids.userBookID.String(), now,
		); err != nil {
			return fmt.Errorf("soft-delete stale ai actions: %w", err)
		}

		var nextSortOrder int32
		if err := tx.QueryRow(ctx,
			`SELECT COALESCE(MAX(sort_order) + 1, 0)::integer
			 FROM reflection_actions
			 WHERE user_book_id = $1 AND deleted_at IS NULL`,
			in.ids.userBookID.String(),
		).Scan(&nextSortOrder); err != nil {
			return fmt.Errorf("load next action sort order: %w", err)
		}

		for i, text := range in.result.SuggestedActions {
			actionID := uuid.NewV7().String()
			storedText := text
			if key != nil {
				storedText, err = key.EncryptString(envelope.FieldAAD(in.ids.userID, "reflection_actions", actionID, "text"), text)
				if err != nil {
					return fmt.Errorf("encrypt suggested reflection action: %w", err)
				}
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (
				     id, user_id, user_book_id, reflection_id, text,
				     is_completed, is_user_edited, sort_order
				 ) VALUES ($1, $2, $3, $4, $5, false, false, $6)`,
				actionID,
				in.ids.userID.String(),
				in.ids.userBookID.String(),
				in.ids.reflectionID.String(),
				storedText,
				nextSortOrder+int32(i),
			); err != nil {
				return fmt.Errorf("insert suggested reflection action: %w", err)
			}
		}
		return nil
	})
}

func (w *ReflectWorker) markFailedBestEffort(ctx context.Context, userID, reflectionID uuid.UUID) {
	failCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()

	err := db.WithTenantWriteTx(failCtx, w.pool, userID, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(failCtx,
			`UPDATE reflections
			 SET status = 'failed'
			 WHERE id = $1 AND deleted_at IS NULL AND status IS DISTINCT FROM 'ready'`,
			reflectionID.String(),
		)
		return execErr
	})
	if err != nil {
		w.logger.WarnContext(ctx, "failed to mark book reflection as failed",
			slog.String("user_id", userID.String()),
			slog.String("reflection_id", reflectionID.String()),
			slog.String("error", err.Error()),
		)
	}
}

func validateReflectPayload(p *ReflectTaskPayload) error {
	_, err := parseReflectPayload(p)
	return err
}

func parseReflectPayload(p *ReflectTaskPayload) (reflectTaskIDs, error) {
	if p == nil {
		return reflectTaskIDs{}, errors.New("payload is required")
	}
	userID, err := parseUUIDv7("user_id", p.UserID)
	if err != nil {
		return reflectTaskIDs{}, err
	}
	bookID, err := parseUUIDv7("user_book_id", p.UserBookID)
	if err != nil {
		return reflectTaskIDs{}, err
	}
	reflectionID, err := parseUUIDv7("reflection_id", p.ReflectionID)
	if err != nil {
		return reflectTaskIDs{}, err
	}
	if err := validateTaskIdempotencyKey(p.IdempotencyKey); err != nil {
		return reflectTaskIDs{}, err
	}
	return reflectTaskIDs{
		userID:       userID,
		userBookID:   bookID,
		reflectionID: reflectionID,
	}, nil
}
