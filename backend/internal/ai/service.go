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
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
)

const (
	// MaxVoiceSizeBytes caps inline audio payloads at 2 MiB.
	MaxVoiceSizeBytes = 2 * 1024 * 1024
	// MaxVoiceDurationSeconds caps voice clips at 5 minutes.
	MaxVoiceDurationSeconds = 300

	maxTitleRunes         = 300
	maxAuthorRunes        = 200
	maxNotesPerRequest    = 200
	maxTotalNoteRunes     = 80_000
	maxPriorReflections   = 10
	maxExistingActions    = 50
	maxBookSkills         = 20
	maxFocusSkills        = 20
	maxThemes             = 20
	maxRecentBooks        = 15
	maxSubjects           = 20
	maxSubjectRunes       = 100
	maxSkillNameRunes     = 60
	maxProfileFieldRunes  = 1_000
	skillSuggestTimeout   = 20 * time.Second
	noteSummaryTimeout    = 20 * time.Second
	transcribeCallTimeout = 60 * time.Second
	generateCallTimeout   = 60 * time.Second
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
	FreeVoiceMinutesLimit  int
	ProVoiceMinutesLimit   int
	FreeReflectionsLimit   int
	ProReflectionsLimit    int
	FreeInsightsLimit      int
	ProInsightsLimit       int
	FreeNoteSummariesLimit int
	ProNoteSummariesLimit  int
	DailyAICostLimitMicros int64
	Logger                 *slog.Logger
	Now                    func() time.Time
}

// Service enforces fair-use quotas and relays ephemeral AI requests without storing content.
type Service struct {
	pool                   *pgxpool.Pool
	provider               Provider
	freeVoiceMinutesLimit  int
	proVoiceMinutesLimit   int
	freeReflectionsLimit   int
	proReflectionsLimit    int
	freeInsightsLimit      int
	proInsightsLimit       int
	freeNoteSummariesLimit int
	proNoteSummariesLimit  int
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
	Kind    string
	Content string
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
	Profile          ReaderProfileInput
	BookTitle        string
	BookAuthor       string
	BookSkills       []string
	Notes            []NoteInput
	PriorReflections []PriorReflectionInput
	ExistingActions  []string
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
	defaults := auth.DefaultQuotaLimits()
	svc := &Service{
		freeVoiceMinutesLimit:  defaults.FreeVoiceMinutes,
		proVoiceMinutesLimit:   defaults.ProVoiceMinutes,
		freeReflectionsLimit:   defaults.FreeReflections,
		proReflectionsLimit:    defaults.ProReflections,
		freeInsightsLimit:      defaults.FreeInsights,
		proInsightsLimit:       defaults.ProInsights,
		freeNoteSummariesLimit: defaults.FreeNoteSummaries,
		proNoteSummariesLimit:  defaults.ProNoteSummaries,
		dailyAICostLimitMicros: db.DefaultDailyAICostLimitMicros,
		logger:                 slog.Default(),
		now:                    time.Now,
	}
	if cfg == nil {
		return svc
	}
	svc.pool = cfg.Pool
	svc.provider = cfg.Provider
	svc.logger = cmp.Or(cfg.Logger, slog.Default())
	if cfg.Now != nil {
		svc.now = cfg.Now
	}
	if cfg.FreeVoiceMinutesLimit > 0 {
		svc.freeVoiceMinutesLimit = cfg.FreeVoiceMinutesLimit
	}
	if cfg.ProVoiceMinutesLimit > 0 {
		svc.proVoiceMinutesLimit = cfg.ProVoiceMinutesLimit
	}
	if cfg.FreeReflectionsLimit > 0 {
		svc.freeReflectionsLimit = cfg.FreeReflectionsLimit
	}
	if cfg.ProReflectionsLimit > 0 {
		svc.proReflectionsLimit = cfg.ProReflectionsLimit
	}
	if cfg.FreeInsightsLimit > 0 {
		svc.freeInsightsLimit = cfg.FreeInsightsLimit
	}
	if cfg.ProInsightsLimit > 0 {
		svc.proInsightsLimit = cfg.ProInsightsLimit
	}
	if cfg.FreeNoteSummariesLimit > 0 {
		svc.freeNoteSummariesLimit = cfg.FreeNoteSummariesLimit
	}
	if cfg.ProNoteSummariesLimit > 0 {
		svc.proNoteSummariesLimit = cfg.ProNoteSummariesLimit
	}
	if cfg.DailyAICostLimitMicros > 0 {
		svc.dailyAICostLimitMicros = cfg.DailyAICostLimitMicros
	}
	return svc
}

// TranscribeAudio checks quotas, calls the AI provider in memory, and records non-content usage telemetry.
func (s *Service) TranscribeAudio(ctx context.Context, userID uuid.UUID, in *TranscribeInput) (*TranscribeResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateTranscribeInput(in)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	if err := s.checkVoiceQuotaAndDailyCost(ctx, userID, validated.DurationSeconds, now); err != nil {
		return nil, err
	}

	callCtx, cancel := context.WithTimeout(ctx, transcribeCallTimeout)
	defer cancel()

	res, err := s.provider.TranscribeAudio(callCtx, validated)
	if err != nil {
		return nil, err
	}

	s.recordUsageBestEffort(ctx, userID, "transcribe", validated.DurationSeconds, res.Usage)
	return res, nil
}

// GenerateReflection checks quotas, generates a structured reflection in memory, and records non-content usage.
func (s *Service) GenerateReflection(ctx context.Context, userID uuid.UUID, in *ReflectInput) (*ReflectResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateReflectInput(in)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	if err := s.checkReflectionQuotaAndDailyCost(ctx, userID, now); err != nil {
		return nil, err
	}

	callCtx, cancel := context.WithTimeout(ctx, generateCallTimeout)
	defer cancel()

	res, err := s.provider.GenerateReflection(callCtx, validated)
	if err != nil {
		return nil, err
	}

	s.recordUsageBestEffort(ctx, userID, "reflect", 0, res.Usage)
	return res, nil
}

// GenerateInsight checks monthly insight quota and daily cost limit, synthesizes a period insight in memory, and records non-content usage.
func (s *Service) GenerateInsight(ctx context.Context, userID uuid.UUID, in *InsightInput) (*InsightResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateInsightInput(in)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	if err := s.checkInsightQuotaAndDailyCost(ctx, userID, now); err != nil {
		return nil, err
	}

	callCtx, cancel := context.WithTimeout(ctx, generateCallTimeout)
	defer cancel()

	res, err := s.provider.GenerateInsight(callCtx, validated)
	if err != nil {
		return nil, err
	}

	s.recordUsageBestEffort(ctx, userID, "insight", 0, res.Usage)
	return res, nil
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

	now := s.now().UTC()
	if err := s.checkDailyCostOnly(ctx, now); err != nil {
		return nil, err
	}

	callCtx, cancel := context.WithTimeout(ctx, skillSuggestTimeout)
	defer cancel()

	res, err := s.provider.SuggestBookSkills(callCtx, validated)
	if err != nil {
		return nil, err
	}

	s.recordUsageBestEffort(ctx, userID, "suggest_skills", 0, res.Usage)
	return res, nil
}

// SummarizeNote checks monthly quota and daily cost limit, summarizes a note in memory, and records non-content usage.
func (s *Service) SummarizeNote(ctx context.Context, userID uuid.UUID, in *SummarizeNoteInput) (*SummarizeNoteResult, error) {
	if s.provider == nil {
		return nil, errors.New("ai provider is not configured")
	}
	validated, err := validateSummarizeNoteInput(in)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	if err := s.checkNoteSummaryQuotaAndDailyCost(ctx, userID, now); err != nil {
		return nil, err
	}

	callCtx, cancel := context.WithTimeout(ctx, noteSummaryTimeout)
	defer cancel()

	res, err := s.provider.SummarizeNote(callCtx, validated)
	if err != nil {
		return nil, err
	}

	s.recordUsageBestEffort(ctx, userID, "summarize_note", 0, res.Usage)
	return res, nil
}

func (s *Service) checkVoiceQuotaAndDailyCost(ctx context.Context, userID uuid.UUID, requestedSec int32, now time.Time) error {
	if s.pool == nil {
		return nil
	}
	return db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if err := db.CheckDailyAICostLimit(ctx, tx, now, s.dailyAICostLimitMicros); err != nil {
			return err
		}
		isPro, err := auth.HasActiveProTx(ctx, tx, userID, now)
		if err != nil {
			return err
		}
		limitMinutes := s.freeVoiceMinutesLimit
		if isPro {
			limitMinutes = s.proVoiceMinutesLimit
		}
		monthStart, monthEnd := utcMonthWindow(now)
		var usedSec int64
		if err := tx.QueryRow(ctx, `
			SELECT COALESCE(SUM(audio_seconds), 0)
			FROM usage_ledger
			WHERE user_id = $1 AND operation = 'transcribe' AND created_at >= $2 AND created_at < $3
		`, userID.String(), monthStart, monthEnd).Scan(&usedSec); err != nil {
			return fmt.Errorf("sum monthly voice usage: %w", err)
		}
		if usedSec+int64(requestedSec) > int64(limitMinutes)*60 {
			return fmt.Errorf("%w: monthly voice transcription quota reached", ErrQuotaExceeded)
		}
		return nil
	})
}

func (s *Service) checkReflectionQuotaAndDailyCost(ctx context.Context, userID uuid.UUID, now time.Time) error {
	return s.checkOperationCountQuotaAndDailyCost(ctx, userID, now, "reflect", s.freeReflectionsLimit, s.proReflectionsLimit, "monthly reflection quota reached")
}

func (s *Service) checkInsightQuotaAndDailyCost(ctx context.Context, userID uuid.UUID, now time.Time) error {
	return s.checkOperationCountQuotaAndDailyCost(ctx, userID, now, "insight", s.freeInsightsLimit, s.proInsightsLimit, "monthly insight quota reached")
}

func (s *Service) checkNoteSummaryQuotaAndDailyCost(ctx context.Context, userID uuid.UUID, now time.Time) error {
	return s.checkOperationCountQuotaAndDailyCost(ctx, userID, now, "summarize_note", s.freeNoteSummariesLimit, s.proNoteSummariesLimit, "monthly note summary quota reached")
}

func (s *Service) checkOperationCountQuotaAndDailyCost(ctx context.Context, userID uuid.UUID, now time.Time, operation string, freeLimit, proLimit int, exceededMsg string) error {
	if s.pool == nil {
		return nil
	}
	return db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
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
		monthStart, monthEnd := utcMonthWindow(now)
		var usedCount int64
		if err := tx.QueryRow(ctx, `
			SELECT COUNT(*)
			FROM usage_ledger
			WHERE user_id = $1 AND operation = $2 AND created_at >= $3 AND created_at < $4
		`, userID.String(), operation, monthStart, monthEnd).Scan(&usedCount); err != nil {
			return fmt.Errorf("count monthly %s usage: %w", operation, err)
		}
		if usedCount >= int64(limit) {
			return fmt.Errorf("%w: %s", ErrQuotaExceeded, exceededMsg)
		}
		return nil
	})
}

func (s *Service) checkDailyCostOnly(ctx context.Context, now time.Time) error {
	if s.pool == nil {
		return nil
	}
	return db.CheckDailyAICostLimit(ctx, s.pool, now, s.dailyAICostLimitMicros)
}

func (s *Service) recordUsageBestEffort(ctx context.Context, userID uuid.UUID, operation string, audioSeconds int32, usage Usage) {
	if s.pool == nil {
		return
	}
	recordCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	err := db.WithTenantTx(recordCtx, s.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(recordCtx, `
			INSERT INTO usage_ledger (
				user_id, idempotency_key, operation, model, audio_seconds, input_tokens, output_tokens, cost_micros
			) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
			ON CONFLICT (user_id, idempotency_key) DO NOTHING
		`, userID.String(), uuid.NewV7().String(), operation, cmp.Or(usage.Model, DefaultAIModel), max(0, audioSeconds), max(0, usage.InputTokens), max(0, usage.OutputTokens), max(0, usage.CostMicros))
		return err
	})
	if err != nil {
		s.logger.WarnContext(recordCtx, "record stateless ai usage failed", slog.String("operation", operation), slog.String("error", err.Error()))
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
	title := strings.TrimSpace(in.BookTitle)
	author := strings.TrimSpace(in.BookAuthor)
	if title == "" || utf8.RuneCountInString(title) > maxTitleRunes {
		return nil, fmt.Errorf("%w: book_title must be 1 to %d characters", ErrInvalidInput, maxTitleRunes)
	}
	if author == "" || utf8.RuneCountInString(author) > maxAuthorRunes {
		return nil, fmt.Errorf("%w: book_author must be 1 to %d characters", ErrInvalidInput, maxAuthorRunes)
	}
	if len(in.Notes) == 0 || len(in.Notes) > maxNotesPerRequest {
		return nil, fmt.Errorf("%w: notes must contain 1 to %d items", ErrInvalidInput, maxNotesPerRequest)
	}

	notes := make([]NoteInput, 0, len(in.Notes))
	totalRunes := 0
	for _, n := range in.Notes {
		content := strings.TrimSpace(n.Content)
		if content == "" {
			continue
		}
		totalRunes += utf8.RuneCountInString(content)
		if totalRunes > maxTotalNoteRunes {
			return nil, fmt.Errorf("%w: combined note text exceeds %d characters", ErrInvalidInput, maxTotalNoteRunes)
		}
		kind := "text"
		if strings.EqualFold(strings.TrimSpace(n.Kind), "voice") {
			kind = "voice"
		}
		notes = append(notes, NoteInput{Kind: kind, Content: content})
	}
	if len(notes) == 0 {
		return nil, fmt.Errorf("%w: at least one non-empty note is required", ErrInvalidInput)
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
		Profile: ReaderProfileInput{
			DisplayName:  truncateRunes(strings.TrimSpace(in.Profile.DisplayName), maxAuthorRunes),
			RoleHeadline: truncateRunes(strings.TrimSpace(in.Profile.RoleHeadline), maxAuthorRunes),
			Bio:          truncateRunes(strings.TrimSpace(in.Profile.Bio), maxProfileFieldRunes),
			FocusSkills:  trimList(in.Profile.FocusSkills, maxFocusSkills, maxSkillNameRunes),
		},
		BookTitle:        title,
		BookAuthor:       author,
		BookSkills:       trimList(in.BookSkills, maxBookSkills, maxSkillNameRunes),
		Notes:            notes,
		PriorReflections: priors,
		ExistingActions:  trimList(in.ExistingActions, maxExistingActions, maxActionTextRunes),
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
