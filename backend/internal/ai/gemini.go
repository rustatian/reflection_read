package ai

import (
	"cmp"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"strings"
	"unicode/utf8"

	"google.golang.org/genai"
)

const (
	// DefaultAIModel is the Vertex AI Gemini model for transcription, reflections, and insights.
	DefaultAIModel = "gemini-4-hydrogen"
	// DefaultSkillModel is the Vertex AI Gemini model for skill tag suggestions and note summaries.
	DefaultSkillModel = "gemini-3.5-flash-lite"
	// DefaultGeminiLocation is the EU Vertex AI endpoint location.
	DefaultGeminiLocation = "eu"

	defaultAIInputMicrosPerMillion     int64 = 1_500_000
	defaultAIOutputMicrosPerMillion    int64 = 7_500_000
	defaultSkillInputMicrosPerMillion  int64 = 100_000
	defaultSkillOutputMicrosPerMillion int64 = 400_000

	maxTranscriptRunes         = 20_000
	maxSectionTextRunes        = 4_000
	maxSummaryShortRunes       = 1_000
	maxActionTextRunes         = 500
	maxKeyInsightRunes         = 1_000
	maxNoteSummaryContentRunes = 20_000
	maxNoteSummaryRunes        = 240
	minSuggestedActionsCount   = 1
	maxSuggestedActionsCount   = 3
	minSuggestedSkillsCount    = 3
	maxSuggestedSkillsCount    = 4
	maxSuggestedSkillRunes     = 60
)

// Provider executes stateless EU Vertex AI operations in memory without storing payloads.
type Provider interface {
	TranscribeAudio(ctx context.Context, in *TranscribeInput) (*TranscribeResult, error)
	GenerateReflection(ctx context.Context, in *ReflectInput) (*ReflectResult, error)
	GenerateInsight(ctx context.Context, in *InsightInput) (*InsightResult, error)
	SuggestBookSkills(ctx context.Context, in *SkillsInput) (*SkillsResult, error)
	SummarizeNote(ctx context.Context, in *SummarizeNoteInput) (*SummarizeNoteResult, error)
	AskBookNotes(ctx context.Context, in *AskBookNotesInput) (*AskBookNotesResult, error)
	GenerateReflectQuestion(ctx context.Context, in *ReflectQuestionInput) (*ReflectQuestionResult, error)
	SuggestActionOptions(ctx context.Context, in *ActionOptionsInput) (*ActionOptionsResult, error)
}

// GeminiConfig configures the Vertex AI Gemini client for stateless AiService RPCs.
type GeminiConfig struct {
	Project    string
	Location   string
	AIModel    string
	SkillModel string
}

// Usage captures non-content token and cost telemetry including thinking tokens.
type Usage struct {
	Model        string
	InputTokens  int32
	OutputTokens int32
	CostMicros   int64
}

// TranscribeResult holds an ephemeral audio transcript and its token usage.
type TranscribeResult struct {
	Transcript string
	Usage      Usage
}

// ReflectResult holds a structured book reflection, clickable themes, and token usage.
type ReflectResult struct {
	WhatStayed                  string
	WhereStuck                  string
	AhaMoments                  string
	PersonalConnections         string
	SuggestedActions            []string
	SummaryShort                string
	Themes                      []ReflectionTheme
	PersonalConnectionsAnswerID string
	Usage                       Usage
}

// InsightResult holds a synthesized period insight and its token usage.
type InsightResult struct {
	KeyInsight string
	Usage      Usage
}

// SkillsResult holds suggested skill tags and token usage.
type SkillsResult struct {
	Skills []string
	Usage  Usage
}

// SummarizeNoteResult holds a concise one-sentence note summary and token usage.
type SummarizeNoteResult struct {
	Summary string
	Usage   Usage
}

// GeminiClient calls Vertex AI Gemini synchronously using in-memory inputs only.
type GeminiClient struct {
	client     *genai.Client
	aiModel    string
	skillModel string
}

// NewGeminiClient constructs a Vertex AI Gemini client targeting the configured EU location.
func NewGeminiClient(ctx context.Context, cfg *GeminiConfig) (*GeminiClient, error) {
	if cfg == nil || strings.TrimSpace(cfg.Project) == "" {
		return nil, errors.New("gemini vertex project is required")
	}

	location := cmp.Or(strings.TrimSpace(cfg.Location), DefaultGeminiLocation)
	aiModel := cmp.Or(strings.TrimSpace(cfg.AIModel), DefaultAIModel)
	skillModel := cmp.Or(strings.TrimSpace(cfg.SkillModel), DefaultSkillModel)

	client, err := genai.NewClient(ctx, &genai.ClientConfig{
		Backend:  genai.BackendVertexAI,
		Project:  strings.TrimSpace(cfg.Project),
		Location: location,
	})
	if err != nil {
		return nil, fmt.Errorf("create vertex ai genai client: %w", err)
	}

	return &GeminiClient{
		client:     client,
		aiModel:    aiModel,
		skillModel: skillModel,
	}, nil
}

type usageError struct {
	usage Usage
	err   error
}

func (e *usageError) Error() string { return e.err.Error() }
func (e *usageError) Unwrap() error { return e.err }

func (u Usage) hasBillableTokens() bool {
	return u.InputTokens > 0 || u.OutputTokens > 0 || u.CostMicros > 0
}

func wrapUsageError(usage Usage, err error) error {
	if err == nil || !usage.hasBillableTokens() {
		return err
	}
	return &usageError{usage: usage, err: err}
}

func usageFromError(err error) (Usage, bool) {
	ue, ok := errors.AsType[*usageError](err)
	if !ok {
		return Usage{}, false
	}
	return ue.usage, ue.usage.hasBillableTokens()
}

func (g *GeminiClient) generateStructuredJSON[T any](
	ctx context.Context,
	op string,
	systemInstruction string,
	prompt string,
	schema *genai.Schema,
	maxOutputTokens int32,
) (T, Usage, error) {
	var parsed T
	genCfg := &genai.GenerateContentConfig{
		MaxOutputTokens:  maxOutputTokens,
		ThinkingConfig:   &genai.ThinkingConfig{ThinkingLevel: genai.ThinkingLevelLow},
		ResponseMIMEType: "application/json",
		ResponseSchema:   schema,
	}
	if systemInstruction != "" {
		genCfg.SystemInstruction = &genai.Content{
			Parts: []*genai.Part{genai.NewPartFromText(systemInstruction)},
		}
	}

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.aiModel,
		[]*genai.Content{genai.NewContentFromText(prompt, genai.RoleUser)},
		genCfg,
	)
	if err != nil {
		return parsed, Usage{}, fmt.Errorf("gemini %s: %w", op, err)
	}
	usage := usageFromResponse(g.aiModel, resp, defaultAIInputMicrosPerMillion, defaultAIOutputMicrosPerMillion)
	if err := json.Unmarshal([]byte(resp.Text()), &parsed); err != nil {
		return parsed, usage, wrapUsageError(usage, fmt.Errorf("decode gemini %s output: %w", op, err))
	}
	return parsed, usage, nil
}

// TranscribeAudio sends inline audio bytes to Vertex AI with LOW thinking level and returns the transcript.
func (g *GeminiClient) TranscribeAudio(ctx context.Context, in *TranscribeInput) (*TranscribeResult, error) {
	var prompt strings.Builder
	prompt.WriteString("Transcribe this reader's voice note accurately into clean text.\n")
	prompt.WriteString("Keep the speaker's original language, add natural punctuation, and output only the transcript text without commentary or timestamps.\n")
	if title := strings.TrimSpace(in.BookTitle); title != "" {
		fmt.Fprintf(&prompt, "Book title: %s\n", title)
	}
	if author := strings.TrimSpace(in.BookAuthor); author != "" {
		fmt.Fprintf(&prompt, "Book author: %s\n", author)
	}

	content := genai.NewContentFromParts(
		[]*genai.Part{
			genai.NewPartFromText(prompt.String()),
			genai.NewPartFromBytes(in.AudioData, in.ContentType),
		},
		genai.RoleUser,
	)

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.aiModel,
		[]*genai.Content{content},
		&genai.GenerateContentConfig{
			ThinkingConfig: &genai.ThinkingConfig{ThinkingLevel: genai.ThinkingLevelLow},
		},
	)
	if err != nil {
		return nil, fmt.Errorf("gemini transcribe audio: %w", err)
	}

	usage := usageFromResponse(g.aiModel, resp, defaultAIInputMicrosPerMillion, defaultAIOutputMicrosPerMillion)
	transcript := truncateRunes(strings.TrimSpace(resp.Text()), maxTranscriptRunes)
	if transcript == "" {
		return nil, wrapUsageError(usage, errors.New("gemini returned empty transcript"))
	}

	return &TranscribeResult{
		Transcript: transcript,
		Usage:      usage,
	}, nil
}

// GenerateReflection synthesizes a structured book reflection with LOW thinking level using 8192 output tokens for themed requests and 4096 for legacy requests without note IDs.
func (g *GeminiClient) GenerateReflection(ctx context.Context, in *ReflectInput) (*ReflectResult, error) {
	prompt, noteRefToID, themeRefToExisting, answerRefToID := buildReflectionPrompt(in)
	includeThemes := len(noteRefToID) > 0
	maxOutputTokens := int32(reflectionMaxOutputTokens)
	if includeThemes {
		maxOutputTokens = reflectionGenerateMaxOutputTokens
	}

	parsed, usage, err := g.generateStructuredJSON[structuredReflectionJSON](
		ctx,
		"generate reflection",
		reflectionSystemInstruction(includeThemes),
		prompt,
		reflectionResponseSchema(in.SkipSuggestedActions, includeThemes),
		maxOutputTokens,
	)
	if err != nil {
		return nil, err
	}

	res, err := normalizeReflectionResult(&parsed, in, noteRefToID, themeRefToExisting, answerRefToID, usage)
	if err != nil {
		return nil, wrapUsageError(usage, err)
	}
	return res, nil
}

type structuredInsightJSON struct {
	KeyInsight string `json:"key_insight"`
}

// GenerateInsight synthesizes a period reading insight with MaxOutputTokens=4096 and LOW thinking level.
func (g *GeminiClient) GenerateInsight(ctx context.Context, in *InsightInput) (*InsightResult, error) {
	prompt := buildInsightPrompt(in)
	schema := &genai.Schema{
		Type: genai.TypeObject,
		Properties: map[string]*genai.Schema{
			"key_insight": {
				Type:        genai.TypeString,
				Description: "2 to 3 concise sentences synthesizing patterns across the reader's books, themes, actions, and reflections.",
			},
		},
		Required: []string{"key_insight"},
	}

	parsed, usage, err := g.generateStructuredJSON[structuredInsightJSON](ctx, "generate insight", "", prompt, schema, 4096)
	if err != nil {
		return nil, err
	}

	keyInsight := truncateRunes(strings.TrimSpace(parsed.KeyInsight), maxKeyInsightRunes)
	if keyInsight == "" {
		return nil, wrapUsageError(usage, errors.New("gemini returned empty key insight"))
	}

	return &InsightResult{
		KeyInsight: keyInsight,
		Usage:      usage,
	}, nil
}

type structuredSkillsJSON struct {
	Skills []string `json:"skills"`
}

// SuggestBookSkills returns 3 to 4 concise skill tags using the fast skill model.
func (g *GeminiClient) SuggestBookSkills(ctx context.Context, in *SkillsInput) (*SkillsResult, error) {
	var prompt strings.Builder
	prompt.WriteString("Suggest 3 to 4 concise, reusable personal or professional skill tags for this book.\n")
	prompt.WriteString("Use short Title Case labels (1 to 3 words each, no hashtags, no punctuation).\n")
	fmt.Fprintf(&prompt, "Title: %s\n", strings.TrimSpace(in.Title))
	fmt.Fprintf(&prompt, "Author: %s", strings.TrimSpace(in.Author))
	if len(in.Subjects) > 0 {
		fmt.Fprintf(&prompt, "\nSubjects: %s", strings.Join(in.Subjects, ", "))
	}

	genCfg := &genai.GenerateContentConfig{
		MaxOutputTokens:  256,
		ResponseMIMEType: "application/json",
		ResponseSchema: &genai.Schema{
			Type: genai.TypeObject,
			Properties: map[string]*genai.Schema{
				"skills": {
					Type:        genai.TypeArray,
					Description: "3 to 4 concise skill tags for the book.",
					Items:       &genai.Schema{Type: genai.TypeString},
					MinItems:    new(int64(minSuggestedSkillsCount)),
					MaxItems:    new(int64(maxSuggestedSkillsCount)),
				},
			},
			Required: []string{"skills"},
		},
	}

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.skillModel,
		[]*genai.Content{genai.NewContentFromText(prompt.String(), genai.RoleUser)},
		genCfg,
	)
	if err != nil {
		return nil, fmt.Errorf("gemini suggest skills: %w", err)
	}

	usage := usageFromResponse(g.skillModel, resp, defaultSkillInputMicrosPerMillion, defaultSkillOutputMicrosPerMillion)
	var parsed structuredSkillsJSON
	if err := json.Unmarshal([]byte(resp.Text()), &parsed); err != nil {
		return nil, wrapUsageError(usage, fmt.Errorf("decode gemini skills output: %w", err))
	}

	skills := normalizeSkills(parsed.Skills)
	if len(skills) == 0 {
		return nil, wrapUsageError(usage, errors.New("gemini returned no valid skills"))
	}

	return &SkillsResult{
		Skills: skills,
		Usage:  usage,
	}, nil
}

type structuredNoteSummaryJSON struct {
	Summary string `json:"summary"`
}

// SummarizeNote returns one concise sentence capturing the single main idea of a reader note.
func (g *GeminiClient) SummarizeNote(ctx context.Context, in *SummarizeNoteInput) (*SummarizeNoteResult, error) {
	var prompt strings.Builder
	prompt.WriteString("Summarize the reader's book note into one concise sentence (at most 20 words) capturing its single main idea.\n")
	prompt.WriteString("Use the exact same language as the note. Stay strictly faithful to what the reader wrote or said without inventing claims or importing outside facts from the book.\n")
	prompt.WriteString("Write plain prose with no quotation marks, no bullets, no markdown, and no meta prefixes such as 'The reader says'.\n")
	if title := strings.TrimSpace(in.BookTitle); title != "" {
		fmt.Fprintf(&prompt, "Book title (context only): %s\n", title)
	}
	if author := strings.TrimSpace(in.BookAuthor); author != "" {
		fmt.Fprintf(&prompt, "Book author (context only): %s\n", author)
	}
	fmt.Fprintf(&prompt, "\nNote:\n%s", in.Content)

	genCfg := &genai.GenerateContentConfig{
		MaxOutputTokens:  256,
		ResponseMIMEType: "application/json",
		ResponseSchema: &genai.Schema{
			Type: genai.TypeObject,
			Properties: map[string]*genai.Schema{
				"summary": {
					Type:        genai.TypeString,
					Description: "One concise sentence summarizing the single main idea of the note in the same language.",
				},
			},
			Required: []string{"summary"},
		},
	}

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.skillModel,
		[]*genai.Content{genai.NewContentFromText(prompt.String(), genai.RoleUser)},
		genCfg,
	)
	if err != nil {
		return nil, fmt.Errorf("gemini summarize note: %w", err)
	}

	usage := usageFromResponse(g.skillModel, resp, defaultSkillInputMicrosPerMillion, defaultSkillOutputMicrosPerMillion)
	var parsed structuredNoteSummaryJSON
	if err := json.Unmarshal([]byte(resp.Text()), &parsed); err != nil {
		return nil, wrapUsageError(usage, fmt.Errorf("decode gemini note summary output: %w", err))
	}

	cleaned := normalizeNoteSummary(parsed.Summary)
	if cleaned == "" {
		return nil, wrapUsageError(usage, errors.New("gemini returned empty note summary"))
	}

	return &SummarizeNoteResult{
		Summary: cleaned,
		Usage:   usage,
	}, nil
}

func buildInsightPrompt(in *InsightInput) string {
	var b strings.Builder
	b.WriteString("You are a reading insights assistant. Write a concise 2 to 3 sentence key insight about the reader's patterns for this period.\n")
	b.WriteString("Stay strictly grounded in the reader's actual totals, themes, books, and reflection summaries. Do not use markdown bullets or headings.\n\n")

	fmt.Fprintf(&b, "Period: %s\n", in.Period)
	if in.RoleHeadline != "" {
		fmt.Fprintf(&b, "Reader role: %s\n", in.RoleHeadline)
	}
	if len(in.FocusSkills) > 0 {
		fmt.Fprintf(&b, "Focus skills: %s\n", strings.Join(in.FocusSkills, ", "))
	}
	fmt.Fprintf(&b, "Totals: %d finished books, %d pages, %d completed actions\n", in.BooksRead, in.PagesRead, in.ActionsCompleted)

	if len(in.Themes) > 0 {
		b.WriteString("Top themes:\n")
		for _, th := range in.Themes {
			fmt.Fprintf(&b, "- %s: %d%% (%d books)\n", th.Name, th.Percentage, th.BookCount)
		}
	}
	if len(in.RecentBooks) > 0 {
		b.WriteString("Books in period:\n")
		for _, book := range in.RecentBooks {
			fmt.Fprintf(&b, "- %s\n", book)
		}
	}
	if len(in.Reflections) > 0 {
		b.WriteString("Recent book reflection summaries:\n")
		for _, r := range in.Reflections {
			fmt.Fprintf(&b, "- %s by %s: %s\n", r.BookTitle, r.BookAuthor, r.SummaryShort)
		}
	}
	return b.String()
}

func usageFromResponse(model string, resp *genai.GenerateContentResponse, inRate, outRate int64) Usage {
	var inTokens, outTokens int32
	if resp != nil && resp.UsageMetadata != nil {
		inTokens = max(0, resp.UsageMetadata.PromptTokenCount)
		outTokens = max(0, resp.UsageMetadata.CandidatesTokenCount) + max(0, resp.UsageMetadata.ThoughtsTokenCount)
	}
	return Usage{
		Model:        model,
		InputTokens:  inTokens,
		OutputTokens: outTokens,
		CostMicros:   estimateCostMicros(inTokens, outTokens, inRate, outRate),
	}
}

func estimateCostMicros(inputTokens, outputTokens int32, inRatePerMillion, outRatePerMillion int64) int64 {
	var total int64
	if inputTokens > 0 {
		total += (int64(inputTokens)*inRatePerMillion + 999_999) / 1_000_000
	}
	if outputTokens > 0 {
		total += (int64(outputTokens)*outRatePerMillion + 999_999) / 1_000_000
	}
	return total
}

func normalizeActionsExcluding(raw, existingActions []string) ([]string, bool) {
	capExisting := min(len(existingActions), maxExistingActionsForDedup)
	seen := make(map[string]struct{}, capExisting+maxSuggestedActionsCount)
	for _, act := range existingActions[:capExisting] {
		if key := strings.ToLower(truncateRunes(strings.TrimSpace(act), maxActionTextRunes)); key != "" {
			seen[key] = struct{}{}
		}
	}

	hadNonEmpty := false
	out := make([]string, 0, min(len(raw), maxSuggestedActionsCount))
	for _, item := range raw {
		trimmed := truncateRunes(strings.TrimSpace(item), maxActionTextRunes)
		if trimmed == "" {
			continue
		}
		hadNonEmpty = true
		key := strings.ToLower(trimmed)
		if _, exists := seen[key]; exists {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, trimmed)
		if len(out) == maxSuggestedActionsCount {
			break
		}
	}
	return out, hadNonEmpty
}

func normalizeSkills(raw []string) []string {
	out := make([]string, 0, min(len(raw), maxSuggestedSkillsCount))
	seen := make(map[string]struct{}, maxSuggestedSkillsCount)
	for _, item := range raw {
		trimmed := strings.TrimSpace(item)
		runes := utf8.RuneCountInString(trimmed)
		if runes < 1 || runes > maxSuggestedSkillRunes {
			continue
		}
		key := strings.ToLower(trimmed)
		if _, exists := seen[key]; exists {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, trimmed)
		if len(out) == maxSuggestedSkillsCount {
			break
		}
	}
	return out
}

func normalizeNoteSummary(raw string) string {
	collapsed := strings.Join(strings.Fields(raw), " ")
	unquoted := trimWrappingQuotes(collapsed)
	return truncateRunes(unquoted, maxNoteSummaryRunes)
}

func trimWrappingQuotes(s string) string {
	pairs := [][2]string{
		{`"`, `"`},
		{`'`, `'`},
		{`“`, `”`},
		{`„`, `”`},
		{`«`, `»`},
	}
	for {
		trimmed := strings.TrimSpace(s)
		changed := false
		for _, pair := range pairs {
			inner, hasPrefix := strings.CutPrefix(trimmed, pair[0])
			if !hasPrefix {
				continue
			}
			inner, hasSuffix := strings.CutSuffix(inner, pair[1])
			if !hasSuffix {
				continue
			}
			s = inner
			changed = true
			break
		}
		if !changed {
			return trimmed
		}
	}
}

func truncateRunes(s string, limit int) string {
	count := 0
	for i := range s {
		if count == limit {
			return s[:i]
		}
		count++
	}
	return s
}
