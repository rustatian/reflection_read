package ai

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
)

const (
	// MaxVoiceSizeBytes caps inline audio payloads at 2 MiB.
	MaxVoiceSizeBytes = 2 * 1024 * 1024
	// MaxVoiceDurationSeconds caps voice clips at 5 minutes.
	MaxVoiceDurationSeconds = 300

	maxTitleRunes          = 300
	maxAuthorRunes         = 200
	maxNotesPerRequest     = 200
	maxTotalNoteRunes      = 80_000
	maxPriorReflections    = 10
	maxExistingActions     = 50
	maxBookSkills          = 20
	maxFocusSkills         = 20
	maxThemes              = 20
	maxRecentBooks         = 15
	maxSubjects            = 20
	maxSubjectRunes        = 100
	maxSkillNameRunes      = 60
	maxProfileFieldRunes   = 1_000
	skillSuggestTimeout    = 20 * time.Second
	noteSummaryTimeout     = 20 * time.Second
	noteChatTimeout        = 45 * time.Second
	transcribeCallTimeout  = 60 * time.Second
	generateCallTimeout    = 60 * time.Second
	reservationLeaseBuffer = 30 * time.Second
)

var (
	// ErrInvalidInput indicates malformed request bounds or unsupported content types.
	ErrInvalidInput = errors.New("invalid ai request")
	// ErrQuotaExceeded indicates the user reached their monthly fair-use quota.
	ErrQuotaExceeded = errors.New("monthly ai quota exceeded")
)

// ServiceConfig wires dependencies and fair-use limits for the stateless AiService.
type ServiceConfig struct {
	Pool                   *pgxpool.Pool
	Provider               Provider
	QuotaLimits            auth.QuotaLimits
	DailyAICostLimitMicros int64
	Logger                 *slog.Logger
	Now                    func() time.Time
}

// Service enforces fair-use quotas and relays ephemeral AI requests without storing content.
type Service struct {
	pool                   *pgxpool.Pool
	provider               Provider
	quotaLimits            auth.QuotaLimits
	dailyAICostLimitMicros int64
	logger                 *slog.Logger
	now                    func() time.Time
}

// ReaderProfileInput carries transient reader context for reflection prompts.
type ReaderProfileInput struct {
	DisplayName  string
	RoleHeadline string
	Bio          string
	FocusSkills  []string
}

// NoteInput carries one transient text or voice note for reflection prompts.
type NoteInput struct {
	ID        string
	Kind      string
	Content   string
	CreatedAt time.Time
}

// PriorReflectionInput carries one compact prior reflection summary for cross-book memory.
type PriorReflectionInput struct {
	BookTitle    string
	BookAuthor   string
	SummaryShort string
}

// ThemeShareInput carries one locally calculated reading theme share.
type ThemeShareInput struct {
	Name       string
	Percentage int32
	BookCount  int32
}

// TranscribeInput carries transient inline audio bytes for stateless transcription.
type TranscribeInput struct {
	AudioData       []byte
	ContentType     string
	DurationSeconds int32
	BookTitle       string
	BookAuthor      string
}

// ReflectInput carries transient book context and notes for stateless reflection synthesis.
type ReflectInput struct {
	Profile              ReaderProfileInput
	BookTitle            string
	BookAuthor           string
	BookSkills           []string
	Notes                []NoteInput
	PriorReflections     []PriorReflectionInput
	ExistingActions      []string
	ExistingThemes       []ExistingThemeInput
	ReflectAnswers       []ReflectAnswerInput
	SkipSuggestedActions bool
}

// InsightInput carries transient period totals and summaries for stateless insight synthesis.
type InsightInput struct {
	Period           string
	RoleHeadline     string
	FocusSkills      []string
	BooksRead        int32
	PagesRead        int32
	ActionsCompleted int32
	Themes           []ThemeShareInput
	RecentBooks      []string
	Reflections      []PriorReflectionInput
}

// SkillsInput carries transient book metadata for stateless skill suggestions.
type SkillsInput struct {
	Title    string
	Author   string
	Subjects []string
}

// SummarizeNoteInput carries transient note text and book metadata for one-sentence summarization.
type SummarizeNoteInput struct {
	Content    string
	BookTitle  string
	BookAuthor string
}

// NewService constructs a stateless AiService.
func NewService(cfg *ServiceConfig) *Service {
	svc := &Service{
		quotaLimits:            auth.DefaultQuotaLimits(),
		dailyAICostLimitMicros: db.DefaultDailyAICostLimitMicros,
		logger:                 slog.Default(),
		now:                    time.Now,
	}
	if cfg == nil {
		return svc
	}
	svc.pool = cfg.Pool
	svc.provider = cfg.Provider
	svc.quotaLimits = cfg.QuotaLimits.Normalize()
	svc.logger = cmp.Or(cfg.Logger, slog.Default())
	if cfg.Now != nil {
		svc.now = cfg.Now
	}
	if cfg.DailyAICostLimitMicros > 0 {
		svc.dailyAICostLimitMicros = cfg.DailyAICostLimitMicros
	}
	return svc
}

func (s *Service) runStateless[T any](
	ctx context.Context,
	userID uuid.UUID,
	operation string,
	defaultModel string,
	audioSeconds int32,
	timeout time.Duration,
	reserve func(now time.Time) (uuid.UUID, time.Time, error),
	call func(context.Context) (T, Usage, error),
) (T, error) {
	var zero T
	now := s.now().UTC()
	reservationID, usageAt, err := reserve(now)
	if err != nil {
		return zero, err
	}
	settled := false
	defer func() {
		if !settled && reservationID != uuid.Nil() {
			s.releaseQuotaReservation(ctx, userID, reservationID, operation)
		}
	}()

	callCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	res, usage, err := call(callCtx)
	if err != nil {
		errUsage, billable := usageFromError(err)
		if !billable {
			return zero, err
		}
		usage = errUsage
	}

	s.finalizeOrRecordUsage(ctx, userID, reservationID, operation, defaultModel, audioSeconds, usage, usageAt)
	settled = true
	if err != nil {
		return zero, err
	}
	return res, nil
}

// TranscribeAudio checks quotas, reserves a quota unit, calls the AI provider in memory, and records non-content usage telemetry.
func (s *Service) TranscribeAudio(ctx context.Context, userID uuid.UUID, in *TranscribeInput) (*TranscribeResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateTranscribeInput(in)
	if err != nil {
		return nil, err
	}
	return s.runStateless(
		ctx,
		userID,
		"transcribe",
		DefaultAIModel,
		validated.DurationSeconds,
		transcribeCallTimeout,
		func(now time.Time) (uuid.UUID, time.Time, error) {
			return s.reserveVoiceQuotaAndDailyCost(ctx, userID, validated.DurationSeconds, now, transcribeCallTimeout+reservationLeaseBuffer)
		},
		func(callCtx context.Context) (*TranscribeResult, Usage, error) {
			res, err := s.provider.TranscribeAudio(callCtx, validated)
			if err != nil {
				return nil, Usage{}, err
			}
			return res, res.Usage, nil
		},
	)
}

// GenerateReflection reserves a quota unit, generates a structured reflection in memory, and records non-content usage.
func (s *Service) GenerateReflection(ctx context.Context, userID uuid.UUID, in *ReflectInput) (*ReflectResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateReflectInput(in)
	if err != nil {
		return nil, err
	}
	return s.runStateless(
		ctx,
		userID,
		"reflect",
		DefaultAIModel,
		0,
		generateCallTimeout,
		func(now time.Time) (uuid.UUID, time.Time, error) {
			return s.reserveOperationCountQuotaAndDailyCost(ctx, userID, now, "reflect", s.quotaLimits.FreeReflections, s.quotaLimits.ProReflections, generateCallTimeout+reservationLeaseBuffer, "monthly reflection quota reached")
		},
		func(callCtx context.Context) (*ReflectResult, Usage, error) {
			res, err := s.provider.GenerateReflection(callCtx, validated)
			if err != nil {
				return nil, Usage{}, err
			}
			return res, res.Usage, nil
		},
	)
}

// GenerateInsight reserves a quota unit, synthesizes a period insight in memory, and records non-content usage.
func (s *Service) GenerateInsight(ctx context.Context, userID uuid.UUID, in *InsightInput) (*InsightResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateInsightInput(in)
	if err != nil {
		return nil, err
	}
	return s.runStateless(
		ctx,
		userID,
		"insight",
		DefaultAIModel,
		0,
		generateCallTimeout,
		func(now time.Time) (uuid.UUID, time.Time, error) {
			return s.reserveOperationCountQuotaAndDailyCost(ctx, userID, now, "insight", s.quotaLimits.FreeInsights, s.quotaLimits.ProInsights, generateCallTimeout+reservationLeaseBuffer, "monthly insight quota reached")
		},
		func(callCtx context.Context) (*InsightResult, Usage, error) {
			res, err := s.provider.GenerateInsight(callCtx, validated)
			if err != nil {
				return nil, Usage{}, err
			}
			return res, res.Usage, nil
		},
	)
}

// SuggestBookSkills checks the daily cost limit, suggests concise skill tags in memory, and records non-content usage.
func (s *Service) SuggestBookSkills(ctx context.Context, userID uuid.UUID, in *SkillsInput) (*SkillsResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateSkillsInput(in)
	if err != nil {
		return nil, err
	}
	return s.runStateless(
		ctx,
		userID,
		"suggest_skills",
		DefaultSkillModel,
		0,
		skillSuggestTimeout,
		func(now time.Time) (uuid.UUID, time.Time, error) {
			return uuid.Nil(), now, s.checkDailyCostOnly(ctx, now)
		},
		func(callCtx context.Context) (*SkillsResult, Usage, error) {
			res, err := s.provider.SuggestBookSkills(callCtx, validated)
			if err != nil {
				return nil, Usage{}, err
			}
			return res, res.Usage, nil
		},
	)
}

// SummarizeNote reserves a quota unit, summarizes a note in memory, and records non-content usage.
func (s *Service) SummarizeNote(ctx context.Context, userID uuid.UUID, in *SummarizeNoteInput) (*SummarizeNoteResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateSummarizeNoteInput(in)
	if err != nil {
		return nil, err
	}
	return s.runStateless(
		ctx,
		userID,
		"summarize_note",
		DefaultSkillModel,
		0,
		noteSummaryTimeout,
		func(now time.Time) (uuid.UUID, time.Time, error) {
			return s.reserveOperationCountQuotaAndDailyCost(ctx, userID, now, "summarize_note", s.quotaLimits.FreeNoteSummaries, s.quotaLimits.ProNoteSummaries, noteSummaryTimeout+reservationLeaseBuffer, "monthly note summary quota reached")
		},
		func(callCtx context.Context) (*SummarizeNoteResult, Usage, error) {
			res, err := s.provider.SummarizeNote(callCtx, validated)
			if err != nil {
				return nil, Usage{}, err
			}
			return res, res.Usage, nil
		},
	)
}

const (
	reserveVoiceQuotaSQL = `
		WITH expired AS (
			DELETE FROM usage_reservations
			WHERE user_id = $1 AND operation = $2 AND expires_at <= $3
		),
		usage AS (
			SELECT
				COALESCE((
					SELECT SUM(audio_seconds)
					FROM usage_ledger
					WHERE user_id = $1 AND operation = $2 AND created_at >= $4 AND created_at < $5
				), 0) +
				COALESCE((
					SELECT SUM(audio_seconds)
					FROM usage_reservations
					WHERE user_id = $1 AND operation = $2 AND created_at >= $4 AND created_at < $5 AND expires_at > $3
				), 0) AS used
		)
		INSERT INTO usage_reservations (id, user_id, operation, audio_seconds, expires_at, created_at)
		SELECT $6, $1, $2, $7::integer, $8, $3
		FROM usage
		WHERE usage.used + $7::integer <= $9::bigint
		RETURNING id::text`

	reserveCountQuotaSQL = `
		WITH expired AS (
			DELETE FROM usage_reservations
			WHERE user_id = $1 AND operation = $2 AND expires_at <= $3
		),
		usage AS (
			SELECT
				(
					SELECT COUNT(*)
					FROM usage_ledger
					WHERE user_id = $1 AND operation = $2 AND created_at >= $4 AND created_at < $5
				) +
				(
					SELECT COUNT(*)
					FROM usage_reservations
					WHERE user_id = $1 AND operation = $2 AND created_at >= $4 AND created_at < $5 AND expires_at > $3
				) AS used
		)
		INSERT INTO usage_reservations (id, user_id, operation, audio_seconds, expires_at, created_at)
		SELECT $6, $1, $2, 0, $7, $3
		FROM usage
		WHERE usage.used < $8::bigint
		RETURNING id::text`

	finalizeUsageSQL = `
		WITH released AS (
			DELETE FROM usage_reservations
			WHERE user_id = $1 AND id = $2
		)
		INSERT INTO usage_ledger (
			id, user_id, idempotency_key, operation, model, audio_seconds, input_tokens, output_tokens, cost_micros, created_at
		) VALUES ($2, $1, $3, $4, $5, $6, $7, $8, $9, $10)
		ON CONFLICT (user_id, idempotency_key) DO NOTHING`

	recordUsageSQL = `
		INSERT INTO usage_ledger (
			id, user_id, idempotency_key, operation, model, audio_seconds, input_tokens, output_tokens, cost_micros, created_at
		) VALUES ($2, $1, $3, $4, $5, $6, $7, $8, $9, $10)
		ON CONFLICT (user_id, idempotency_key) DO NOTHING`
)

func (s *Service) reserveMonthlyQuotaAndDailyCost(
	ctx context.Context,
	userID uuid.UUID,
	now time.Time,
	operation string,
	audioSeconds int32,
	freeLimit, proLimit int,
	leaseDuration time.Duration,
	exceededMsg string,
) (uuid.UUID, time.Time, error) {
	if s.pool == nil {
		return uuid.Nil(), now, nil
	}
	reservationID := uuid.NewV7()
	leaseNow := now
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		// Check the global daily circuit breaker and entitlement before taking the per-operation advisory lock.
		if err := db.CheckDailyAICostLimit(ctx, tx, now, s.dailyAICostLimitMicros); err != nil {
			return err
		}
		isPro, err := auth.HasActiveProTx(ctx, tx, userID, now)
		if err != nil {
			return err
		}
		limit := freeLimit
		if isPro {
			limit = proLimit
		}
		// Scope the advisory lock to (user_id, operation) so unrelated AI operations do not block each other.
		if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(hashtextextended('tenant_ai_quota:' || $1 || ':' || $2, 0))", userID.String(), operation); err != nil {
			return fmt.Errorf("lock tenant ai quota: %w", err)
		}
		leaseNow = s.now().UTC()
		monthStart, monthEnd := utcMonthWindow(leaseNow)
		expiresAt := leaseNow.Add(leaseDuration)

		var insertedID string
		if audioSeconds > 0 {
			err = tx.QueryRow(ctx, reserveVoiceQuotaSQL,
				userID.String(), operation, leaseNow, monthStart, monthEnd, reservationID.String(), audioSeconds, expiresAt, int64(limit)*60,
			).Scan(&insertedID)
		} else {
			err = tx.QueryRow(ctx, reserveCountQuotaSQL,
				userID.String(), operation, leaseNow, monthStart, monthEnd, reservationID.String(), expiresAt, int64(limit),
			).Scan(&insertedID)
		}
		if errors.Is(err, pgx.ErrNoRows) {
			return fmt.Errorf("%w: %s", ErrQuotaExceeded, exceededMsg)
		}
		if err != nil {
			return fmt.Errorf("reserve %s quota: %w", operation, err)
		}
		return nil
	})
	if err != nil {
		return uuid.Nil(), time.Time{}, err
	}
	return reservationID, leaseNow, nil
}

func (s *Service) reserveVoiceQuotaAndDailyCost(ctx context.Context, userID uuid.UUID, requestedSec int32, now time.Time, leaseDuration time.Duration) (uuid.UUID, time.Time, error) {
	return s.reserveMonthlyQuotaAndDailyCost(ctx, userID, now, "transcribe", requestedSec, s.quotaLimits.FreeVoiceMinutes, s.quotaLimits.ProVoiceMinutes, leaseDuration, "monthly voice transcription quota reached")
}

func (s *Service) reserveOperationCountQuotaAndDailyCost(ctx context.Context, userID uuid.UUID, now time.Time, operation string, freeLimit, proLimit int, leaseDuration time.Duration, exceededMsg string) (uuid.UUID, time.Time, error) {
	return s.reserveMonthlyQuotaAndDailyCost(ctx, userID, now, operation, 0, freeLimit, proLimit, leaseDuration, exceededMsg)
}

func (s *Service) checkDailyCostOnly(ctx context.Context, now time.Time) error {
	if s.pool == nil {
		return nil
	}
	return db.CheckDailyAICostLimit(ctx, s.pool, now, s.dailyAICostLimitMicros)
}

func (s *Service) finalizeOrRecordUsage(ctx context.Context, userID, reservationID uuid.UUID, operation, defaultModel string, audioSeconds int32, usage Usage, now time.Time) {
	if s.pool == nil {
		return
	}
	baseCtx := context.WithoutCancel(ctx)
	model := cmp.Or(usage.Model, defaultModel, DefaultAIModel)
	query := recordUsageSQL
	ledgerID := reservationID
	if ledgerID != uuid.Nil() {
		query = finalizeUsageSQL
	} else {
		ledgerID = uuid.NewV7()
	}
	inTok := max(0, usage.InputTokens)
	outTok := max(0, usage.OutputTokens)
	cost := max(0, usage.CostMicros)
	sec := max(0, audioSeconds)

	var err error
	for attempt := range 2 {
		if attempt > 0 {
			timer := time.NewTimer(100 * time.Millisecond)
			select {
			case <-timer.C:
			case <-baseCtx.Done():
				timer.Stop()
			}
		}
		attemptCtx, cancel := context.WithTimeout(baseCtx, 5*time.Second)
		err = db.WithTenantTx(attemptCtx, s.pool, userID, func(tx pgx.Tx) error {
			// Pass id (UUID) and idempotency_key (TEXT) as separate parameters to avoid PostgreSQL type conflicts.
			_, insErr := tx.Exec(attemptCtx, query,
				userID.String(), ledgerID.String(), ledgerID.String(), operation, model, sec, inTok, outTok, cost, now,
			)
			return insErr
		})
		cancel()
		if err == nil {
			return
		}
		if !isRetryableUsageWriteError(err) {
			break
		}
	}
	s.logger.ErrorContext(baseCtx, "record stateless ai usage failed",
		slog.String("operation", operation),
		slog.Int("input_tokens", int(inTok)),
		slog.Int("output_tokens", int(outTok)),
		slog.Int64("cost_micros", cost),
		slog.String("error", err.Error()),
	)
}

func isRetryableUsageWriteError(err error) bool {
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if pgErr, ok := errors.AsType[*pgconn.PgError](err); ok && len(pgErr.Code) >= 2 {
		switch pgErr.Code[:2] {
		case "22", "23", "42":
			return false
		}
	}
	return true
}

func (s *Service) releaseQuotaReservation(ctx context.Context, userID, reservationID uuid.UUID, operation string) {
	if s.pool == nil || reservationID == uuid.Nil() {
		return
	}
	releaseCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	err := db.WithTenantTx(releaseCtx, s.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(releaseCtx, `DELETE FROM usage_reservations WHERE user_id = $1 AND id = $2`, userID.String(), reservationID.String())
		return err
	})
	if err != nil {
		s.logger.WarnContext(releaseCtx, "release stateless ai quota reservation failed", slog.String("operation", operation), slog.String("error", err.Error()))
	}
}

func utcMonthWindow(now time.Time) (time.Time, time.Time) {
	u := now.UTC()
	start := time.Date(u.Year(), u.Month(), 1, 0, 0, 0, 0, time.UTC)
	return start, start.AddDate(0, 1, 0)
}

func validateTranscribeInput(in *TranscribeInput) (*TranscribeInput, error) {
	if in == nil {
		return nil, fmt.Errorf("%w: input is required", ErrInvalidInput)
	}
	if len(in.AudioData) < 1 || len(in.AudioData) > MaxVoiceSizeBytes {
		return nil, fmt.Errorf("%w: audio_data must be between 1 and %d bytes", ErrInvalidInput, MaxVoiceSizeBytes)
	}
	mime, ok := normalizeAudioMIMEType(in.ContentType)
	if !ok {
		return nil, fmt.Errorf("%w: unsupported audio content_type", ErrInvalidInput)
	}
	if in.DurationSeconds < 1 || in.DurationSeconds > MaxVoiceDurationSeconds {
		return nil, fmt.Errorf("%w: duration_seconds must be between 1 and %d", ErrInvalidInput, MaxVoiceDurationSeconds)
	}
	title := strings.TrimSpace(in.BookTitle)
	author := strings.TrimSpace(in.BookAuthor)
	if utf8.RuneCountInString(title) > maxTitleRunes || utf8.RuneCountInString(author) > maxAuthorRunes {
		return nil, fmt.Errorf("%w: book metadata exceeds maximum length", ErrInvalidInput)
	}
	return &TranscribeInput{
		AudioData:       in.AudioData,
		ContentType:     mime,
		DurationSeconds: in.DurationSeconds,
		BookTitle:       title,
		BookAuthor:      author,
	}, nil
}

func normalizeAudioMIMEType(raw string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "audio/mp4", "audio/m4a", "audio/x-m4a":
		return "audio/mp4", true
	case "audio/aac", "audio/mpeg", "audio/wav", "audio/webm":
		return strings.ToLower(strings.TrimSpace(raw)), true
	default:
		return "", false
	}
}

func validateReflectInput(in *ReflectInput) (*ReflectInput, error) {
	if in == nil {
		return nil, fmt.Errorf("%w: input is required", ErrInvalidInput)
	}
	title, author, err := validateBookMeta(in.BookTitle, in.BookAuthor, true)
	if err != nil {
		return nil, err
	}
	notes, err := validateStatelessNotes(in.Notes, true)
	if err != nil {
		return nil, err
	}
	existingThemes, err := validateExistingThemes(in.ExistingThemes)
	if err != nil {
		return nil, err
	}
	reflectAnswers, err := validateReflectAnswers(in.ReflectAnswers)
	if err != nil {
		return nil, err
	}

	priors := make([]PriorReflectionInput, 0, min(len(in.PriorReflections), maxPriorReflections))
	for _, pr := range in.PriorReflections {
		if len(priors) == maxPriorReflections {
			break
		}
		summary := truncateRunes(strings.TrimSpace(pr.SummaryShort), maxSummaryShortRunes)
		if summary == "" {
			continue
		}
		priors = append(priors, PriorReflectionInput{
			BookTitle:    truncateRunes(strings.TrimSpace(pr.BookTitle), maxTitleRunes),
			BookAuthor:   truncateRunes(strings.TrimSpace(pr.BookAuthor), maxAuthorRunes),
			SummaryShort: summary,
		})
	}

	return &ReflectInput{
		Profile:              normalizeReaderProfile(in.Profile),
		BookTitle:            title,
		BookAuthor:           author,
		BookSkills:           trimList(in.BookSkills, maxBookSkills, maxSkillNameRunes),
		Notes:                notes,
		PriorReflections:     priors,
		ExistingActions:      trimList(in.ExistingActions, maxExistingActions, maxActionTextRunes),
		ExistingThemes:       existingThemes,
		ReflectAnswers:       reflectAnswers,
		SkipSuggestedActions: in.SkipSuggestedActions,
	}, nil
}

func validateInsightInput(in *InsightInput) (*InsightInput, error) {
	if in == nil {
		return nil, fmt.Errorf("%w: input is required", ErrInvalidInput)
	}
	period := strings.TrimSpace(in.Period)
	if period != "3m" && period != "year" && period != "all" {
		return nil, fmt.Errorf("%w: period must be 3m, year, or all", ErrInvalidInput)
	}
	if in.BooksRead < 0 || in.PagesRead < 0 || in.ActionsCompleted < 0 {
		return nil, fmt.Errorf("%w: totals must be non-negative", ErrInvalidInput)
	}

	themes := make([]ThemeShareInput, 0, min(len(in.Themes), maxThemes))
	for _, th := range in.Themes {
		if len(themes) == maxThemes {
			break
		}
		name := truncateRunes(strings.TrimSpace(th.Name), maxSkillNameRunes)
		if name == "" {
			continue
		}
		themes = append(themes, ThemeShareInput{
			Name:       name,
			Percentage: max(0, min(100, th.Percentage)),
			BookCount:  max(0, th.BookCount),
		})
	}

	reflections := make([]PriorReflectionInput, 0, min(len(in.Reflections), maxPriorReflections))
	for _, r := range in.Reflections {
		if len(reflections) == maxPriorReflections {
			break
		}
		summary := truncateRunes(strings.TrimSpace(r.SummaryShort), maxSummaryShortRunes)
		if summary == "" {
			continue
		}
		reflections = append(reflections, PriorReflectionInput{
			BookTitle:    truncateRunes(strings.TrimSpace(r.BookTitle), maxTitleRunes),
			BookAuthor:   truncateRunes(strings.TrimSpace(r.BookAuthor), maxAuthorRunes),
			SummaryShort: summary,
		})
	}

	return &InsightInput{
		Period:           period,
		RoleHeadline:     truncateRunes(strings.TrimSpace(in.RoleHeadline), maxAuthorRunes),
		FocusSkills:      trimList(in.FocusSkills, maxFocusSkills, maxSkillNameRunes),
		BooksRead:        in.BooksRead,
		PagesRead:        in.PagesRead,
		ActionsCompleted: in.ActionsCompleted,
		Themes:           themes,
		RecentBooks:      trimList(in.RecentBooks, maxRecentBooks, maxTitleRunes),
		Reflections:      reflections,
	}, nil
}

func validateSkillsInput(in *SkillsInput) (*SkillsInput, error) {
	if in == nil {
		return nil, fmt.Errorf("%w: input is required", ErrInvalidInput)
	}
	title := strings.TrimSpace(in.Title)
	author := strings.TrimSpace(in.Author)
	if title == "" || utf8.RuneCountInString(title) > maxTitleRunes {
		return nil, fmt.Errorf("%w: title must be 1 to %d characters", ErrInvalidInput, maxTitleRunes)
	}
	if author == "" || utf8.RuneCountInString(author) > maxAuthorRunes {
		return nil, fmt.Errorf("%w: author must be 1 to %d characters", ErrInvalidInput, maxAuthorRunes)
	}
	return &SkillsInput{
		Title:    title,
		Author:   author,
		Subjects: trimList(in.Subjects, maxSubjects, maxSubjectRunes),
	}, nil
}

func validateSummarizeNoteInput(in *SummarizeNoteInput) (*SummarizeNoteInput, error) {
	if in == nil {
		return nil, fmt.Errorf("%w: input is required", ErrInvalidInput)
	}
	content := strings.TrimSpace(in.Content)
	contentRunes := utf8.RuneCountInString(content)
	if contentRunes < 1 || contentRunes > maxNoteSummaryContentRunes {
		return nil, fmt.Errorf("%w: content must be 1 to %d characters", ErrInvalidInput, maxNoteSummaryContentRunes)
	}
	title := strings.TrimSpace(in.BookTitle)
	author := strings.TrimSpace(in.BookAuthor)
	if utf8.RuneCountInString(title) > maxTitleRunes {
		return nil, fmt.Errorf("%w: book_title must be at most %d characters", ErrInvalidInput, maxTitleRunes)
	}
	if utf8.RuneCountInString(author) > maxAuthorRunes {
		return nil, fmt.Errorf("%w: book_author must be at most %d characters", ErrInvalidInput, maxAuthorRunes)
	}
	return &SummarizeNoteInput{
		Content:    content,
		BookTitle:  title,
		BookAuthor: author,
	}, nil
}

func trimList(items []string, maxItems, maxRunes int) []string {
	out := make([]string, 0, min(len(items), maxItems))
	for _, item := range items {
		if len(out) == maxItems {
			break
		}
		trimmed := truncateRunes(strings.TrimSpace(item), maxRunes)
		if trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}
