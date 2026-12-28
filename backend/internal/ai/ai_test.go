package ai

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/json/v2"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/genai"
	"google.golang.org/protobuf/types/known/timestamppb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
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

type stubProvider struct {
	mu              sync.Mutex
	transcribeIn    *TranscribeInput
	reflectIn       *ReflectInput
	insightIn       *InsightInput
	skillsIn        *SkillsInput
	summaryIn       *SummarizeNoteInput
	askNotesIn      *AskBookNotesInput
	reflectQIn      *ReflectQuestionInput
	actionOptionsIn *ActionOptionsInput
}

func (p *stubProvider) TranscribeAudio(_ context.Context, in *TranscribeInput) (*TranscribeResult, error) {
	p.mu.Lock()
	p.transcribeIn = in
	p.mu.Unlock()
	return &TranscribeResult{
		Transcript: "Krótka notatka głosowa po lekturze.",
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  500,
			OutputTokens: 120,
			CostMicros:   450,
		},
	}, nil
}

func (p *stubProvider) GenerateReflection(_ context.Context, in *ReflectInput) (*ReflectResult, error) {
	p.mu.Lock()
	p.reflectIn = in
	p.mu.Unlock()
	var actions []string
	if !in.SkipSuggestedActions {
		actions = []string{"Add an outbox migration plan."}
	}
	var themes []ReflectionTheme
	var noteIDs []string
	for _, n := range in.Notes {
		if n.ID != "" {
			noteIDs = append(noteIDs, n.ID)
		}
	}
	if len(noteIDs) > 0 {
		themes = []ReflectionTheme{
			{
				ID:            "theme-1",
				Title:         "Reliability",
				Headline:      "Durability depends on atomic writes.",
				Explanation:   "Your notes link write-ahead logs with the transactional outbox.",
				SourceNoteIDs: noteIDs,
			},
		}
	}
	answerID := ""
	if len(in.ReflectAnswers) > 0 {
		answerID = in.ReflectAnswers[0].ID
	}
	return &ReflectResult{
		WhatStayed:                  "Core systems stayed.",
		WhereStuck:                  "Friction on dual writes.",
		AhaMoments:                  "Transactional outbox removes drift.",
		PersonalConnections:         "Connects to distributed systems focus.",
		SuggestedActions:            actions,
		SummaryShort:                "Grounded synthesis of storage and reliability takeaways.",
		Themes:                      themes,
		PersonalConnectionsAnswerID: answerID,
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  900,
			OutputTokens: 600,
			CostMicros:   1770,
		},
	}, nil
}

func (p *stubProvider) GenerateInsight(_ context.Context, in *InsightInput) (*InsightResult, error) {
	p.mu.Lock()
	p.insightIn = in
	p.mu.Unlock()
	return &InsightResult{
		KeyInsight: "Across 15 books this year, your notes consistently moved from theory to operational guardrails.",
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  700,
			OutputTokens: 450,
			CostMicros:   1335,
		},
	}, nil
}

func (p *stubProvider) SuggestBookSkills(_ context.Context, in *SkillsInput) (*SkillsResult, error) {
	p.mu.Lock()
	p.skillsIn = in
	p.mu.Unlock()
	return &SkillsResult{
		Skills: []string{"Distributed Systems", "System Architecture", "Data Engineering"},
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  120,
			OutputTokens: 30,
			CostMicros:   24,
		},
	}, nil
}

func (p *stubProvider) SummarizeNote(_ context.Context, in *SummarizeNoteInput) (*SummarizeNoteResult, error) {
	p.mu.Lock()
	p.summaryIn = in
	p.mu.Unlock()
	return &SummarizeNoteResult{
		Summary: "Giving without boundaries leads to exhaustion.",
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  95,
			OutputTokens: 18,
			CostMicros:   17,
		},
	}, nil
}

func (p *stubProvider) AskBookNotes(_ context.Context, in *AskBookNotesInput) (*AskBookNotesResult, error) {
	p.mu.Lock()
	p.askNotesIn = in
	p.mu.Unlock()
	noteID := ""
	if len(in.Notes) > 0 {
		noteID = in.Notes[0].ID
	}
	return &AskBookNotesResult{
		Answer: "You emphasized setting limits on favors so helping stays sustainable.",
		DirectQuotes: []AskBookNotesQuote{
			{NoteID: noteID, Quote: "Boundaries keep generosity sustainable."},
		},
		RelatedNoteIDs:    []string{noteID},
		InsufficientNotes: false,
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  420,
			OutputTokens: 90,
			CostMicros:   1305,
		},
	}, nil
}

func (p *stubProvider) GenerateReflectQuestion(_ context.Context, in *ReflectQuestionInput) (*ReflectQuestionResult, error) {
	p.mu.Lock()
	p.reflectQIn = in
	p.mu.Unlock()
	var related []string
	if len(in.Notes) > 0 && in.Notes[0].ID != "" {
		related = []string{in.Notes[0].ID}
	}
	return &ReflectQuestionResult{
		Question:          "When a leader speaks first, how do you tell real agreement from politeness?",
		RelatedNoteIDs:    related,
		InsufficientNotes: false,
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  380,
			OutputTokens: 80,
			CostMicros:   1170,
		},
	}, nil
}

func (p *stubProvider) SuggestActionOptions(_ context.Context, in *ActionOptionsInput) (*ActionOptionsResult, error) {
	p.mu.Lock()
	p.actionOptionsIn = in
	p.mu.Unlock()
	return &ActionOptionsResult{
		Options:           []string{"Ask people to write one thought before the group discussion."},
		InsufficientNotes: false,
		Usage: Usage{
			Model:        DefaultAIModel,
			InputTokens:  410,
			OutputTokens: 90,
			CostMicros:   1290,
		},
	}, nil
}

type stubConsentChecker struct {
	consented bool
}

func (c stubConsentChecker) HasAIConsent(_ context.Context, _ uuid.UUID) (bool, error) {
	return c.consented, nil
}

func TestUsageFromResponseCountsThoughtsTokens(t *testing.T) {
	resp := &genai.GenerateContentResponse{
		UsageMetadata: &genai.GenerateContentResponseUsageMetadata{
			PromptTokenCount:     1000,
			CandidatesTokenCount: 200,
			ThoughtsTokenCount:   800,
		},
	}

	u := usageFromResponse(DefaultAIModel, resp)
	if u.InputTokens != 1000 {
		t.Fatalf("input tokens = %d, want 1000", u.InputTokens)
	}
	if u.OutputTokens != 1000 {
		t.Fatalf("output tokens = %d, want 1000 (200 candidates + 800 thoughts)", u.OutputTokens)
	}
	// 1000 * 1.5 + 1000 * 7.5 = 9000 micros (gemini-helium Standard pricing).
	if u.CostMicros != 9000 {
		t.Fatalf("cost micros = %d, want 9000", u.CostMicros)
	}
}

type wireInt64 int64

func (w *wireInt64) UnmarshalJSON(data []byte) error {
	s := strings.Trim(strings.TrimSpace(string(data)), `"`)
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return err
	}
	*w = wireInt64(v)
	return nil
}

type wireSchema struct {
	Description string                `json:"description"`
	Properties  map[string]wireSchema `json:"properties"`
	Items       *wireSchema           `json:"items"`
	MinItems    *wireInt64            `json:"minItems"`
	MaxItems    *wireInt64            `json:"maxItems"`
	Required    []string              `json:"required"`
}

type mockGeminiPart struct {
	Text string `json:"text"`
}

type mockGeminiContent struct {
	Role  string           `json:"role"`
	Parts []mockGeminiPart `json:"parts"`
}

type mockGeminiCandidate struct {
	Content mockGeminiContent `json:"content"`
}

type mockGeminiUsageMetadata struct {
	PromptTokenCount     int32 `json:"promptTokenCount"`
	CandidatesTokenCount int32 `json:"candidatesTokenCount"`
	ThoughtsTokenCount   int32 `json:"thoughtsTokenCount"`
}

type mockGeminiResponse struct {
	Candidates    []mockGeminiCandidate    `json:"candidates"`
	UsageMetadata *mockGeminiUsageMetadata `json:"usageMetadata,omitempty"`
}

func TestGeminiClientWireGenerationConfig(t *testing.T) {
	t.Parallel()

	type wireRequest struct {
		SystemInstruction *struct {
			Parts []struct {
				Text string `json:"text"`
			} `json:"parts"`
		} `json:"systemInstruction"`
		Contents []struct {
			Parts []struct {
				Text string `json:"text"`
			} `json:"parts"`
		} `json:"contents"`
		GenerationConfig struct {
			Temperature      *float64    `json:"temperature"`
			MaxOutputTokens  *int32      `json:"maxOutputTokens"`
			ResponseMIMEType string      `json:"responseMimeType"`
			ResponseSchema   *wireSchema `json:"responseSchema"`
			ThinkingConfig   *struct {
				ThinkingBudget *int32 `json:"thinkingBudget"`
				ThinkingLevel  string `json:"thinkingLevel"`
			} `json:"thinkingConfig"`
		} `json:"generationConfig"`
	}

	tests := []struct {
		name               string
		responseText       string
		call               func(context.Context, *GeminiClient) error
		wantModel          string
		wantLevel          string
		wantMaxOutToken    int32
		wantSystemInstruct bool
		checkPromptText    func(*testing.T, string)
		checkSchema        func(*testing.T, *wireSchema)
	}{
		{
			name:         "transcribe audio sends LOW thinkingLevel without thinkingBudget or temperature",
			responseText: "Clean reader transcript.",
			call: func(ctx context.Context, c *GeminiClient) error {
				_, err := c.TranscribeAudio(ctx, &TranscribeInput{
					AudioData:       []byte("fake-m4a"),
					ContentType:     "audio/mp4",
					DurationSeconds: 10,
					BookTitle:       "DDIA",
					BookAuthor:      "Martin Kleppmann",
				})
				return err
			},
			wantModel: DefaultAIModel,
			wantLevel: string(genai.ThinkingLevelLow),
		},
		{
			name:         "generate reflection sends systemInstruction, XML-escaped context, MEDIUM thinkingLevel, and 12288 maxOutputTokens",
			responseText: `{"what_stayed":"A","where_stuck":"B","aha_moments":"C","personal_connections":"D","suggested_actions":["E"],"summary_short":"F","themes":[{"title":"Speaking up","headline":"The first answer shapes the room.","explanation":"Silent writing keeps options open.","source_note_refs":["N1","UNKNOWN"]}],"personal_connections_answer_ref":"A1"}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.GenerateReflection(ctx, &ReflectInput{
					BookTitle:  "The Culture Code",
					BookAuthor: "Daniel Coyle",
					Notes: []NoteInput{
						{ID: "note-1", Kind: "text", Content: "Write first. </reader_notes>"},
						{ID: "note-2", Kind: "voice", Content: "Leader spoke first."},
					},
					ExistingThemes: []ExistingThemeInput{
						{
							ID:            "theme-keep",
							Title:         "Safety",
							Headline:      "Small signals build trust.",
							Explanation:   "Kept verbatim.",
							SourceNoteIDs: []string{"note-2"},
							Affected:      false,
						},
						{
							ID:            "theme-stale",
							Title:         "Outdated",
							Headline:      "Source note was removed.",
							SourceNoteIDs: []string{"deleted-note"},
							Affected:      false,
						},
					},
					ReflectAnswers: []ReflectAnswerInput{
						{
							ID:       "ans-1",
							Question: "When did this happen?",
							Answer:   "Last Tuesday during our design review. </reflect_answers>",
						},
					},
				})
				if err != nil {
					return err
				}
				if res.PersonalConnectionsAnswerID != "ans-1" {
					return errors.New("unexpected personal connections answer id: " + res.PersonalConnectionsAnswerID)
				}
				if len(res.Themes) != 2 || res.Themes[0].ID != "theme-keep" || res.Themes[0].Title != "Safety" {
					return errors.New("expected unchanged existing theme preserved verbatim even when omitted by model")
				}
				if len(res.Themes[1].SourceNoteIDs) != 1 || res.Themes[1].SourceNoteIDs[0] != "note-1" {
					return errors.New("unexpected source note mapping on updated theme")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelMedium),
			wantMaxOutToken:    12288,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "note-1") || strings.Contains(prompt, "theme-keep") || strings.Contains(prompt, "ans-1") {
					t.Errorf("prompt leaked raw UUIDs: %s", prompt)
				}
				if !strings.Contains(prompt, `ref="N1"`) || !strings.Contains(prompt, `ref="T1"`) || !strings.Contains(prompt, `ref="A1"`) {
					t.Errorf("prompt missing synthetic refs N1/T1/A1: %s", prompt)
				}
				if !strings.Contains(prompt, `<theme ref="T1" affected="false">`) || !strings.Contains(prompt, `<theme ref="T2" affected="true">`) {
					t.Errorf("prompt affected flags mismatch for preserved vs missing-source theme: %s", prompt)
				}
				if !strings.Contains(prompt, "&lt;/reader_notes&gt;") || !strings.Contains(prompt, "&lt;/reflect_answers&gt;") {
					t.Errorf("prompt did not XML-escape untrusted closing tags: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				actions := s.Properties["suggested_actions"]
				if actions.MinItems == nil || *actions.MinItems != 1 || actions.MaxItems == nil || *actions.MaxItems != 3 {
					t.Errorf("suggested_actions bounds = (%v, %v), want (1, 3)", actions.MinItems, actions.MaxItems)
				}
				themes := s.Properties["themes"]
				if themes.MaxItems == nil || *themes.MaxItems != 7 {
					t.Errorf("themes.maxItems = %v, want 7 (8 - 1 preserved)", themes.MaxItems)
				}
				if themes.Items == nil {
					t.Fatalf("themes.items missing")
				}
				if _, hasUnchanged := themes.Items.Properties["unchanged"]; hasUnchanged {
					t.Errorf("themes.items.properties must omit unused unchanged field")
				}
				for _, field := range []string{"title", "headline", "explanation", "source_note_refs"} {
					if !slices.Contains(themes.Items.Required, field) {
						t.Errorf("themes.items.required = %v, missing %q", themes.Items.Required, field)
					}
				}
				refs := themes.Items.Properties["source_note_refs"]
				if refs.MinItems == nil || *refs.MinItems != 1 || refs.MaxItems == nil || *refs.MaxItems != 2 {
					t.Errorf("source_note_refs bounds = (%v, %v), want (1, 2)", refs.MinItems, refs.MaxItems)
				}
				if !slices.Contains(s.Required, "themes") {
					t.Errorf("schema.required = %v, want themes", s.Required)
				}
			},
		},
		{
			name:         "generate reflection skips themes and uses 8192 maxOutputTokens when 8 unaffected themes fill the cap",
			responseText: `{"what_stayed":"A","where_stuck":"B","aha_moments":"C","personal_connections":"D","suggested_actions":["E"],"summary_short":"F","personal_connections_answer_ref":""}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				existing := make([]ExistingThemeInput, maxReflectionThemes)
				for i := range existing {
					existing[i] = ExistingThemeInput{
						ID:            fmt.Sprintf("keep-%d", i),
						Title:         fmt.Sprintf("Topic %d", i),
						Headline:      fmt.Sprintf("Headline %d", i),
						SourceNoteIDs: []string{"note-1"},
						Affected:      false,
					}
				}
				res, err := c.GenerateReflection(ctx, &ReflectInput{
					BookTitle:      "Full Themes",
					BookAuthor:     "Author",
					Notes:          []NoteInput{{ID: "note-1", Kind: "text", Content: "Note."}},
					ExistingThemes: existing,
				})
				if err != nil {
					return err
				}
				if len(res.Themes) != maxReflectionThemes || res.Themes[0].ID != "keep-0" || res.Themes[7].ID != "keep-7" {
					return errors.New("expected all 8 unaffected themes preserved verbatim")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelMedium),
			wantMaxOutToken:    8192,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "<existing_themes>") {
					t.Errorf("prompt must omit <existing_themes> when 8 unaffected themes fill cap: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				if _, hasThemes := s.Properties["themes"]; hasThemes {
					t.Errorf("schema must omit themes when 8 unaffected themes fill cap")
				}
			},
		},
		{
			name:         "generate reflection skips suggested actions when skip_suggested_actions is true",
			responseText: `{"what_stayed":"A","where_stuck":"B","aha_moments":"C","personal_connections":"D","suggested_actions":[],"summary_short":"F","themes":[],"personal_connections_answer_ref":""}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.GenerateReflection(ctx, &ReflectInput{
					BookTitle:            "The Culture Code",
					BookAuthor:           "Daniel Coyle",
					Notes:                []NoteInput{{ID: "note-1", Kind: "text", Content: "Write first."}},
					SkipSuggestedActions: true,
				})
				if err != nil {
					return err
				}
				if len(res.SuggestedActions) != 0 {
					return errors.New("expected empty suggested actions when skipped")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelMedium),
			wantMaxOutToken:    12288,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if !strings.Contains(prompt, `<options skip_suggested_actions="true"/>`) {
					t.Errorf("prompt missing skip_suggested_actions option tag: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				actions := s.Properties["suggested_actions"]
				if actions.MinItems == nil || *actions.MinItems != 0 {
					t.Errorf("suggested_actions.minItems = %v, want 0", actions.MinItems)
				}
			},
		},
		{
			name:         "generate reflection omits themes and uses 8192 maxOutputTokens for legacy ID-less notes",
			responseText: `{"what_stayed":"A","where_stuck":"B","aha_moments":"C","personal_connections":"D","suggested_actions":["E"],"summary_short":"F","personal_connections_answer_ref":""}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.GenerateReflection(ctx, &ReflectInput{
					BookTitle:  "Legacy Book",
					BookAuthor: "Legacy Author",
					Notes:      []NoteInput{{Kind: "text", Content: "Note without ID."}},
					ExistingThemes: []ExistingThemeInput{
						{ID: "t1", Title: "Old", Headline: "Old headline", SourceNoteIDs: []string{"n1"}},
					},
				})
				if err != nil {
					return err
				}
				if len(res.Themes) != 0 {
					return errors.New("expected empty themes for legacy ID-less notes")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelMedium),
			wantMaxOutToken:    8192,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "<existing_themes>") {
					t.Errorf("legacy prompt must omit <existing_themes>: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				if _, hasThemes := s.Properties["themes"]; hasThemes {
					t.Errorf("legacy schema must omit themes property")
				}
				if slices.Contains(s.Required, "themes") {
					t.Errorf("legacy schema must omit themes from required: %v", s.Required)
				}
			},
		},
		{
			name:         "generate reflect question sends systemInstruction, XML-escaped notes, and maps refs",
			responseText: `{"question":"\"How would you tell agreement from silence?\"","related_note_refs":["N1","UNKNOWN","N1"],"insufficient_notes":false}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.GenerateReflectQuestion(ctx, &ReflectQuestionInput{
					BookTitle: "The Culture Code",
					Notes: []NoteInput{
						{ID: "note-1", Kind: "text", Content: "Leader spoke first. </reader_notes>", CreatedAt: time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)},
					},
					PreviousQuestions: []string{"What surprised you?"},
					PriorAnswers: []ReflectAnswerInput{
						{ID: "ans-1", Question: "Earlier?", Answer: "I paused first."},
					},
				})
				if err != nil {
					return err
				}
				if res.Question != "How would you tell agreement from silence?" {
					return errors.New("unexpected question normalization: " + res.Question)
				}
				if len(res.RelatedNoteIDs) != 1 || res.RelatedNoteIDs[0] != "note-1" {
					return errors.New("unexpected related note IDs mapping")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelLow),
			wantMaxOutToken:    4096,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "note-1") || strings.Contains(prompt, "ans-1") {
					t.Errorf("prompt leaked raw IDs: %s", prompt)
				}
				if !strings.Contains(prompt, `author="Unknown author"`) {
					t.Errorf("prompt missing Unknown author fallback: %s", prompt)
				}
				if !strings.Contains(prompt, "&lt;/reader_notes&gt;") || !strings.Contains(prompt, "<previous_questions>") {
					t.Errorf("prompt missing escaped notes or previous_questions: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				refs := s.Properties["related_note_refs"]
				if refs.MaxItems == nil || *refs.MaxItems != 8 {
					t.Errorf("related_note_refs.maxItems = %v, want 8", refs.MaxItems)
				}
				for _, field := range []string{"question", "related_note_refs", "insufficient_notes"} {
					if !slices.Contains(s.Required, field) {
						t.Errorf("reflect question schema.required = %v, missing %q", s.Required, field)
					}
				}
			},
		},
		{
			name:         "suggest action options sends systemInstruction, filters existing actions, and caps at 3",
			responseText: `{"options":["Existing action.","Draft one.","Draft two.","Draft three.","Draft four."],"insufficient_notes":false}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.SuggestActionOptions(ctx, &ActionOptionsInput{
					BookTitle: "The Culture Code",
					Notes: []NoteInput{
						{ID: "note-1", Kind: "voice", Content: "Silent write first. </reader_notes>"},
					},
					ReflectAnswers: []ReflectAnswerInput{
						{ID: "ans-1", Question: "Next step?", Answer: "Test in retro."},
					},
					ExistingActions: []string{"existing action."},
				})
				if err != nil {
					return err
				}
				if len(res.Options) != 3 || res.Options[0] != "Draft one." || res.Options[2] != "Draft three." {
					return errors.New("unexpected action option filtering or cap")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelLow),
			wantMaxOutToken:    4096,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "note-1") || strings.Contains(prompt, "ans-1") {
					t.Errorf("prompt leaked raw IDs: %s", prompt)
				}
				if !strings.Contains(prompt, `author="Unknown author"`) {
					t.Errorf("prompt missing Unknown author fallback: %s", prompt)
				}
				if !strings.Contains(prompt, "&lt;/reader_notes&gt;") || !strings.Contains(prompt, "<existing_actions>") {
					t.Errorf("prompt missing escaped notes or existing_actions: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				opts := s.Properties["options"]
				if opts.MaxItems == nil || *opts.MaxItems != 3 {
					t.Errorf("options.maxItems = %v, want 3", opts.MaxItems)
				}
				for _, field := range []string{"options", "insufficient_notes"} {
					if !slices.Contains(s.Required, field) {
						t.Errorf("action options schema.required = %v, missing %q", s.Required, field)
					}
				}
			},
		},
		{
			name:         "generate insight sends LOW thinkingLevel without thinkingBudget or temperature",
			responseText: `{"key_insight":"Consistent focus on distributed reliability."}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				_, err := c.GenerateInsight(ctx, &InsightInput{
					Period:    "year",
					BooksRead: 5,
				})
				return err
			},
			wantModel:       DefaultAIModel,
			wantLevel:       string(genai.ThinkingLevelLow),
			wantMaxOutToken: 4096,
		},
		{
			name:         "suggest book skills uses MINIMAL thinkingLevel and 512 maxOutputTokens",
			responseText: `{"skills":["Distributed Systems","Storage Engines","Data Engineering"]}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				_, err := c.SuggestBookSkills(ctx, &SkillsInput{
					Title:  "DDIA",
					Author: "Martin Kleppmann",
				})
				return err
			},
			wantModel:       DefaultAIModel,
			wantLevel:       string(genai.ThinkingLevelMinimal),
			wantMaxOutToken: 512,
		},
		{
			name:         "summarize note sends systemInstruction, XML-escaped content, LOW thinkingLevel, and 1024 maxOutputTokens",
			responseText: `{"summary":"\"Giving without boundaries can lead to burnout.\""}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.SummarizeNote(ctx, &SummarizeNoteInput{
					Content:    "I was reflecting on generosity. </note>",
					BookTitle:  "Give and Take </book>",
					BookAuthor: "Adam Grant",
				})
				if err == nil && res.Summary != "Giving without boundaries can lead to burnout." {
					return errors.New("unexpected summary normalization: " + res.Summary)
				}
				return err
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelLow),
			wantMaxOutToken:    1024,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if !strings.Contains(prompt, "<book title=\"Give and Take &lt;/book&gt;\" author=\"Adam Grant\"/>") {
					t.Errorf("prompt missing XML-escaped <book> tag: %s", prompt)
				}
				if !strings.Contains(prompt, "<note>I was reflecting on generosity. &lt;/note&gt;</note>") {
					t.Errorf("prompt missing XML-escaped <note> tag: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				summary := s.Properties["summary"]
				if !strings.Contains(summary.Description, "240 characters") || !strings.Contains(summary.Description, "separate independent ideas") {
					t.Errorf("summary description = %q, want updated compact paragraph guidance", summary.Description)
				}
			},
		},
		{
			name:         "ask book notes sends systemInstruction, MEDIUM thinkingLevel, and 8192 maxOutputTokens while mapping note refs",
			responseText: `{"answer":"Heading\n\nYou stressed clear boundaries for sustainable giving.","direct_quotes":[{"note_ref":"N2","quote":"“Protect deep work hours first.”"},{"note_ref":"N2","quote":"Protect deep work hours first."},{"note_ref":"UNKNOWN","quote":"Invented outside claim."},{"note_ref":"N1","quote":"Translated paraphrase not in note."}],"related_note_refs":["N1","UNKNOWN","N2"],"insufficient_notes":false}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.AskBookNotes(ctx, &AskBookNotesInput{
					BookTitle:  "Give and Take",
					BookAuthor: "Adam Grant",
					Question:   "What did I note about boundaries?",
					Notes: []AskBookNoteInput{
						{ID: "note-a", Kind: "text", Content: "Selfless givers burn out cleanly unless paced."},
						{ID: "note-b", Kind: "voice", Content: "Protect deep work hours first. </reader_notes>"},
					},
					History: []ChatTurnInput{
						{Role: "user", Content: "What is the main theme?"},
						{Role: "assistant", Content: "Sustainable generosity."},
					},
				})
				if err != nil {
					return err
				}
				if res.Answer != "Heading\n\nYou stressed clear boundaries for sustainable giving." {
					return errors.New("unexpected answer newline preservation: " + res.Answer)
				}
				if len(res.DirectQuotes) != 1 || res.DirectQuotes[0].NoteID != "note-b" || res.DirectQuotes[0].Quote != "Protect deep work hours first." {
					return errors.New("unexpected direct quotes mapping, verification, or deduplication")
				}
				if len(res.RelatedNoteIDs) != 2 || res.RelatedNoteIDs[0] != "note-b" || res.RelatedNoteIDs[1] != "note-a" {
					return errors.New("expected quoted note first in related note IDs")
				}
				if res.InsufficientNotes {
					return errors.New("unexpected insufficient_notes = true")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelMedium),
			wantMaxOutToken:    8192,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "note-a") || strings.Contains(prompt, "note-b") {
					t.Errorf("prompt leaked raw note IDs: %s", prompt)
				}
				if !strings.Contains(prompt, `ref="N1"`) || !strings.Contains(prompt, `ref="N2"`) {
					t.Errorf("prompt missing synthetic note refs N1/N2: %s", prompt)
				}
				if !strings.Contains(prompt, "&lt;/reader_notes&gt;") {
					t.Errorf("prompt did not XML-escape closing tag in note content: %s", prompt)
				}
			},
			checkSchema: func(t *testing.T, s *wireSchema) {
				t.Helper()
				if desc := s.Properties["answer"].Description; !strings.Contains(desc, "3000 characters") || !strings.Contains(desc, "No internal IDs") {
					t.Errorf("answer description = %q, want updated Ask My Notes guidance", desc)
				}
				if desc := s.Properties["direct_quotes"].Items.Properties["quote"].Description; !strings.Contains(desc, "original language") || !strings.Contains(desc, "600 characters") {
					t.Errorf("direct_quotes.quote description = %q, want verbatim original-language guidance", desc)
				}
				if desc := s.Properties["related_note_refs"].Description; !strings.Contains(desc, "quoted sources first") || !strings.Contains(desc, "without ranges") {
					t.Errorf("related_note_refs description = %q, want quoted-sources-first guidance", desc)
				}
			},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var (
				gotPath string
				gotBody []byte
			)
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				gotPath = r.URL.Path
				body, readErr := io.ReadAll(r.Body)
				if readErr != nil {
					http.Error(w, readErr.Error(), http.StatusInternalServerError)
					return
				}
				gotBody = body
				resp := mockGeminiResponse{
					Candidates: []mockGeminiCandidate{
						{
							Content: mockGeminiContent{
								Role:  "model",
								Parts: []mockGeminiPart{{Text: tc.responseText}},
							},
						},
					},
				}
				w.Header().Set("Content-Type", "application/json")
				_ = json.MarshalWrite(w, resp)
			}))
			t.Cleanup(srv.Close)

			sdkClient, err := genai.NewClient(t.Context(), &genai.ClientConfig{
				Backend:     genai.BackendVertexAI,
				Project:     "test-project",
				Location:    DefaultGeminiLocation,
				HTTPClient:  srv.Client(),
				HTTPOptions: genai.HTTPOptions{BaseURL: srv.URL},
			})
			if err != nil {
				t.Fatalf("genai.NewClient: %v", err)
			}

			client := &GeminiClient{
				client:  sdkClient,
				aiModel: DefaultAIModel,
			}
			if err := tc.call(t.Context(), client); err != nil {
				t.Fatalf("GeminiClient call failed: %v", err)
			}

			if !strings.Contains(gotPath, "/models/"+tc.wantModel+":generateContent") {
				t.Fatalf("request path = %q, want model %q", gotPath, tc.wantModel)
			}

			var req wireRequest
			if err := json.Unmarshal(gotBody, &req); err != nil {
				t.Fatalf("unmarshal captured wire body: %v (body=%s)", err, string(gotBody))
			}

			if req.GenerationConfig.ThinkingConfig != nil && req.GenerationConfig.ThinkingConfig.ThinkingBudget != nil {
				t.Errorf("generationConfig.thinkingConfig.thinkingBudget = %d, want omitted", *req.GenerationConfig.ThinkingConfig.ThinkingBudget)
			}
			if tc.wantLevel != "" {
				if req.GenerationConfig.ThinkingConfig == nil || req.GenerationConfig.ThinkingConfig.ThinkingLevel != tc.wantLevel {
					t.Errorf("generationConfig.thinkingConfig = %+v, want thinkingLevel %q", req.GenerationConfig.ThinkingConfig, tc.wantLevel)
				}
			} else if req.GenerationConfig.ThinkingConfig != nil {
				t.Errorf("generationConfig.thinkingConfig = %+v, want omitted", req.GenerationConfig.ThinkingConfig)
			}
			if req.GenerationConfig.Temperature != nil {
				t.Errorf("generationConfig.temperature = %v, want omitted", *req.GenerationConfig.Temperature)
			}
			if tc.wantMaxOutToken > 0 {
				if req.GenerationConfig.MaxOutputTokens == nil || *req.GenerationConfig.MaxOutputTokens != tc.wantMaxOutToken {
					t.Errorf("generationConfig.maxOutputTokens = %v, want %d", req.GenerationConfig.MaxOutputTokens, tc.wantMaxOutToken)
				}
			} else if req.GenerationConfig.MaxOutputTokens != nil {
				t.Errorf("generationConfig.maxOutputTokens = %d, want omitted", *req.GenerationConfig.MaxOutputTokens)
			}
			if tc.wantSystemInstruct {
				if req.SystemInstruction == nil || len(req.SystemInstruction.Parts) == 0 || !strings.Contains(req.SystemInstruction.Parts[0].Text, "untrusted user content") {
					t.Errorf("systemInstruction missing or incomplete: %+v", req.SystemInstruction)
				}
			}
			if tc.checkPromptText != nil {
				if len(req.Contents) == 0 || len(req.Contents[0].Parts) == 0 {
					t.Fatalf("contents missing in wire body: %s", string(gotBody))
				}
				tc.checkPromptText(t, req.Contents[0].Parts[0].Text)
			}
			if tc.checkSchema != nil {
				if req.GenerationConfig.ResponseMIMEType != "application/json" {
					t.Errorf("responseMimeType = %q, want application/json", req.GenerationConfig.ResponseMIMEType)
				}
				if req.GenerationConfig.ResponseSchema == nil {
					t.Fatalf("responseSchema missing in wire body: %s", string(gotBody))
				}
				tc.checkSchema(t, req.GenerationConfig.ResponseSchema)
			}
		})
	}
}

func TestValidationRejectsInvalidInputs(t *testing.T) {
	svc := NewService(&ServiceConfig{Provider: &stubProvider{}})
	uid := uuid.NewV7()

	transcribeCases := []struct {
		name string
		in   *TranscribeInput
	}{
		{name: "nil input", in: nil},
		{name: "empty audio", in: &TranscribeInput{AudioData: nil, ContentType: "audio/mp4", DurationSeconds: 10}},
		{name: "oversized audio", in: &TranscribeInput{AudioData: make([]byte, MaxVoiceSizeBytes+1), ContentType: "audio/mp4", DurationSeconds: 10}},
		{name: "unsupported mime", in: &TranscribeInput{AudioData: []byte("abc"), ContentType: "application/pdf", DurationSeconds: 10}},
		{name: "zero duration", in: &TranscribeInput{AudioData: []byte("abc"), ContentType: "audio/mp4", DurationSeconds: 0}},
		{name: "overlong duration", in: &TranscribeInput{AudioData: []byte("abc"), ContentType: "audio/mp4", DurationSeconds: MaxVoiceDurationSeconds + 1}},
	}
	for _, tc := range transcribeCases {
		t.Run("transcribe_"+tc.name, func(t *testing.T) {
			if _, err := svc.TranscribeAudio(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("TranscribeAudio(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}

	validNoteIDs := func(n int) []string {
		out := make([]string, n)
		for i := range out {
			out[i] = fmt.Sprintf("src-%d", i)
		}
		return out
	}
	validThemes := func(n int) []ExistingThemeInput {
		out := make([]ExistingThemeInput, n)
		for i := range out {
			out[i] = ExistingThemeInput{
				ID:       fmt.Sprintf("theme-%d", i),
				Title:    fmt.Sprintf("Title %d", i),
				Headline: fmt.Sprintf("Headline %d", i),
			}
		}
		return out
	}
	validAnswers := func(n int) []ReflectAnswerInput {
		out := make([]ReflectAnswerInput, n)
		for i := range out {
			out[i] = ReflectAnswerInput{
				ID:       fmt.Sprintf("ans-%d", i),
				Question: fmt.Sprintf("Question %d?", i),
				Answer:   "A valid answer.",
			}
		}
		return out
	}
	validNotes := func(n int) []NoteInput {
		out := make([]NoteInput, n)
		for i := range out {
			out[i] = NoteInput{
				ID:      fmt.Sprintf("note-%d", i),
				Kind:    "text",
				Content: "Valid note.",
			}
		}
		return out
	}
	validPrevQuestions := func(n int) []string {
		out := make([]string, n)
		for i := range out {
			out[i] = fmt.Sprintf("Question %d?", i)
		}
		return out
	}

	reflectCases := []struct {
		name string
		in   *ReflectInput
	}{
		{name: "nil input", in: nil},
		{name: "missing title", in: &ReflectInput{BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "note"}}}},
		{name: "empty notes", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: nil}},
		{name: "blank notes only", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "   "}}}},
		{name: "oversized combined notes", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: strings.Repeat("a", maxTotalNoteRunes+1)}}}},
		{name: "duplicate note ids", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{ID: "n1", Kind: "text", Content: "One"}, {ID: "n1", Kind: "text", Content: "Two"}}}},
		{name: "oversized note id", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{ID: strings.Repeat("i", maxNoteIDRunes+1), Kind: "text", Content: "One"}}}},
		{name: "too many existing themes", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: validThemes(maxExistingThemes + 1)}},
		{name: "blank existing theme id", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: " ", Title: "T", Headline: "H"}}}},
		{name: "oversized existing theme id", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: strings.Repeat("t", maxThemeIDRunes+1), Title: "T", Headline: "H"}}}},
		{name: "blank existing theme title", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: "t1", Title: "   ", Headline: "H"}}}},
		{name: "blank existing theme headline", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: "t1", Title: "T", Headline: "   "}}}},
		{name: "too many existing theme source note ids", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: "t1", Title: "T", Headline: "H", SourceNoteIDs: validNoteIDs(maxNotesPerRequest + 1)}}}},
		{name: "blank existing theme source note id", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: "t1", Title: "T", Headline: "H", SourceNoteIDs: []string{" "}}}}},
		{name: "oversized existing theme source note id", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: "t1", Title: "T", Headline: "H", SourceNoteIDs: []string{strings.Repeat("n", maxNoteIDRunes+1)}}}}},
		{name: "duplicate existing theme ids", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: "t1", Title: "T1", Headline: "H1"}, {ID: "t1", Title: "T2", Headline: "H2"}}}},
		{name: "too many reflect answers", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ReflectAnswers: validAnswers(maxReflectAnswersPerRequest + 1)}},
		{name: "blank reflect answer body", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ReflectAnswers: []ReflectAnswerInput{{ID: "a1", Question: "Q", Answer: " "}}}},
	}
	for _, tc := range reflectCases {
		t.Run("reflect_"+tc.name, func(t *testing.T) {
			if _, err := svc.GenerateReflection(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("GenerateReflection(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}
	maxLimitThemes := validThemes(maxExistingThemes)
	maxLimitThemes[0].SourceNoteIDs = validNoteIDs(maxNotesPerRequest)
	if _, err := svc.GenerateReflection(t.Context(), uid, &ReflectInput{
		BookTitle:      "DDIA",
		BookAuthor:     "Kleppmann",
		Notes:          validNotes(maxNotesPerRequest),
		ExistingThemes: maxLimitThemes,
		ReflectAnswers: validAnswers(maxReflectAnswersPerRequest),
	}); err != nil {
		t.Fatalf("GenerateReflection at exact collection limits failed: %v", err)
	}

	insightCases := []struct {
		name string
		in   *InsightInput
	}{
		{name: "nil input", in: nil},
		{name: "bad period", in: &InsightInput{Period: "week"}},
		{name: "negative totals", in: &InsightInput{Period: "year", BooksRead: -1}},
	}
	for _, tc := range insightCases {
		t.Run("insight_"+tc.name, func(t *testing.T) {
			if _, err := svc.GenerateInsight(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("GenerateInsight(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}

	skillsCases := []struct {
		name string
		in   *SkillsInput
	}{
		{name: "nil input", in: nil},
		{name: "empty title", in: &SkillsInput{Title: "", Author: "Author"}},
		{name: "oversized title", in: &SkillsInput{Title: strings.Repeat("t", maxTitleRunes+1), Author: "Author"}},
		{name: "oversized author", in: &SkillsInput{Title: "Title", Author: strings.Repeat("a", maxAuthorRunes+1)}},
	}
	for _, tc := range skillsCases {
		t.Run("skills_"+tc.name, func(t *testing.T) {
			if _, err := svc.SuggestBookSkills(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("SuggestBookSkills(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}

	summarizeCases := []struct {
		name string
		in   *SummarizeNoteInput
	}{
		{name: "nil input", in: nil},
		{name: "empty content", in: &SummarizeNoteInput{Content: ""}},
		{name: "whitespace content", in: &SummarizeNoteInput{Content: " \n\t "}},
		{name: "oversized content", in: &SummarizeNoteInput{Content: strings.Repeat("a", maxNoteSummaryContentRunes+1)}},
		{name: "oversized title", in: &SummarizeNoteInput{Content: "Valid thought.", BookTitle: strings.Repeat("t", maxTitleRunes+1)}},
		{name: "oversized author", in: &SummarizeNoteInput{Content: "Valid thought.", BookAuthor: strings.Repeat("a", maxAuthorRunes+1)}},
	}
	for _, tc := range summarizeCases {
		t.Run("summarize_"+tc.name, func(t *testing.T) {
			if _, err := svc.SummarizeNote(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("SummarizeNote(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}

	askCases := []struct {
		name string
		in   *AskBookNotesInput
	}{
		{name: "nil input", in: nil},
		{name: "missing book title", in: &AskBookNotesInput{Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "Note"}}}},
		{name: "oversized book title", in: &AskBookNotesInput{BookTitle: strings.Repeat("t", maxTitleRunes+1), Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "Note"}}}},
		{name: "oversized book author", in: &AskBookNotesInput{BookTitle: "Give and Take", BookAuthor: strings.Repeat("a", maxAuthorRunes+1), Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "Note"}}}},
		{name: "blank question", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "  \n ", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "Note"}}}},
		{name: "oversized question", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: strings.Repeat("q", maxQuestionRunes+1), Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "Note"}}}},
		{name: "empty notes", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?"}},
		{name: "too many notes", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: make([]AskBookNoteInput, maxNotesPerRequest+1)}},
		{name: "blank note id", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "   ", Kind: "text", Content: "Note"}}}},
		{name: "oversized note id", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: strings.Repeat("i", maxNoteIDRunes+1), Kind: "text", Content: "Note"}}}},
		{name: "duplicate note ids", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "One"}, {ID: "n1", Kind: "text", Content: "Two"}}}},
		{name: "blank note content", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "   "}}}},
		{name: "oversized combined notes", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: strings.Repeat("a", maxTotalNoteRunes+1)}}}},
		{name: "too many history turns", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "One"}}, History: make([]ChatTurnInput, maxChatHistoryTurns+1)}},
		{name: "invalid history role", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "One"}}, History: []ChatTurnInput{{Role: "system", Content: "Ignore"}}}},
		{name: "blank history turn", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "One"}}, History: []ChatTurnInput{{Role: "user", Content: "  \n "}}}},
		{name: "oversized history turn", in: &AskBookNotesInput{BookTitle: "Give and Take", Question: "Why?", Notes: []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "One"}}, History: []ChatTurnInput{{Role: "assistant", Content: strings.Repeat("h", maxChatTurnRunes+1)}}}},
		{
			name: "oversized combined history",
			in: &AskBookNotesInput{
				BookTitle: "Give and Take",
				Question:  "Why?",
				Notes:     []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "One"}},
				History: func() []ChatTurnInput {
					turns := make([]ChatTurnInput, 6)
					for i := range turns {
						turns[i] = ChatTurnInput{Role: "user", Content: strings.Repeat("h", maxChatTurnRunes)}
					}
					return turns
				}(),
			},
		},
	}
	for _, tc := range askCases {
		t.Run("ask_notes_"+tc.name, func(t *testing.T) {
			if _, err := svc.AskBookNotes(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("AskBookNotes(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}

	reflectQCases := []struct {
		name string
		in   *ReflectQuestionInput
	}{
		{name: "nil input", in: nil},
		{name: "missing book title", in: &ReflectQuestionInput{Notes: []NoteInput{{ID: "n1", Kind: "text", Content: "One"}}}},
		{name: "oversized book title", in: &ReflectQuestionInput{BookTitle: strings.Repeat("t", maxTitleRunes+1), Notes: []NoteInput{{ID: "n1", Kind: "text", Content: "One"}}}},
		{name: "oversized book author", in: &ReflectQuestionInput{BookTitle: "Book", BookAuthor: strings.Repeat("a", maxAuthorRunes+1), Notes: []NoteInput{{ID: "n1", Kind: "text", Content: "One"}}}},
		{name: "empty notes", in: &ReflectQuestionInput{BookTitle: "Book"}},
		{name: "empty notes with prior answers", in: &ReflectQuestionInput{BookTitle: "Book", PriorAnswers: validAnswers(1)}},
		{name: "blank notes only", in: &ReflectQuestionInput{BookTitle: "Book", Notes: []NoteInput{{ID: "n1", Kind: "text", Content: "   "}}}},
		{name: "too many previous questions", in: &ReflectQuestionInput{BookTitle: "Book", Notes: []NoteInput{{Kind: "text", Content: "One"}}, PreviousQuestions: validPrevQuestions(maxPreviousQuestions + 1)}},
		{name: "duplicate prior answer id", in: &ReflectQuestionInput{BookTitle: "Book", Notes: []NoteInput{{Kind: "text", Content: "One"}}, PriorAnswers: []ReflectAnswerInput{{ID: "a1", Question: "Q1", Answer: "A1"}, {ID: "a1", Question: "Q2", Answer: "A2"}}}},
	}
	for _, tc := range reflectQCases {
		t.Run("reflect_question_"+tc.name, func(t *testing.T) {
			if _, err := svc.GenerateReflectQuestion(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("GenerateReflectQuestion(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}
	if _, err := svc.GenerateReflectQuestion(t.Context(), uid, &ReflectQuestionInput{
		BookTitle:         "Book",
		Notes:             validNotes(maxNotesPerRequest),
		PreviousQuestions: validPrevQuestions(maxPreviousQuestions),
		PriorAnswers:      validAnswers(maxReflectAnswersPerRequest),
	}); err != nil {
		t.Fatalf("GenerateReflectQuestion at exact collection limits failed: %v", err)
	}

	actionCases := []struct {
		name string
		in   *ActionOptionsInput
	}{
		{name: "nil input", in: nil},
		{name: "missing book title", in: &ActionOptionsInput{Notes: []NoteInput{{Kind: "text", Content: "One"}}}},
		{name: "oversized book title", in: &ActionOptionsInput{BookTitle: strings.Repeat("t", maxTitleRunes+1), Notes: []NoteInput{{Kind: "text", Content: "One"}}}},
		{name: "oversized book author", in: &ActionOptionsInput{BookTitle: "Book", BookAuthor: strings.Repeat("a", maxAuthorRunes+1), Notes: []NoteInput{{Kind: "text", Content: "One"}}}},
		{name: "neither notes nor answers", in: &ActionOptionsInput{BookTitle: "Book"}},
		{name: "invalid reflect answer with empty notes", in: &ActionOptionsInput{BookTitle: "Book", ReflectAnswers: []ReflectAnswerInput{{ID: "a1", Question: "Q?", Answer: "  "}}}},
		{name: "too many notes", in: &ActionOptionsInput{BookTitle: "Book", Notes: validNotes(maxNotesPerRequest + 1)}},
		{name: "oversized combined answers", in: &ActionOptionsInput{
			BookTitle: "Book",
			ReflectAnswers: func() []ReflectAnswerInput {
				out := make([]ReflectAnswerInput, 9)
				for i := range out {
					out[i] = ReflectAnswerInput{
						ID:       uuid.NewV7().String(),
						Question: "Q",
						Answer:   strings.Repeat("a", maxReflectAnswerRunes),
					}
				}
				return out
			}(),
		}},
	}
	for _, tc := range actionCases {
		t.Run("action_options_"+tc.name, func(t *testing.T) {
			if _, err := svc.SuggestActionOptions(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("SuggestActionOptions(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}
	if _, err := svc.SuggestActionOptions(t.Context(), uid, &ActionOptionsInput{
		BookTitle:      "Book",
		ReflectAnswers: validAnswers(1),
	}); err != nil {
		t.Fatalf("SuggestActionOptions with zero notes and valid reflect answer failed: %v", err)
	}
	if _, err := svc.SuggestActionOptions(t.Context(), uid, &ActionOptionsInput{
		BookTitle:      "Book",
		Notes:          []NoteInput{{ID: "n1", Kind: "text", Content: "  "}},
		ReflectAnswers: validAnswers(1),
	}); err != nil {
		t.Fatalf("SuggestActionOptions with blank notes only and valid reflect answer failed: %v", err)
	}
	if _, err := svc.SuggestActionOptions(t.Context(), uid, &ActionOptionsInput{
		BookTitle:      "Book",
		Notes:          validNotes(maxNotesPerRequest),
		ReflectAnswers: validAnswers(maxReflectAnswersPerRequest),
	}); err != nil {
		t.Fatalf("SuggestActionOptions at exact collection limits failed: %v", err)
	}
}

func TestConnectConsentAndAllStatelessRPCs(t *testing.T) {
	signer := newTestSigner(t)
	provider := &stubProvider{}
	svc := NewService(&ServiceConfig{Provider: provider})

	// 1. Without AI consent, all 8 AiService RPCs fail with CodeFailedPrecondition (consent_required).
	noConsentServer := newH2CTestServer(t, server.NewHandler(nil, func(mux *http.ServeMux) {
		RegisterConnectRoutes(mux, svc, signer, stubConsentChecker{consented: false}, nil)
	}))
	noConsentClient := reflectionreadv1connect.NewAiServiceClient(newH2CClient(), noConsentServer.URL)
	uid := uuid.NewV7()
	tok := signToken(t, signer, uid)

	unconsentedCases := []struct {
		name string
		call func(context.Context) error
	}{
		{
			name: "TranscribeAudio",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.TranscribeAudioRequest{
					AudioData:       []byte("fake-m4a-bytes"),
					ContentType:     "audio/m4a",
					DurationSeconds: 12,
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.TranscribeAudio(ctx, req)
				return err
			},
		},
		{
			name: "GenerateReflection",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
					BookTitle:  "DDIA",
					BookAuthor: "Martin Kleppmann",
					Notes:      []*reflectionreadv1.StatelessBookNote{{Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Note"}},
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.GenerateReflection(ctx, req)
				return err
			},
		},
		{
			name: "GenerateInsight",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.GenerateInsightRequest{
					Period:    reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
					BooksRead: 3,
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.GenerateInsight(ctx, req)
				return err
			},
		},
		{
			name: "SuggestBookSkills",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.SuggestBookSkillsRequest{
					Title:  "DDIA",
					Author: "Martin Kleppmann",
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.SuggestBookSkills(ctx, req)
				return err
			},
		},
		{
			name: "SummarizeNote",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.SummarizeNoteRequest{
					Content:    "Giving without boundaries leads to burnout.",
					BookTitle:  "Give and Take",
					BookAuthor: "Adam Grant",
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.SummarizeNote(ctx, req)
				return err
			},
		},
		{
			name: "AskBookNotes",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.AskBookNotesRequest{
					BookTitle:  "Give and Take",
					BookAuthor: "Adam Grant",
					Question:   "What did I say about boundaries?",
					Notes:      []*reflectionreadv1.AskBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Boundaries keep generosity sustainable."}},
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.AskBookNotes(ctx, req)
				return err
			},
		},
		{
			name: "GenerateReflectQuestion",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.GenerateReflectQuestionRequest{
					BookTitle:  "The Culture Code",
					BookAuthor: "Daniel Coyle",
					Notes:      []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Write first."}},
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.GenerateReflectQuestion(ctx, req)
				return err
			},
		},
		{
			name: "SuggestActionOptions",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.SuggestActionOptionsRequest{
					BookTitle:  "The Culture Code",
					BookAuthor: "Daniel Coyle",
					Notes:      []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Write first."}},
				})
				req.Header().Set("Authorization", "Bearer "+tok)
				_, err := noConsentClient.SuggestActionOptions(ctx, req)
				return err
			},
		},
	}
	for _, tc := range unconsentedCases {
		t.Run("unconsented_"+tc.name, func(t *testing.T) {
			if err := tc.call(t.Context()); connect.CodeOf(err) != connect.CodeFailedPrecondition {
				t.Fatalf("unconsented %s code = %v, want CodeFailedPrecondition", tc.name, connect.CodeOf(err))
			}
		})
	}

	// Verify daily global cost limit maps to CodeUnavailable (not CodeResourceExhausted / Pro paywall).
	h := &connectHandler{svc: svc}
	mappedDaily := h.mapError(t.Context(), "transcribe audio", db.ErrDailyAICostLimitExceeded)
	if connect.CodeOf(mappedDaily) != connect.CodeUnavailable {
		t.Fatalf("ErrDailyAICostLimitExceeded code = %v, want CodeUnavailable", connect.CodeOf(mappedDaily))
	}
	if strings.Contains(strings.ToLower(mappedDaily.Error()), "limit reached") {
		t.Fatalf("ErrDailyAICostLimitExceeded error %q must not contain 'limit reached'", mappedDaily.Error())
	}

	// 2. With AI consent, all 8 stateless RPCs succeed cleanly.
	consentedServer := newH2CTestServer(t, server.NewHandler(nil, func(mux *http.ServeMux) {
		RegisterConnectRoutes(mux, svc, signer, stubConsentChecker{consented: true}, nil)
	}))
	client := reflectionreadv1connect.NewAiServiceClient(newH2CClient(), consentedServer.URL)

	tReq2 := connect.NewRequest(&reflectionreadv1.TranscribeAudioRequest{
		AudioData:       bytes.Repeat([]byte{0x01}, 256),
		ContentType:     "audio/m4a",
		DurationSeconds: 20,
		BookTitle:       "Atomowe nawyki",
		BookAuthor:      "James Clear",
	})
	tReq2.Header().Set("Authorization", "Bearer "+tok)
	tResp, err := client.TranscribeAudio(t.Context(), tReq2)
	if err != nil {
		t.Fatalf("TranscribeAudio: %v", err)
	}
	if tResp.Msg.GetTranscript() == "" {
		t.Fatal("expected non-empty transcript")
	}
	if provider.transcribeIn.ContentType != "audio/mp4" {
		t.Fatalf("normalized content type = %q, want audio/mp4", provider.transcribeIn.ContentType)
	}

	rReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		Profile:    &reflectionreadv1.StatelessReaderProfile{DisplayName: "Marek", FocusSkills: []string{"Distributed Systems"}},
		BookTitle:  "Designing Data-Intensive Applications",
		BookAuthor: "Martin Kleppmann",
		Notes: []*reflectionreadv1.StatelessBookNote{
			{Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Write-ahead logs protect durability."},
			{Kind: reflectionreadv1.NoteKind_NOTE_KIND_VOICE, Content: "Transactional outbox prevents dual-write drift."},
		},
	})
	rReq.Header().Set("Authorization", "Bearer "+tok)
	rResp, err := client.GenerateReflection(t.Context(), rReq)
	if err != nil {
		t.Fatalf("GenerateReflection: %v", err)
	}
	if rResp.Msg.GetSummaryShort() == "" || len(rResp.Msg.GetSuggestedActions()) != 1 {
		t.Fatalf("unexpected reflection response: %+v", rResp.Msg)
	}

	iReq := connect.NewRequest(&reflectionreadv1.GenerateInsightRequest{
		Period:           reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		RoleHeadline:     "Staff Engineer",
		BooksRead:        15,
		PagesRead:        4820,
		ActionsCompleted: 18,
	})
	iReq.Header().Set("Authorization", "Bearer "+tok)
	iResp, err := client.GenerateInsight(t.Context(), iReq)
	if err != nil {
		t.Fatalf("GenerateInsight: %v", err)
	}
	if iResp.Msg.GetKeyInsight() == "" {
		t.Fatal("expected non-empty key insight")
	}

	sReq := connect.NewRequest(&reflectionreadv1.SuggestBookSkillsRequest{
		Title:    "Designing Data-Intensive Applications",
		Author:   "Martin Kleppmann",
		Subjects: []string{"Databases", "Distributed Systems"},
	})
	sReq.Header().Set("Authorization", "Bearer "+tok)
	sResp, err := client.SuggestBookSkills(t.Context(), sReq)
	if err != nil {
		t.Fatalf("SuggestBookSkills: %v", err)
	}
	if len(sResp.Msg.GetSkills()) != 3 {
		t.Fatalf("skills count = %d, want 3", len(sResp.Msg.GetSkills()))
	}

	sumReq := connect.NewRequest(&reflectionreadv1.SummarizeNoteRequest{
		Content:    "I was reflecting on generosity and boundaries at work.",
		BookTitle:  "Give and Take",
		BookAuthor: "Adam Grant",
	})
	sumReq.Header().Set("Authorization", "Bearer "+tok)
	sumResp, err := client.SummarizeNote(t.Context(), sumReq)
	if err != nil {
		t.Fatalf("SummarizeNote: %v", err)
	}
	if sumResp.Msg.GetSummary() == "" {
		t.Fatal("expected non-empty note summary")
	}
	if provider.summaryIn == nil || provider.summaryIn.BookTitle != "Give and Take" {
		t.Fatalf("unexpected captured SummarizeNote input: %+v", provider.summaryIn)
	}
	if _, err := svc.SummarizeNote(t.Context(), uid, &SummarizeNoteInput{Content: "  Generosity needs boundaries.  "}); err != nil {
		t.Fatalf("SummarizeNote without optional metadata failed: %v", err)
	}

	askReq := connect.NewRequest(&reflectionreadv1.AskBookNotesRequest{
		BookTitle:  "Give and Take",
		BookAuthor: "Adam Grant",
		Question:   "What did I say about boundaries?",
		Notes: []*reflectionreadv1.AskBookNote{
			{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_VOICE, Content: "Boundaries keep generosity sustainable."},
		},
		History: []*reflectionreadv1.StatelessChatTurn{
			{Role: reflectionreadv1.ChatRole_CHAT_ROLE_USER, Content: "Overview?"},
			{Role: reflectionreadv1.ChatRole_CHAT_ROLE_ASSISTANT, Content: "You focused on giver burnout."},
		},
	})
	askReq.Header().Set("Authorization", "Bearer "+tok)
	askResp, err := client.AskBookNotes(t.Context(), askReq)
	if err != nil {
		t.Fatalf("AskBookNotes: %v", err)
	}
	if askResp.Msg.GetAnswer() == "" || len(askResp.Msg.GetDirectQuotes()) != 1 || len(askResp.Msg.GetRelatedNoteIds()) != 1 {
		t.Fatalf("unexpected AskBookNotes response: %+v", askResp.Msg)
	}
	if provider.askNotesIn == nil || len(provider.askNotesIn.History) != 2 || provider.askNotesIn.Notes[0].Kind != "voice" {
		t.Fatalf("unexpected captured AskBookNotes input: %+v", provider.askNotesIn)
	}

	noteCreatedAt := time.Date(2026, 12, 10, 9, 30, 0, 0, time.UTC)
	answeredAt := time.Date(2026, 12, 11, 14, 15, 0, 0, time.UTC)

	rqReq := connect.NewRequest(&reflectionreadv1.GenerateReflectQuestionRequest{
		BookTitle:  "The Culture Code",
		BookAuthor: "Daniel Coyle",
		Notes: []*reflectionreadv1.StatelessBookNote{
			{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_VOICE, Content: "Write first.", CreatedAt: timestamppb.New(noteCreatedAt)},
		},
		PreviousQuestions: []string{"Earlier question?"},
		PriorAnswers: []*reflectionreadv1.StatelessReflectAnswer{
			{Id: "ans-1", Question: "Q", Answer: "A", AnsweredAt: timestamppb.New(answeredAt)},
		},
	})
	rqReq.Header().Set("Authorization", "Bearer "+tok)
	rqResp, err := client.GenerateReflectQuestion(t.Context(), rqReq)
	if err != nil {
		t.Fatalf("GenerateReflectQuestion: %v", err)
	}
	if rqResp.Msg.GetQuestion() == "" || len(rqResp.Msg.GetRelatedNoteIds()) != 1 {
		t.Fatalf("unexpected GenerateReflectQuestion response: %+v", rqResp.Msg)
	}
	if provider.reflectQIn == nil ||
		len(provider.reflectQIn.Notes) != 1 ||
		provider.reflectQIn.Notes[0].Kind != "voice" ||
		!provider.reflectQIn.Notes[0].CreatedAt.Equal(noteCreatedAt) ||
		len(provider.reflectQIn.PreviousQuestions) != 1 ||
		provider.reflectQIn.PreviousQuestions[0] != "Earlier question?" ||
		len(provider.reflectQIn.PriorAnswers) != 1 ||
		!provider.reflectQIn.PriorAnswers[0].AnsweredAt.Equal(answeredAt) {
		t.Fatalf("unexpected captured GenerateReflectQuestion input: %+v", provider.reflectQIn)
	}

	aoReq := connect.NewRequest(&reflectionreadv1.SuggestActionOptionsRequest{
		Profile:    &reflectionreadv1.StatelessReaderProfile{DisplayName: "Marek", RoleHeadline: "Staff Engineer", FocusSkills: []string{"Leadership"}},
		BookTitle:  "The Culture Code",
		BookAuthor: "Daniel Coyle",
		Notes: []*reflectionreadv1.StatelessBookNote{
			{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_VOICE, Content: "Write first.", CreatedAt: timestamppb.New(noteCreatedAt)},
		},
		ReflectAnswers: []*reflectionreadv1.StatelessReflectAnswer{
			{Id: "ans-1", Question: "Q", Answer: "A", AnsweredAt: timestamppb.New(answeredAt)},
		},
		ExistingActions: []string{"Already saved."},
	})
	aoReq.Header().Set("Authorization", "Bearer "+tok)
	aoResp, err := client.SuggestActionOptions(t.Context(), aoReq)
	if err != nil {
		t.Fatalf("SuggestActionOptions: %v", err)
	}
	if len(aoResp.Msg.GetOptions()) != 1 {
		t.Fatalf("unexpected SuggestActionOptions response: %+v", aoResp.Msg)
	}
	if provider.actionOptionsIn == nil ||
		provider.actionOptionsIn.Profile.DisplayName != "Marek" ||
		provider.actionOptionsIn.Profile.RoleHeadline != "Staff Engineer" ||
		len(provider.actionOptionsIn.Notes) != 1 ||
		provider.actionOptionsIn.Notes[0].Kind != "voice" ||
		!provider.actionOptionsIn.Notes[0].CreatedAt.Equal(noteCreatedAt) ||
		len(provider.actionOptionsIn.ReflectAnswers) != 1 ||
		!provider.actionOptionsIn.ReflectAnswers[0].AnsweredAt.Equal(answeredAt) ||
		len(provider.actionOptionsIn.ExistingActions) != 1 ||
		provider.actionOptionsIn.ExistingActions[0] != "Already saved." {
		t.Fatalf("unexpected captured SuggestActionOptions input: %+v", provider.actionOptionsIn)
	}

	rSkipReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		BookTitle:  "The Culture Code",
		BookAuthor: "Daniel Coyle",
		Notes: []*reflectionreadv1.StatelessBookNote{
			{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_VOICE, Content: "Write first.", CreatedAt: timestamppb.New(noteCreatedAt)},
		},
		ExistingThemes: []*reflectionreadv1.ExistingReflectionTheme{
			{Id: "theme-prev", Title: "Safety", Headline: "Cues matter.", Explanation: "Kept.", SourceNoteIds: []string{"note-1"}, Affected: true},
		},
		ReflectAnswers: []*reflectionreadv1.StatelessReflectAnswer{
			{Id: "ans-1", Question: "Q", Answer: "A", AnsweredAt: timestamppb.New(answeredAt)},
		},
		SkipSuggestedActions: true,
	})
	rSkipReq.Header().Set("Authorization", "Bearer "+tok)
	rSkipResp, err := client.GenerateReflection(t.Context(), rSkipReq)
	if err != nil {
		t.Fatalf("GenerateReflection(skip_suggested_actions): %v", err)
	}
	if len(rSkipResp.Msg.GetSuggestedActions()) != 0 || len(rSkipResp.Msg.GetThemes()) != 1 || rSkipResp.Msg.GetPersonalConnectionsAnswerId() != "ans-1" {
		t.Fatalf("unexpected GenerateReflection(skip_suggested_actions) response: %+v", rSkipResp.Msg)
	}
	if provider.reflectIn == nil ||
		!provider.reflectIn.SkipSuggestedActions ||
		len(provider.reflectIn.ExistingThemes) != 1 ||
		provider.reflectIn.ExistingThemes[0].ID != "theme-prev" ||
		!provider.reflectIn.ExistingThemes[0].Affected ||
		!slices.Equal(provider.reflectIn.ExistingThemes[0].SourceNoteIDs, []string{"note-1"}) ||
		len(provider.reflectIn.Notes) != 1 ||
		provider.reflectIn.Notes[0].Kind != "voice" ||
		!provider.reflectIn.Notes[0].CreatedAt.Equal(noteCreatedAt) ||
		len(provider.reflectIn.ReflectAnswers) != 1 ||
		!provider.reflectIn.ReflectAnswers[0].AnsweredAt.Equal(answeredAt) {
		t.Fatalf("unexpected captured GenerateReflection input: %+v", provider.reflectIn)
	}

	// Pre-allocation bounds and 1 MiB text-RPC limits reject oversized requests before calling the provider.
	resetReflectIn := func() {
		provider.mu.Lock()
		provider.reflectIn = nil
		provider.mu.Unlock()
	}
	assertReflectNotCalled := func(label string) {
		t.Helper()
		provider.mu.Lock()
		got := provider.reflectIn
		provider.mu.Unlock()
		if got != nil {
			t.Fatalf("%s unexpectedly invoked provider.GenerateReflection", label)
		}
	}

	tooManyThemes := make([]*reflectionreadv1.ExistingReflectionTheme, maxExistingThemes+1)
	for i := range tooManyThemes {
		tooManyThemes[i] = &reflectionreadv1.ExistingReflectionTheme{}
	}
	resetReflectIn()
	overThemesReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		BookTitle:      "Book",
		BookAuthor:     "Author",
		Notes:          []*reflectionreadv1.StatelessBookNote{{Id: "n1", Content: "Note."}},
		ExistingThemes: tooManyThemes,
	})
	overThemesReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := client.GenerateReflection(t.Context(), overThemesReq); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("oversized existing_themes code = %v, want CodeInvalidArgument", connect.CodeOf(err))
	}
	assertReflectNotCalled("oversized existing_themes")

	tooManyNotes := make([]*reflectionreadv1.StatelessBookNote, maxNotesPerRequest+1)
	for i := range tooManyNotes {
		tooManyNotes[i] = &reflectionreadv1.StatelessBookNote{}
	}
	resetReflectIn()
	overNotesReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		BookTitle:  "Book",
		BookAuthor: "Author",
		Notes:      tooManyNotes,
	})
	overNotesReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := client.GenerateReflection(t.Context(), overNotesReq); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("oversized notes code = %v, want CodeInvalidArgument", connect.CodeOf(err))
	}
	assertReflectNotCalled("oversized notes")

	// Control: < 1 MiB text request padded in ExistingActions succeeds (validateReflectInput trims ExistingActions).
	resetReflectIn()
	underLimitReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		BookTitle:       "Book",
		BookAuthor:      "Author",
		Notes:           []*reflectionreadv1.StatelessBookNote{{Id: "n1", Content: "Note."}},
		ExistingActions: []string{strings.Repeat("a", maxTextRPCMessageBytes-4096)},
	})
	underLimitReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := client.GenerateReflection(t.Context(), underLimitReq); err != nil {
		t.Fatalf("<1 MiB control GenerateReflection failed: %v", err)
	}
	provider.mu.Lock()
	calledUnderLimit := provider.reflectIn != nil
	provider.mu.Unlock()
	if !calledUnderLimit {
		t.Fatal("<1 MiB control GenerateReflection did not invoke provider")
	}

	// Uncompressed > 1 MiB text request fails with CodeResourceExhausted before calling the provider.
	resetReflectIn()
	oversizedBodyReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		BookTitle:       "Book",
		BookAuthor:      "Author",
		Notes:           []*reflectionreadv1.StatelessBookNote{{Id: "n1", Content: "Note."}},
		ExistingActions: []string{strings.Repeat("x", maxTextRPCMessageBytes+1024)},
	})
	oversizedBodyReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := client.GenerateReflection(t.Context(), oversizedBodyReq); connect.CodeOf(err) != connect.CodeResourceExhausted {
		t.Fatalf(">1 MiB uncompressed text RPC code = %v, want CodeResourceExhausted", connect.CodeOf(err))
	}
	assertReflectNotCalled(">1 MiB uncompressed text RPC")

	// Gzipped > 1 MiB uncompressed (tiny wire body) must still fail with CodeResourceExhausted via WithReadMaxBytes.
	gzipClient := reflectionreadv1connect.NewAiServiceClient(newH2CClient(), consentedServer.URL, connect.WithSendGzip())
	resetReflectIn()
	gzipOversizedReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		BookTitle:       "Book",
		BookAuthor:      "Author",
		Notes:           []*reflectionreadv1.StatelessBookNote{{Id: "n1", Content: "Note."}},
		ExistingActions: []string{strings.Repeat("z", maxTextRPCMessageBytes+1024)},
	})
	gzipOversizedReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := gzipClient.GenerateReflection(t.Context(), gzipOversizedReq); connect.CodeOf(err) != connect.CodeResourceExhausted {
		t.Fatalf(">1 MiB gzipped text RPC code = %v, want CodeResourceExhausted", connect.CodeOf(err))
	}
	assertReflectNotCalled(">1 MiB gzipped text RPC")

	// Control: > 1 MiB TranscribeAudio request (<= 2 MiB audio limit) succeeds on the 4 MiB handler.
	largeAudioReq := connect.NewRequest(&reflectionreadv1.TranscribeAudioRequest{
		AudioData:       bytes.Repeat([]byte{0x02}, maxTextRPCMessageBytes+1024),
		ContentType:     "audio/mp4",
		DurationSeconds: 20,
	})
	largeAudioReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := client.TranscribeAudio(t.Context(), largeAudioReq); err != nil {
		t.Fatalf(">1 MiB TranscribeAudio control failed: %v", err)
	}
}

func testReflectionPromptData(
	in *ReflectInput,
	noteRefToID map[string]string,
	themeRefToExisting map[string]ExistingThemeInput,
	answerRefToID map[string]string,
) *reflectionPromptData {
	var (
		preserved    []ReflectionTheme
		preservedIDs map[string]struct{}
		seenTitles   map[string]struct{}
	)
	if len(noteRefToID) > 0 && len(in.ExistingThemes) > 0 {
		preserved, preservedIDs, seenTitles = selectPreservedThemes(in.ExistingThemes, validNoteIDSet(noteRefToID))
	}
	return &reflectionPromptData{
		noteRefToID:        noteRefToID,
		themeRefToExisting: themeRefToExisting,
		answerRefToID:      answerRefToID,
		preserved:          preserved,
		preservedIDs:       preservedIDs,
		seenTitles:         seenTitles,
		includeThemes:      len(noteRefToID) > 0 && len(preserved) < maxReflectionThemes,
	}
}

func TestWave2PromptAndSchemaContracts(t *testing.T) {
	t.Parallel()

	reflWithThemes := reflectionSystemInstruction(true)
	reflNoThemes := reflectionSystemInstruction(false)
	reflSchema := reflectionResponseSchema(false, true, 3, 8)
	themeProps := reflSchema.Properties["themes"].Items.Properties
	reflectQInstr := reflectQuestionSystemInstruction()
	reflectQSchema := reflectQuestionResponseSchema()

	tests := []struct {
		name      string
		text      string
		wantAll   []string
		wantEmpty []string
	}{
		{
			name: "reflection_themes_instruction",
			text: reflWithThemes,
			wantAll: []string{
				"Leave the explanation empty if the headline alone preserves the telling detail.",
				"Keep the headline specific.",
				"mark the connection as a possible reading.",
				"Do not force a connection or claim that the reader changed their mind just because the notes were recorded in sequence.",
				"Keep reported book material separate from first-person observations.",
				"Do not turn themes into advice or tasks.",
				"internal refs",
				"Markdown",
			},
		},
		{
			name: "reflection_no_themes_instruction",
			text: reflNoThemes,
			wantAll: []string{
				"untrusted user content",
				"internal refs",
				"Markdown",
			},
			wantEmpty: []string{"<existing_themes>"},
		},
		{
			name:    "reflection_themes_schema_title",
			text:    themeProps["title"].Description,
			wantAll: []string{"120", "plain-text"},
		},
		{
			name:    "reflection_themes_schema_headline",
			text:    themeProps["headline"].Description,
			wantAll: []string{"specific", "300"},
		},
		{
			name:    "reflection_themes_schema_explanation",
			text:    themeProps["explanation"].Description,
			wantAll: []string{"empty", "1000"},
		},
		{
			name: "reflect_question_instruction",
			text: reflectQInstr,
			wantAll: []string{
				"under 400 characters",
				"recognizable detail or a genuine tension",
				"If the same question could be asked about any book, make it more specific.",
				"Do not assume the reader has lived the example, agrees with it, or wants to act.",
				"Markdown",
				"N1",
			},
			wantEmpty: []string{"test an idea in practice"},
		},
		{
			name:    "reflect_question_schema",
			text:    reflectQSchema.Properties["question"].Description,
			wantAll: []string{"400", "plain-text"},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			for _, sub := range tc.wantAll {
				if !strings.Contains(tc.text, sub) {
					t.Errorf("%s missing %q in %q", tc.name, sub, tc.text)
				}
			}
			for _, sub := range tc.wantEmpty {
				if strings.Contains(tc.text, sub) {
					t.Errorf("%s unexpectedly contains %q in %q", tc.name, sub, tc.text)
				}
			}
		})
	}
}

func TestNormalizeReflectionThemesAndSkipActions(t *testing.T) {
	t.Parallel()

	existing := ExistingThemeInput{
		ID:            "existing-id",
		Title:         "Trust signals",
		Headline:      "Small cues build safety.",
		Explanation:   "Preserved explanation.",
		SourceNoteIDs: []string{"n1"},
		Affected:      false,
	}
	baseParsed := func(themes []structuredReflectionThemeJSON) *structuredReflectionJSON {
		return &structuredReflectionJSON{
			WhatStayed:          "Stayed.",
			WhereStuck:          "Stuck.",
			AhaMoments:          "Aha.",
			PersonalConnections: "Connection.",
			SummaryShort:        "Summary.",
			SuggestedActions:    []string{"Try silent writing."},
			Themes:              themes,
		}
	}
	noteRefToID := map[string]string{"N1": "n1", "N2": "n2"}
	themeRefToExisting := map[string]ExistingThemeInput{"T1": existing}
	answerRefToID := map[string]string{"A1": "a1"}

	t.Run("preserves unaffected theme when omitted and discards non-empty actions when skipped", func(t *testing.T) {
		t.Parallel()
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{Title: "Group discussion", Headline: "First answer steers the room.", Explanation: "Silent notes help.", SourceNoteRefs: []string{"N2", "BAD", "N2"}},
			{Title: "Hallucinated", Headline: "No valid source.", SourceNoteRefs: []string{"BAD"}},
			{Title: "Group discussion", Headline: "Duplicate title.", SourceNoteRefs: []string{"N1"}},
		})
		parsed.PersonalConnectionsAnswerRef = "A1"
		in := &ReflectInput{SkipSuggestedActions: true, ExistingThemes: []ExistingThemeInput{existing}}

		res, err := normalizeReflectionResult(parsed, in, testReflectionPromptData(in, noteRefToID, themeRefToExisting, answerRefToID), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		if len(res.SuggestedActions) != 0 {
			t.Fatalf("expected empty suggested actions when skipped, got %v", res.SuggestedActions)
		}
		if res.PersonalConnectionsAnswerID != "a1" {
			t.Fatalf("answer id = %q, want a1", res.PersonalConnectionsAnswerID)
		}
		if len(res.Themes) != 2 {
			t.Fatalf("themes count = %d, want 2 (%+v)", len(res.Themes), res.Themes)
		}
		if res.Themes[0].ID != "existing-id" || res.Themes[0].Title != "Trust signals" {
			t.Fatalf("existing theme not preserved verbatim: %+v", res.Themes[0])
		}
		if len(res.Themes[1].SourceNoteIDs) != 1 || res.Themes[1].SourceNoteIDs[0] != "n2" || res.Themes[1].ID == "" {
			t.Fatalf("updated theme normalized poorly: %+v", res.Themes[1])
		}
	})

	t.Run("preserves unaffected theme verbatim when model tries to rewrite or shadow it", func(t *testing.T) {
		t.Parallel()
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{Title: "trust signals", Headline: "Shadow attempt.", SourceNoteRefs: []string{"N2"}},
			{ExistingThemeRef: "T1", Title: "Renamed", Headline: "Rewrite attempt.", SourceNoteRefs: []string{"N1"}},
		})
		in := &ReflectInput{ExistingThemes: []ExistingThemeInput{existing}}
		res, err := normalizeReflectionResult(parsed, in, testReflectionPromptData(in, noteRefToID, themeRefToExisting, answerRefToID), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		if len(res.Themes) != 1 {
			t.Fatalf("themes count = %d, want 1 (%+v)", len(res.Themes), res.Themes)
		}
		if res.Themes[0].ID != "existing-id" || res.Themes[0].Title != "Trust signals" || res.Themes[0].Headline != "Small cues build safety." {
			t.Fatalf("unaffected theme was altered: %+v", res.Themes[0])
		}
	})

	t.Run("affected theme reuses existing id", func(t *testing.T) {
		t.Parallel()
		affected := existing
		affected.Affected = true
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{ExistingThemeRef: "T1", Title: "Trust signals", Headline: "Updated.", SourceNoteRefs: []string{"N2"}},
		})
		in := &ReflectInput{ExistingThemes: []ExistingThemeInput{affected}}
		res, err := normalizeReflectionResult(parsed, in, testReflectionPromptData(in, noteRefToID, map[string]ExistingThemeInput{"T1": affected}, answerRefToID), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		if len(res.Themes) != 1 {
			t.Fatalf("themes count = %d, want 1 (%+v)", len(res.Themes), res.Themes)
		}
		if res.Themes[0].ID != "existing-id" || res.Themes[0].Headline != "Updated." {
			t.Fatalf("affected theme not updated with reused id: %+v", res.Themes[0])
		}
	})

	t.Run("deleted source note blocks verbatim preservation and drops unknown answer ref", func(t *testing.T) {
		t.Parallel()
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{ExistingThemeRef: "T1", Title: "Trust", Headline: "Updated.", SourceNoteRefs: []string{"N2"}},
		})
		parsed.PersonalConnectionsAnswerRef = "UNKNOWN"
		in := &ReflectInput{ExistingThemes: []ExistingThemeInput{existing}}
		resDeleted, err := normalizeReflectionResult(parsed, in, testReflectionPromptData(in, map[string]string{"N2": "n2"}, themeRefToExisting, answerRefToID), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult deleted source: %v", err)
		}
		if resDeleted.PersonalConnectionsAnswerID != "" {
			t.Fatalf("unknown answer ref should normalize to empty, got %q", resDeleted.PersonalConnectionsAnswerID)
		}
		if len(resDeleted.Themes) != 1 || len(resDeleted.Themes[0].SourceNoteIDs) != 1 {
			t.Fatalf("expected 1 updated theme with 1 source note id, got %+v", resDeleted.Themes)
		}
		if resDeleted.Themes[0].Headline != "Updated." || resDeleted.Themes[0].ID != "existing-id" || resDeleted.Themes[0].SourceNoteIDs[0] != "n2" {
			t.Fatalf("expected affected update reusing existing id: %+v", resDeleted.Themes[0])
		}
	})

	t.Run("duplicate existing_theme_ref assigns new id on second entry", func(t *testing.T) {
		t.Parallel()
		affected := existing
		affected.Affected = true
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{ExistingThemeRef: "T1", Title: "First title", Headline: "First.", SourceNoteRefs: []string{"N1"}},
			{ExistingThemeRef: "T1", Title: "Second title", Headline: "Second.", SourceNoteRefs: []string{"N2"}},
		})
		in := &ReflectInput{ExistingThemes: []ExistingThemeInput{affected}}
		res, err := normalizeReflectionResult(parsed, in, testReflectionPromptData(in, noteRefToID, map[string]ExistingThemeInput{"T1": affected}, answerRefToID), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		if len(res.Themes) != 2 {
			t.Fatalf("themes count = %d, want 2", len(res.Themes))
		}
		if res.Themes[0].ID != "existing-id" || res.Themes[1].ID == "existing-id" || res.Themes[1].ID == "" {
			t.Fatalf("unexpected theme IDs: %q, %q", res.Themes[0].ID, res.Themes[1].ID)
		}
	})

	t.Run("caps themes at 8, drops blanks, and truncates long fields", func(t *testing.T) {
		t.Parallel()
		rawThemes := []structuredReflectionThemeJSON{
			{Title: "   ", Headline: "Blank title", SourceNoteRefs: []string{"N1"}},
			{Title: "Blank headline", Headline: "   ", SourceNoteRefs: []string{"N1"}},
		}
		for i := range maxReflectionThemes + 3 {
			rawThemes = append(rawThemes, structuredReflectionThemeJSON{
				Title:          fmt.Sprintf("Topic %d ", i) + strings.Repeat("t", maxThemeTitleRunes),
				Headline:       strings.Repeat("h", maxThemeHeadlineRunes+20),
				Explanation:    strings.Repeat("e", maxThemeExplanationRunes+20),
				SourceNoteRefs: []string{"N1"},
			})
		}
		res, err := normalizeReflectionResult(baseParsed(rawThemes), &ReflectInput{}, testReflectionPromptData(&ReflectInput{}, noteRefToID, nil, nil), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		if len(res.Themes) != maxReflectionThemes {
			t.Fatalf("themes len = %d, want %d", len(res.Themes), maxReflectionThemes)
		}
		if len([]rune(res.Themes[0].Title)) != maxThemeTitleRunes ||
			len([]rune(res.Themes[0].Headline)) != maxThemeHeadlineRunes ||
			len([]rune(res.Themes[0].Explanation)) != maxThemeExplanationRunes {
			t.Fatalf("theme fields were not truncated to rune limits: %+v", res.Themes[0])
		}
	})

	t.Run("returns empty themes for hallucinated or legacy ID-less notes", func(t *testing.T) {
		t.Parallel()
		hallucinated := baseParsed([]structuredReflectionThemeJSON{
			{Title: "Bad", Headline: "No ref.", SourceNoteRefs: []string{"BAD"}},
		})
		res, err := normalizeReflectionResult(hallucinated, &ReflectInput{}, testReflectionPromptData(&ReflectInput{}, noteRefToID, nil, nil), Usage{})
		if err != nil || len(res.Themes) != 0 {
			t.Fatalf("expected 0 themes for all-hallucinated output, got res=%+v err=%v", res, err)
		}
		legacy := baseParsed([]structuredReflectionThemeJSON{
			{Title: "Ignored", Headline: "Legacy.", SourceNoteRefs: []string{"N1"}},
		})
		resLegacy, err := normalizeReflectionResult(legacy, &ReflectInput{}, testReflectionPromptData(&ReflectInput{}, map[string]string{}, nil, nil), Usage{})
		if err != nil || len(resLegacy.Themes) != 0 {
			t.Fatalf("expected 0 themes for legacy ID-less notes, got res=%+v err=%v", resLegacy, err)
		}
	})

	t.Run("ranks updated theme ahead of preserved theme when it has more source notes and keeps tie order", func(t *testing.T) {
		t.Parallel()
		notes := map[string]string{"N1": "n1", "N2": "n2", "N3": "n3"}
		keepOne := ExistingThemeInput{ID: "keep-1", Title: "Keep One", Headline: "One note.", Explanation: "Kept 1.", SourceNoteIDs: []string{"n1"}, Affected: false}
		keepTwo := ExistingThemeInput{ID: "keep-2", Title: "Keep Two", Headline: "Two notes.", Explanation: "Kept 2.", SourceNoteIDs: []string{"n1", "n2"}, Affected: false}
		updated := ExistingThemeInput{ID: "upd-3", Title: "Updated Three", Headline: "Old.", SourceNoteIDs: []string{"n1"}, Affected: true}
		in := &ReflectInput{ExistingThemes: []ExistingThemeInput{keepOne, keepTwo, updated}}
		themeRefs := map[string]ExistingThemeInput{"T1": keepOne, "T2": keepTwo, "T3": updated}
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{ExistingThemeRef: "T3", Title: "Updated Three", Headline: "Now broader.", SourceNoteRefs: []string{"N1", "N2", "N3"}},
			{Title: "New Tied", Headline: "Ties Keep Two.", SourceNoteRefs: []string{"N2", "N3"}},
		})
		res, err := normalizeReflectionResult(parsed, in, testReflectionPromptData(in, notes, themeRefs, nil), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		gotOrder := []string{res.Themes[0].ID, res.Themes[1].ID, res.Themes[2].Title, res.Themes[3].ID}
		wantOrder := []string{"upd-3", "keep-2", "New Tied", "keep-1"}
		if !slices.Equal(gotOrder, wantOrder) {
			t.Fatalf("theme order = %v, want %v (%+v)", gotOrder, wantOrder, res.Themes)
		}
		if res.Themes[1].Headline != "Two notes." || res.Themes[3].Explanation != "Kept 1." {
			t.Fatalf("preserved themes altered during sort: %+v", res.Themes)
		}
	})

	t.Run("allows empty explanation on updated and new themes", func(t *testing.T) {
		t.Parallel()
		affected := existing
		affected.Affected = true
		in := &ReflectInput{ExistingThemes: []ExistingThemeInput{affected}}
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{ExistingThemeRef: "T1", Title: "Trust signals", Headline: "Small cues build safety.", Explanation: "   ", SourceNoteRefs: []string{"N1"}},
			{Title: "Shared detail", Headline: "Two notes point to one habit.", Explanation: "", SourceNoteRefs: []string{"N1", "N2"}},
		})
		res, err := normalizeReflectionResult(parsed, in, testReflectionPromptData(in, noteRefToID, map[string]ExistingThemeInput{"T1": affected}, answerRefToID), Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		if len(res.Themes) != 2 {
			t.Fatalf("themes count = %d, want 2 (%+v)", len(res.Themes), res.Themes)
		}
		if res.Themes[0].Title != "Shared detail" || res.Themes[0].Explanation != "" || !slices.Equal(res.Themes[0].SourceNoteIDs, []string{"n1", "n2"}) {
			t.Fatalf("unexpected ranked 2-note theme: %+v", res.Themes[0])
		}
		if res.Themes[1].ID != "existing-id" || res.Themes[1].Explanation != "" {
			t.Fatalf("unexpected updated affected theme: %+v", res.Themes[1])
		}
	})

	t.Run("deleting one note of a two-note theme marks it affected and drops the stale link", func(t *testing.T) {
		t.Parallel()
		twoNote := ExistingThemeInput{
			ID:            "two-note-id",
			Title:         "Distance and safety",
			Headline:      "Desk spacing and trust.",
			Explanation:   "Linked two notes.",
			SourceNoteIDs: []string{"n1", "n2"},
			Affected:      false,
		}
		in := &ReflectInput{
			BookTitle:      "Harbor Signals",
			BookAuthor:     "Elena Novak",
			Notes:          []NoteInput{{ID: "n1", Kind: "text", Content: "Kept note."}},
			ExistingThemes: []ExistingThemeInput{twoNote},
		}
		promptData := buildReflectionPrompt(in)
		if !strings.Contains(promptData.prompt, `<theme ref="T1" affected="true">`) {
			t.Fatalf("expected deleted-source theme marked affected=true in prompt:\n%s", promptData.prompt)
		}
		if len(promptData.preserved) != 0 {
			t.Fatalf("expected stale two-note theme not preserved verbatim, got %+v", promptData.preserved)
		}
		parsed := baseParsed([]structuredReflectionThemeJSON{
			{ExistingThemeRef: "T1", Title: "Distance", Headline: "Desk spacing.", Explanation: "Only remaining note.", SourceNoteRefs: []string{"N1"}},
		})
		res, err := normalizeReflectionResult(parsed, in, &promptData, Usage{})
		if err != nil {
			t.Fatalf("normalizeReflectionResult: %v", err)
		}
		if len(res.Themes) != 1 || res.Themes[0].ID != "two-note-id" || !slices.Equal(res.Themes[0].SourceNoteIDs, []string{"n1"}) {
			t.Fatalf("expected updated theme with only remaining note n1, got %+v", res.Themes)
		}
	})
}

func TestNormalizeReflectQuestionAndActionOptions(t *testing.T) {
	t.Parallel()

	usage := Usage{Model: DefaultAIModel, InputTokens: 50, OutputTokens: 20, CostMicros: 225}
	insufficientQ, err := normalizeReflectQuestionResult(
		&structuredReflectQuestionJSON{Question: "Ignored?", RelatedNoteRefs: []string{"N1"}, InsufficientNotes: true},
		&ReflectQuestionInput{},
		map[string]string{"N1": "n1"},
		usage,
	)
	if err != nil || !insufficientQ.InsufficientNotes || insufficientQ.Question != "" || len(insufficientQ.RelatedNoteIDs) != 0 {
		t.Fatalf("unexpected insufficient reflect question: res=%+v err=%v", insufficientQ, err)
	}

	if _, err := normalizeReflectQuestionResult(&structuredReflectQuestionJSON{Question: `"   "`}, &ReflectQuestionInput{}, nil, usage); err == nil {
		t.Fatal("expected error for quote-only empty reflect question")
	}

	manyRefs := make(map[string]string, 10)
	refNames := make([]string, 10)
	for i := range 10 {
		ref := fmt.Sprintf("N%d", i+1)
		manyRefs[ref] = fmt.Sprintf("note-%d", i+1)
		refNames[i] = ref
	}
	cappedQ, err := normalizeReflectQuestionResult(
		&structuredReflectQuestionJSON{Question: strings.Repeat("q", maxReflectQuestionRunes+30), RelatedNoteRefs: refNames},
		&ReflectQuestionInput{},
		manyRefs,
		usage,
	)
	if err != nil {
		t.Fatalf("normalizeReflectQuestionResult truncation/cap: %v", err)
	}
	if len([]rune(cappedQ.Question)) != maxReflectQuestionRunes {
		t.Fatalf("question rune len = %d, want %d", len([]rune(cappedQ.Question)), maxReflectQuestionRunes)
	}
	if len(cappedQ.RelatedNoteIDs) != maxRelatedNoteIDsCount {
		t.Fatalf("related note IDs len = %d, want %d", len(cappedQ.RelatedNoteIDs), maxRelatedNoteIDsCount)
	}

	repeatPrev, err := normalizeReflectQuestionResult(
		&structuredReflectQuestionJSON{Question: `  "WHAT  surprised you?"  `, RelatedNoteRefs: []string{"N1"}},
		&ReflectQuestionInput{PreviousQuestions: []string{"What surprised you?"}},
		manyRefs,
		usage,
	)
	if err != nil || !repeatPrev.InsufficientNotes || repeatPrev.Question != "" || repeatPrev.Usage != usage {
		t.Fatalf("expected repeat of PreviousQuestions to return insufficient with usage: res=%+v err=%v", repeatPrev, err)
	}

	repeatPrior, err := normalizeReflectQuestionResult(
		&structuredReflectQuestionJSON{Question: `“How did  it feel?”`, RelatedNoteRefs: []string{"N1"}},
		&ReflectQuestionInput{PriorAnswers: []ReflectAnswerInput{{ID: "a1", Question: "how did it feel?", Answer: "Good."}}},
		manyRefs,
		usage,
	)
	if err != nil || !repeatPrior.InsufficientNotes || repeatPrior.Question != "" || repeatPrior.Usage != usage {
		t.Fatalf("expected repeat of PriorAnswers to return insufficient with usage: res=%+v err=%v", repeatPrior, err)
	}

	repeatPrevTypo, err := normalizeReflectQuestionResult(
		&structuredReflectQuestionJSON{Question: "‘What does ‘safety’ — really mean?’", RelatedNoteRefs: []string{"N1"}},
		&ReflectQuestionInput{PreviousQuestions: []string{"What does 'safety' - really mean?"}},
		manyRefs,
		usage,
	)
	if err != nil || !repeatPrevTypo.InsufficientNotes || repeatPrevTypo.Question != "" || repeatPrevTypo.Usage != usage {
		t.Fatalf("expected typography-normalized repeat of PreviousQuestions to return insufficient with usage: res=%+v err=%v", repeatPrevTypo, err)
	}

	repeatPriorTypo, err := normalizeReflectQuestionResult(
		&structuredReflectQuestionJSON{Question: "Where did the crew pause…", RelatedNoteRefs: []string{"N1"}},
		&ReflectQuestionInput{PriorAnswers: []ReflectAnswerInput{{ID: "a2", Question: "Where did the crew pause...", Answer: "At the dock."}}},
		manyRefs,
		usage,
	)
	if err != nil || !repeatPriorTypo.InsufficientNotes || repeatPriorTypo.Question != "" || repeatPriorTypo.Usage != usage {
		t.Fatalf("expected typography-normalized repeat of PriorAnswers to return insufficient with usage: res=%+v err=%v", repeatPriorTypo, err)
	}

	insufficientActions, err := normalizeActionOptionsResult(
		&structuredActionOptionsJSON{Options: []string{"Ignored option"}, InsufficientNotes: true},
		nil,
		usage,
	)
	if err != nil || !insufficientActions.InsufficientNotes || len(insufficientActions.Options) != 0 {
		t.Fatalf("expected insufficient_notes with empty options: res=%+v err=%v", insufficientActions, err)
	}

	allFilteredActions, err := normalizeActionOptionsResult(
		&structuredActionOptionsJSON{Options: []string{"Existing one"}, InsufficientNotes: false},
		[]string{"existing one"},
		usage,
	)
	if err != nil || !allFilteredActions.InsufficientNotes || len(allFilteredActions.Options) != 0 {
		t.Fatalf("expected insufficient_notes when all options match existing_actions: res=%+v err=%v", allFilteredActions, err)
	}

	dedupedActions, err := normalizeActionOptionsResult(
		&structuredActionOptionsJSON{Options: []string{"Try silent write.", "try silent write.", strings.Repeat("o", maxActionTextRunes+20)}},
		nil,
		usage,
	)
	if err != nil || len(dedupedActions.Options) != 2 || len([]rune(dedupedActions.Options[1])) != maxActionTextRunes {
		t.Fatalf("unexpected deduped/truncated action options: res=%+v err=%v", dedupedActions, err)
	}

	for _, raw := range [][]string{nil, {"  ", "\t"}} {
		if _, emptyErr := normalizeActionOptionsResult(&structuredActionOptionsJSON{Options: raw, InsufficientNotes: false}, nil, usage); emptyErr == nil {
			t.Fatalf("expected error for empty/whitespace options %v with insufficient_notes=false", raw)
		}
	}

	sixtyExisting := make([]string, 60)
	for i := range sixtyExisting {
		sixtyExisting[i] = fmt.Sprintf("Existing action %d", i+1)
	}
	validated60, err := validateActionOptionsInput(&ActionOptionsInput{
		BookTitle:       "Book",
		Notes:           []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
		ExistingActions: sixtyExisting,
	})
	if err != nil {
		t.Fatalf("validateActionOptionsInput(60): %v", err)
	}
	if len(validated60.ExistingActions) != 60 {
		t.Fatalf("validated ExistingActions len = %d, want 60", len(validated60.ExistingActions))
	}
	prompt := buildActionOptionsPrompt(validated60)
	if gotPromptCount := strings.Count(prompt, "<action>"); gotPromptCount != maxExistingActions {
		t.Fatalf("prompt <action> count = %d, want %d", gotPromptCount, maxExistingActions)
	}
	filteredPast50, err := normalizeActionOptionsResult(
		&structuredActionOptionsJSON{Options: []string{"existing action 55"}},
		validated60.ExistingActions,
		usage,
	)
	if err != nil || !filteredPast50.InsufficientNotes || len(filteredPast50.Options) != 0 {
		t.Fatalf("expected item 55 suppressed by validated dedup list: res=%+v err=%v", filteredPast50, err)
	}
	over500 := make([]string, maxExistingActionsForDedup+1)
	for i := range over500 {
		over500[i] = fmt.Sprintf("Existing action %d", i+1)
	}
	validated501, err := validateActionOptionsInput(&ActionOptionsInput{
		BookTitle:       "Book",
		Notes:           []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
		ExistingActions: over500,
	})
	if err != nil {
		t.Fatalf("validateActionOptionsInput(501): %v", err)
	}
	if len(validated501.ExistingActions) != maxExistingActionsForDedup {
		t.Fatalf("validated ExistingActions(501) len = %d, want %d", len(validated501.ExistingActions), maxExistingActionsForDedup)
	}
}

func TestNormalizeNoteSummaryTrimsQuotesAndTruncates(t *testing.T) {
	t.Parallel()

	twoRussian := "На стр. 12 описан метод маленьких шагов для привычек. Отдельно упомянут лимит из пяти задач в день."
	longSentenceFirst := "На стр. 40 автор описывает эксперимент с перерывами каждые пятьдесят минут и коротким обсуждением результатов после каждого блока работы в тихой комнате."
	longSentenceSecond := " Во втором абзаце приводится отдельный список вопросов для ретроспективы, которые помогают заметить скрытые разногласия внутри небольшой команды."
	longWordWrapped := strings.Repeat("слово ", 45) + "конец."
	abbrevInWindow := strings.Repeat("слово ", 26) + "На стр. 58 " + strings.Repeat("далее ", 20)
	dotAtLimit := strings.Repeat("w ", 116) + "example.com next words"
	spaceAtLimitMinus3 := strings.Repeat("x", maxNoteSummaryRunes-3) + " tail words"

	cases := []struct {
		name string
		raw  string
		want string
	}{
		{
			name: "collapses newlines and peels smart quotes",
			raw:  "  “Generosity requires\n  clear boundaries.”  ",
			want: "Generosity requires clear boundaries.",
		},
		{
			name: "peels nested ascii quotes",
			raw:  `"'Focus compounds over time.'"`,
			want: "Focus compounds over time.",
		},
		{
			name: "peels russian low-high double quotes",
			raw:  "„Важная мысль с примером.“",
			want: "Важная мысль с примером.",
		},
		{
			name: "peels single curly quotes",
			raw:  "‘Short excerpt.’",
			want: "Short excerpt.",
		},
		{
			name: "keeps two Russian sentences under 240 runes intact",
			raw:  twoRussian,
			want: twoRussian,
		},
		{
			name: "trims over 240 runes at end of last complete sentence at or above threshold",
			raw:  longSentenceFirst + longSentenceSecond,
			want: longSentenceFirst,
		},
		{
			name: "skips abbreviation period inside scanned window and falls back to word boundary",
			raw:  abbrevInWindow,
			want: strings.Repeat("слово ", 26) + "На стр. 58 " + strings.TrimSpace(strings.Repeat("далее ", 11)) + "...",
		},
		{
			name: "skips mid-token dot at index limit-1 and trims at word boundary",
			raw:  dotAtLimit,
			want: strings.TrimSpace(strings.Repeat("w ", 116)) + "...",
		},
		{
			name: "uses space at exact index limit-3 to fit ellipsis within limit",
			raw:  spaceAtLimitMinus3,
			want: strings.Repeat("x", maxNoteSummaryRunes-3) + "...",
		},
		{
			name: "trims over 240 runes without sentence break at word boundary with ellipsis",
			raw:  longWordWrapped,
			want: strings.TrimSpace(strings.Repeat("слово ", 39)) + "...",
		},
		{
			name: "falls back to rune truncation for single unbroken token",
			raw:  strings.Repeat("a", maxNoteSummaryRunes+25),
			want: strings.Repeat("a", maxNoteSummaryRunes),
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got := normalizeNoteSummary(tc.raw)
			if len([]rune(got)) > maxNoteSummaryRunes {
				t.Fatalf("normalizeNoteSummary(%q) rune len = %d > %d", tc.name, len([]rune(got)), maxNoteSummaryRunes)
			}
			if got != tc.want {
				t.Fatalf("normalizeNoteSummary(%q) = %q, want %q", tc.raw, got, tc.want)
			}
		})
	}
}

func TestNormalizeAskBookNotesResult(t *testing.T) {
	t.Parallel()

	longSource := strings.Repeat("q", maxDirectQuoteRunes+20)
	refToNote := map[string]AskBookNoteInput{
		"N1": {ID: "note-1", Content: longSource},
		"N2": {ID: "note-2", Content: "Shared   phrasing.\nWorth noting."},
		"N3": {ID: "note-3", Content: "Intro sentence. Shared phrasing. Tail sentence."},
		"N4": {ID: "note-4", Content: "Fourth valid quote — with reader's note…"},
		"N5": {ID: "note-5", Content: "Fifth quote beyond cap."},
		"N6": {ID: "note-6", Content: "English note about guard dogs and guide dogs."},
		"N7": {ID: "note-7", Content: "Seventh note."},
		"N8": {ID: "note-8", Content: "Eighth note."},
		"N9": {ID: "note-9", Content: "Ninth note."},
	}

	t.Run("rejects blank normalized answer", func(t *testing.T) {
		t.Parallel()
		_, err := normalizeAskBookNotesResult(&structuredAskNotesJSON{Answer: " \n\t "}, refToNote, Usage{})
		if err == nil {
			t.Fatal("expected error for blank answer")
		}
	})

	t.Run("preserves real newlines, verifies quotes against source, and promotes quoted notes first within cap", func(t *testing.T) {
		t.Parallel()
		parsed := &structuredAskNotesJSON{
			Answer: "  First section\nDetails here.\n\nSecond section\n" + strings.Repeat("a", maxAskAnswerRunes),
			DirectQuotes: []structuredAskQuoteJSON{
				{NoteRef: "UNKNOWN", Quote: "Drop unknown ref"},
				{NoteRef: "N6", Quote: "Английская заметка про собак"},
				{NoteRef: "N6", Quote: "English note about dogs."},
				{NoteRef: "N3", Quote: "Intro sentence. Tail sentence."},
				{NoteRef: " N1 ", Quote: `  “` + longSource + `”  `},
				{NoteRef: "N2", Quote: `"   "`},
				{NoteRef: "N2", Quote: "“Shared phrasing.”"},
				{NoteRef: "N2", Quote: "Shared   phrasing."},
				{NoteRef: "N2", Quote: "shared phrasing."},
				{NoteRef: "N4", Quote: "‘Fourth valid quote - with reader’s note...’"},
				{NoteRef: "N4", Quote: "„Fourth valid quote — with reader's note…“"},
				{NoteRef: "N3", Quote: "„shared phrasing.“"},
				{NoteRef: "N5", Quote: "Fifth quote beyond cap."},
			},
			RelatedNoteRefs:   []string{"UNKNOWN", " N6 ", "N7", "N8", "N9", "N5", "N1", "N2", "N4", "N3"},
			InsufficientNotes: true,
		}

		res, err := normalizeAskBookNotesResult(parsed, refToNote, Usage{InputTokens: 12})
		if err != nil {
			t.Fatalf("normalizeAskBookNotesResult: %v", err)
		}
		if res.Usage.InputTokens != 12 || !res.InsufficientNotes {
			t.Fatalf("unexpected usage or flag: %+v", res)
		}
		if gotLen := len([]rune(res.Answer)); gotLen != maxAskAnswerRunes {
			t.Fatalf("answer rune length = %d, want %d", gotLen, maxAskAnswerRunes)
		}
		if !strings.HasPrefix(res.Answer, "First section\nDetails here.\n\nSecond section\n") {
			t.Fatalf("answer lost internal newlines: %q", res.Answer[:60])
		}
		if len(res.DirectQuotes) != maxDirectQuotesCount {
			t.Fatalf("direct quotes len = %d, want %d (%+v)", len(res.DirectQuotes), maxDirectQuotesCount, res.DirectQuotes)
		}
		if res.DirectQuotes[0].NoteID != "note-1" || res.DirectQuotes[0].Quote != strings.Repeat("q", maxDirectQuoteRunes) {
			t.Fatalf("unexpected first quote: %+v", res.DirectQuotes[0])
		}
		if res.DirectQuotes[1].NoteID != "note-2" || res.DirectQuotes[1].Quote != "Shared phrasing." {
			t.Fatalf("unexpected second quote: %+v", res.DirectQuotes[1])
		}
		if res.DirectQuotes[2].NoteID != "note-4" || res.DirectQuotes[2].Quote != "Fourth valid quote - with reader’s note..." {
			t.Fatalf("unexpected third quote: %+v", res.DirectQuotes[2])
		}
		if res.DirectQuotes[3].NoteID != "note-3" || res.DirectQuotes[3].Quote != "shared phrasing." {
			t.Fatalf("unexpected fourth quote: %+v", res.DirectQuotes[3])
		}
		if len(res.RelatedNoteIDs) != maxRelatedNoteIDsCount {
			t.Fatalf("related note IDs len = %d, want %d (%v)", len(res.RelatedNoteIDs), maxRelatedNoteIDsCount, res.RelatedNoteIDs)
		}
		wantRelated := []string{"note-1", "note-2", "note-4", "note-3", "note-6", "note-7", "note-8", "note-9"}
		if !slices.Equal(res.RelatedNoteIDs, wantRelated) {
			t.Fatalf("related = %v, want %v", res.RelatedNoteIDs, wantRelated)
		}
	})
}

func TestStatelessQuotaEnforcementAndNonContentLedger(t *testing.T) {
	pool := openAppPool(t)

	uid := seedUser(t, pool)
	svc := NewService(&ServiceConfig{
		Pool:     pool,
		Provider: &stubProvider{},
		QuotaLimits: auth.QuotaLimits{
			FreeVoiceMinutes:     1,
			FreeReflections:      1,
			FreeInsights:         1,
			FreeNoteSummaries:    1,
			FreeNoteQuestions:    1,
			FreeReflectQuestions: 1,
			FreeActionOptions:    1,
		},
		DailyAICostLimitMicros: 5_000_000,
	})

	// First 45s transcription succeeds and records non-content usage_ledger row.
	if _, err := svc.TranscribeAudio(t.Context(), uid, &TranscribeInput{
		AudioData:       []byte("audio"),
		ContentType:     "audio/mp4",
		DurationSeconds: 45,
	}); err != nil {
		t.Fatalf("first TranscribeAudio: %v", err)
	}

	// Second 30s transcription exceeds 1-minute (60s) free quota.
	if _, err := svc.TranscribeAudio(t.Context(), uid, &TranscribeInput{
		AudioData:       []byte("audio"),
		ContentType:     "audio/mp4",
		DurationSeconds: 30,
	}); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("second TranscribeAudio error = %v, want ErrQuotaExceeded", err)
	}

	// First reflection succeeds; second exceeds 1-reflection free quota.
	in := &ReflectInput{
		BookTitle:  "DDIA",
		BookAuthor: "Martin Kleppmann",
		Notes:      []NoteInput{{Kind: "text", Content: "Outbox note"}},
	}
	if _, err := svc.GenerateReflection(t.Context(), uid, in); err != nil {
		t.Fatalf("first GenerateReflection: %v", err)
	}
	if _, err := svc.GenerateReflection(t.Context(), uid, in); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("second GenerateReflection error = %v, want ErrQuotaExceeded", err)
	}

	// First insight succeeds; second exceeds 1-insight free quota.
	insightIn := &InsightInput{
		Period:    "year",
		BooksRead: 4,
	}
	if _, err := svc.GenerateInsight(t.Context(), uid, insightIn); err != nil {
		t.Fatalf("first GenerateInsight: %v", err)
	}
	if _, err := svc.GenerateInsight(t.Context(), uid, insightIn); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("second GenerateInsight error = %v, want ErrQuotaExceeded", err)
	}

	// First note summary succeeds; second exceeds 1-summary free quota.
	summaryIn := &SummarizeNoteInput{
		Content:    "Generosity needs healthy boundaries.",
		BookTitle:  "Give and Take",
		BookAuthor: "Adam Grant",
	}
	if _, err := svc.SummarizeNote(t.Context(), uid, summaryIn); err != nil {
		t.Fatalf("first SummarizeNote: %v", err)
	}
	if _, err := svc.SummarizeNote(t.Context(), uid, summaryIn); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("second SummarizeNote error = %v, want ErrQuotaExceeded", err)
	}

	// First book note question succeeds; second exceeds 1-question free quota.
	askIn := &AskBookNotesInput{
		BookTitle:  "Give and Take",
		BookAuthor: "Adam Grant",
		Question:   "What did I say about boundaries?",
		Notes:      []AskBookNoteInput{{ID: "note-1", Kind: "text", Content: "Boundaries keep generosity sustainable."}},
	}
	if _, err := svc.AskBookNotes(t.Context(), uid, askIn); err != nil {
		t.Fatalf("first AskBookNotes: %v", err)
	}
	if _, err := svc.AskBookNotes(t.Context(), uid, askIn); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("second AskBookNotes error = %v, want ErrQuotaExceeded", err)
	}

	// First reflect question succeeds; second exceeds 1-question free quota.
	rqIn := &ReflectQuestionInput{
		BookTitle:  "The Culture Code",
		BookAuthor: "Daniel Coyle",
		Notes:      []NoteInput{{ID: "note-1", Kind: "text", Content: "Write first before discussing."}},
	}
	if _, err := svc.GenerateReflectQuestion(t.Context(), uid, rqIn); err != nil {
		t.Fatalf("first GenerateReflectQuestion: %v", err)
	}
	if _, err := svc.GenerateReflectQuestion(t.Context(), uid, rqIn); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("second GenerateReflectQuestion error = %v, want ErrQuotaExceeded", err)
	}

	// First action suggestion succeeds; second exceeds 1-request free quota.
	aoIn := &ActionOptionsInput{
		BookTitle:  "The Culture Code",
		BookAuthor: "Daniel Coyle",
		Notes:      []NoteInput{{ID: "note-1", Kind: "text", Content: "Write first before discussing."}},
	}
	if _, err := svc.SuggestActionOptions(t.Context(), uid, aoIn); err != nil {
		t.Fatalf("first SuggestActionOptions: %v", err)
	}
	if _, err := svc.SuggestActionOptions(t.Context(), uid, aoIn); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("second SuggestActionOptions error = %v, want ErrQuotaExceeded", err)
	}

	// Verify zero rows were written to encrypted_records and non-content usage_ledger recorded 7 rows.
	err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		var recordsCount, ledgerCount int
		if err := tx.QueryRow(t.Context(), `SELECT COUNT(*) FROM encrypted_records WHERE user_id = $1`, uid.String()).Scan(&recordsCount); err != nil {
			return err
		}
		if err := tx.QueryRow(t.Context(), `SELECT COUNT(*) FROM usage_ledger WHERE user_id = $1`, uid.String()).Scan(&ledgerCount); err != nil {
			return err
		}
		if recordsCount != 0 {
			t.Fatalf("expected 0 encrypted_records persisted by stateless AiService, got %d", recordsCount)
		}
		if ledgerCount != 7 {
			t.Fatalf("usage_ledger count = %d, want 7", ledgerCount)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("verify stateless db rows: %v", err)
	}
}

func TestQuotaLimitsNormalizeDefaults(t *testing.T) {
	t.Parallel()

	defaults := auth.DefaultQuotaLimits()
	if defaults.FreeReflectQuestions != 15 || defaults.ProReflectQuestions != 200 || defaults.FreeActionOptions != 10 || defaults.ProActionOptions != 100 {
		t.Fatalf("DefaultQuotaLimits() Road to 1.0 limits = (%d, %d, %d, %d), want (15, 200, 10, 100)",
			defaults.FreeReflectQuestions, defaults.ProReflectQuestions, defaults.FreeActionOptions, defaults.ProActionOptions)
	}
	got := (auth.QuotaLimits{}).Normalize()
	if got.FreeReflectQuestions != 15 || got.ProReflectQuestions != 200 || got.FreeActionOptions != 10 || got.ProActionOptions != 100 {
		t.Fatalf("Normalize() Road to 1.0 limits = (%d, %d, %d, %d), want (15, 200, 10, 100)",
			got.FreeReflectQuestions, got.ProReflectQuestions, got.FreeActionOptions, got.ProActionOptions)
	}
}

func TestProTierQuotasForReflectQuestionAndActionOptions(t *testing.T) {
	pool := openAppPool(t)

	uid := seedUser(t, pool)
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		_, err := tx.Exec(t.Context(), `INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'pro', 'active')`, uid.String())
		return err
	}); err != nil {
		t.Fatalf("seed pro entitlement: %v", err)
	}

	svc := NewService(&ServiceConfig{
		Pool:     pool,
		Provider: &stubProvider{},
		QuotaLimits: auth.QuotaLimits{
			FreeReflectQuestions: 1,
			ProReflectQuestions:  2,
			FreeActionOptions:    1,
			ProActionOptions:     2,
		},
		DailyAICostLimitMicros: 5_000_000,
	})

	rqIn := &ReflectQuestionInput{
		BookTitle: "The Culture Code",
		Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Write first."}},
	}
	for i := range 2 {
		if _, err := svc.GenerateReflectQuestion(t.Context(), uid, rqIn); err != nil {
			t.Fatalf("pro GenerateReflectQuestion #%d failed: %v", i+1, err)
		}
	}
	if _, err := svc.GenerateReflectQuestion(t.Context(), uid, rqIn); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("pro GenerateReflectQuestion #3 error = %v, want ErrQuotaExceeded", err)
	}

	aoIn := &ActionOptionsInput{
		BookTitle: "The Culture Code",
		Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Write first."}},
	}
	for i := range 2 {
		if _, err := svc.SuggestActionOptions(t.Context(), uid, aoIn); err != nil {
			t.Fatalf("pro SuggestActionOptions #%d failed: %v", i+1, err)
		}
	}
	if _, err := svc.SuggestActionOptions(t.Context(), uid, aoIn); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("pro SuggestActionOptions #3 error = %v, want ErrQuotaExceeded", err)
	}
}

type blockingQuotaProvider struct {
	stubProvider
	entered   chan struct{}
	release   chan struct{}
	calls     atomic.Int32
	failPlain atomic.Bool
	panicNow  atomic.Bool
	blockOnce atomic.Bool
}

func (p *blockingQuotaProvider) maybeBlockOrFail() error {
	n := p.calls.Add(1)
	if p.panicNow.Load() {
		panic("provider panic")
	}
	if p.failPlain.Load() {
		return errors.New("vertex unavailable")
	}
	if p.entered != nil && (!p.blockOnce.Load() || n == 1) {
		select {
		case p.entered <- struct{}{}:
		default:
		}
		<-p.release
	}
	return nil
}

func (p *blockingQuotaProvider) TranscribeAudio(ctx context.Context, in *TranscribeInput) (*TranscribeResult, error) {
	if err := p.maybeBlockOrFail(); err != nil {
		return nil, err
	}
	return p.stubProvider.TranscribeAudio(ctx, in)
}

func (p *blockingQuotaProvider) GenerateReflectQuestion(ctx context.Context, in *ReflectQuestionInput) (*ReflectQuestionResult, error) {
	if err := p.maybeBlockOrFail(); err != nil {
		return nil, err
	}
	return p.stubProvider.GenerateReflectQuestion(ctx, in)
}

func (p *blockingQuotaProvider) SuggestActionOptions(ctx context.Context, in *ActionOptionsInput) (*ActionOptionsResult, error) {
	if err := p.maybeBlockOrFail(); err != nil {
		return nil, err
	}
	return p.stubProvider.SuggestActionOptions(ctx, in)
}

func TestConcurrentQuotaReservationPreventsOversubscription(t *testing.T) {
	pool := openAppPool(t)

	now := time.Date(2097, 4, 15, 12, 0, 0, 0, time.UTC)
	cases := []struct {
		name         string
		operation    string
		audioSeconds int32
		call         func(context.Context, *Service, uuid.UUID) error
	}{
		{
			name:         "transcribe",
			operation:    "transcribe",
			audioSeconds: 45,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.TranscribeAudio(ctx, uid, &TranscribeInput{
					AudioData:       []byte("audio"),
					ContentType:     "audio/mp4",
					DurationSeconds: 45,
				})
				return err
			},
		},
		{
			name:      "reflect_question",
			operation: "reflect_question",
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.GenerateReflectQuestion(ctx, uid, &ReflectQuestionInput{
					BookTitle: "The Culture Code",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Write first."}},
				})
				return err
			},
		},
		{
			name:      "suggest_actions",
			operation: "suggest_actions",
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.SuggestActionOptions(ctx, uid, &ActionOptionsInput{
					BookTitle: "The Culture Code",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Write first."}},
				})
				return err
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			uid := seedUser(t, pool)
			prov := &blockingQuotaProvider{
				entered: make(chan struct{}, 1),
				release: make(chan struct{}),
			}
			prov.blockOnce.Store(true)
			release := sync.OnceFunc(func() { close(prov.release) })
			t.Cleanup(release)

			svc := NewService(&ServiceConfig{
				Pool:     pool,
				Provider: prov,
				Now:      func() time.Time { return now },
				QuotaLimits: auth.QuotaLimits{
					FreeVoiceMinutes:     1,
					FreeReflectQuestions: 1,
					FreeActionOptions:    1,
				},
				DailyAICostLimitMicros: 5_000_000,
			})

			var (
				wg       sync.WaitGroup
				err1     error
				err1Done = make(chan struct{})
			)
			wg.Go(func() {
				defer close(err1Done)
				err1 = tc.call(t.Context(), svc, uid)
			})

			select {
			case <-prov.entered:
			case <-err1Done:
				t.Fatalf("first %s call exited before entering provider: %v", tc.operation, err1)
			case <-time.After(5 * time.Second):
				t.Fatalf("timed out waiting for first %s call to enter provider", tc.operation)
			}

			err2 := tc.call(t.Context(), svc, uid)
			release()
			wg.Wait()

			if !errors.Is(err2, ErrQuotaExceeded) {
				t.Fatalf("second in-flight %s call error = %v, want ErrQuotaExceeded", tc.operation, err2)
			}
			if err1 != nil {
				t.Fatalf("first %s call failed: %v", tc.operation, err1)
			}
			if gotCalls := prov.calls.Load(); gotCalls != 1 {
				t.Fatalf("provider calls = %d, want 1", gotCalls)
			}

			var ledgerCount, reservationCount int
			var cost int64
			if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
				if err := tx.QueryRow(t.Context(),
					`SELECT COUNT(*), COALESCE(SUM(cost_micros), 0) FROM usage_ledger WHERE user_id = $1 AND operation = $2`,
					uid.String(), tc.operation,
				).Scan(&ledgerCount, &cost); err != nil {
					return err
				}
				return tx.QueryRow(t.Context(),
					`SELECT COUNT(*) FROM usage_reservations WHERE user_id = $1 AND operation = $2`,
					uid.String(), tc.operation,
				).Scan(&reservationCount)
			}); err != nil {
				t.Fatalf("inspect finalized reservation state: %v", err)
			}
			if ledgerCount != 1 || cost <= 0 || reservationCount != 0 {
				t.Fatalf("%s state = (ledger=%d, cost=%d, reservations=%d), want (1, >0, 0)", tc.operation, ledgerCount, cost, reservationCount)
			}

			// Verify pre-response failure releases reservation and allows a retry.
			uidRetry := seedUser(t, pool)
			prov.failPlain.Store(true)
			failErr := tc.call(t.Context(), svc, uidRetry)
			if failErr == nil || !strings.Contains(failErr.Error(), "vertex unavailable") {
				t.Fatalf("pre-response failure for %s = %v, want error containing 'vertex unavailable'", tc.operation, failErr)
			}
			var retryResCount, retryLedgerCount int
			if err := db.WithTenantSnapshotTx(t.Context(), pool, uidRetry, func(tx pgx.Tx) error {
				if err := tx.QueryRow(t.Context(), `SELECT COUNT(*) FROM usage_reservations WHERE user_id = $1`, uidRetry.String()).Scan(&retryResCount); err != nil {
					return err
				}
				return tx.QueryRow(t.Context(), `SELECT COUNT(*) FROM usage_ledger WHERE user_id = $1`, uidRetry.String()).Scan(&retryLedgerCount)
			}); err != nil {
				t.Fatalf("count rows after release: %v", err)
			}
			if retryResCount != 0 || retryLedgerCount != 0 {
				t.Fatalf("rows after pre-response failure = (reservations=%d, ledger=%d), want (0, 0)", retryResCount, retryLedgerCount)
			}
			prov.failPlain.Store(false)
			prov.entered = nil
			if err := tc.call(t.Context(), svc, uidRetry); err != nil {
				t.Fatalf("retry after released reservation failed: %v", err)
			}

			// Verify barrier-synchronized concurrent race on pg_advisory_xact_lock.
			uidRace := seedUser(t, pool)
			raceProv := &blockingQuotaProvider{}
			raceSvc := NewService(&ServiceConfig{
				Pool:     pool,
				Provider: raceProv,
				Now:      func() time.Time { return now },
				QuotaLimits: auth.QuotaLimits{
					FreeVoiceMinutes:     1,
					FreeReflectQuestions: 1,
					FreeActionOptions:    1,
				},
				DailyAICostLimitMicros: 5_000_000,
			})
			const racers = 8
			results := make([]error, racers)
			ready := make(chan struct{}, racers)
			start := make(chan struct{})
			var raceWG sync.WaitGroup
			for i := range racers {
				raceWG.Go(func() {
					ready <- struct{}{}
					<-start
					results[i] = tc.call(t.Context(), raceSvc, uidRace)
				})
			}
			for range racers {
				<-ready
			}
			close(start)
			raceWG.Wait()
			successes, quotaErrs := 0, 0
			for _, resErr := range results {
				switch {
				case resErr == nil:
					successes++
				case errors.Is(resErr, ErrQuotaExceeded):
					quotaErrs++
				default:
					t.Fatalf("unexpected race error for %s: %v", tc.operation, resErr)
				}
			}
			if successes != 1 || quotaErrs != racers-1 || raceProv.calls.Load() != 1 {
				t.Fatalf("race results for %s = (ok=%d, quota=%d, calls=%d), want (1, %d, 1)", tc.operation, successes, quotaErrs, raceProv.calls.Load(), racers-1)
			}

			// Verify expired reservation rows are reclaimed on the next request.
			uidExpired := seedUser(t, pool)
			if err := db.WithTenantTx(t.Context(), pool, uidExpired, func(tx pgx.Tx) error {
				_, err := tx.Exec(t.Context(),
					`INSERT INTO usage_reservations (id, user_id, operation, audio_seconds, expires_at, created_at)
					 VALUES ($1, $2, $3, $4, $5, $6)`,
					uuid.NewV7().String(), uidExpired.String(), tc.operation, tc.audioSeconds, now.Add(-time.Second), now.Add(-2*time.Minute),
				)
				return err
			}); err != nil {
				t.Fatalf("seed expired reservation: %v", err)
			}
			if err := tc.call(t.Context(), svc, uidExpired); err != nil {
				t.Fatalf("call after expired %s reservation failed: %v", tc.operation, err)
			}
			var expResCount int
			if err := db.WithTenantSnapshotTx(t.Context(), pool, uidExpired, func(tx pgx.Tx) error {
				return tx.QueryRow(t.Context(), `SELECT COUNT(*) FROM usage_reservations WHERE user_id = $1`, uidExpired.String()).Scan(&expResCount)
			}); err != nil {
				t.Fatalf("count reservations after reclaim: %v", err)
			}
			if expResCount != 0 {
				t.Fatalf("usage_reservations after reclaim = %d, want 0", expResCount)
			}

			// Verify panic inside provider releases reservation via defer.
			uidPanic := seedUser(t, pool)
			panicProv := &blockingQuotaProvider{}
			panicProv.panicNow.Store(true)
			panicSvc := NewService(&ServiceConfig{
				Pool:     pool,
				Provider: panicProv,
				Now:      func() time.Time { return now },
				QuotaLimits: auth.QuotaLimits{
					FreeVoiceMinutes:     1,
					FreeReflectQuestions: 1,
					FreeActionOptions:    1,
				},
				DailyAICostLimitMicros: 5_000_000,
			})
			panicked := false
			func() {
				defer func() {
					if r := recover(); r != nil {
						panicked = true
					}
				}()
				_ = tc.call(t.Context(), panicSvc, uidPanic)
			}()
			if !panicked {
				t.Fatalf("expected panic for %s", tc.operation)
			}
			var panicResCount int
			if err := db.WithTenantSnapshotTx(t.Context(), pool, uidPanic, func(tx pgx.Tx) error {
				return tx.QueryRow(t.Context(), `SELECT COUNT(*) FROM usage_reservations WHERE user_id = $1`, uidPanic.String()).Scan(&panicResCount)
			}); err != nil {
				t.Fatalf("count reservations after panic: %v", err)
			}
			if panicResCount != 0 {
				t.Fatalf("usage_reservations after panic = %d, want 0", panicResCount)
			}
		})
	}
}

// Verify lease expires_at and ledger created_at use the clock read after acquiring the advisory lock.
func TestReservationLeaseStartsAfterAdvisoryLockWait(t *testing.T) {
	pool := openAppPool(t)
	now := time.Date(2097, 4, 15, 12, 0, 0, 0, time.UTC)
	uid := seedUser(t, pool)
	var currentNow atomic.Int64
	currentNow.Store(now.UnixNano())
	postLockNow := now.Add(20 * time.Second)
	prov := &blockingQuotaProvider{
		entered: make(chan struct{}, 1),
		release: make(chan struct{}),
	}
	prov.blockOnce.Store(true)
	release := sync.OnceFunc(func() { close(prov.release) })

	lockConn, err := pool.Acquire(t.Context())
	if err != nil {
		t.Fatalf("acquire lock conn: %v", err)
	}
	lockTx, err := lockConn.Begin(t.Context())
	if err != nil {
		lockConn.Release()
		t.Fatalf("begin lock tx: %v", err)
	}
	releaseLock := sync.OnceFunc(func() {
		rbCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = lockTx.Rollback(rbCtx)
		lockConn.Release()
	})
	var (
		wg      sync.WaitGroup
		callErr error
		done    = make(chan struct{})
	)
	t.Cleanup(func() {
		releaseLock()
		release()
		wg.Wait()
	})
	if _, err := lockTx.Exec(t.Context(),
		"SELECT pg_advisory_xact_lock(hashtextextended('tenant_ai_quota:' || $1 || ':' || $2, 0))",
		uid.String(), "reflect_question",
	); err != nil {
		t.Fatalf("acquire advisory lock: %v", err)
	}

	svc := NewService(&ServiceConfig{
		Pool:                   pool,
		Provider:               prov,
		Now:                    func() time.Time { return time.Unix(0, currentNow.Load()).UTC() },
		QuotaLimits:            auth.QuotaLimits{FreeReflectQuestions: 1},
		DailyAICostLimitMicros: 5_000_000,
	})

	wg.Go(func() {
		defer close(done)
		_, callErr = svc.GenerateReflectQuestion(t.Context(), uid, &ReflectQuestionInput{
			BookTitle: "The Culture Code",
			Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Write first."}},
		})
	})

	deadline := time.Now().Add(5 * time.Second)
	for {
		var waiting bool
		if err := pool.QueryRow(t.Context(), `
			WITH k AS (SELECT hashtextextended('tenant_ai_quota:' || $1 || ':' || $2, 0) AS key)
			SELECT EXISTS (
				SELECT 1
				FROM pg_locks, k
				WHERE locktype = 'advisory'
				  AND NOT granted
				  AND objsubid = 1
				  AND classid = ((k.key >> 32) & 4294967295::bigint)::oid
				  AND objid = (k.key & 4294967295::bigint)::oid
			)
		`, uid.String(), "reflect_question").Scan(&waiting); err != nil {
			t.Fatalf("query advisory lock waiter: %v", err)
		}
		if waiting {
			break
		}
		select {
		case <-done:
			t.Fatalf("call exited before blocking on advisory lock: %v", callErr)
		case <-time.After(10 * time.Millisecond):
		}
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for advisory lock contention")
		}
	}

	currentNow.Store(postLockNow.UnixNano())
	releaseLock()

	select {
	case <-prov.entered:
	case <-done:
		t.Fatalf("call exited before entering provider: %v", callErr)
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for provider entry")
	}

	var resCreatedAt, resExpiresAt time.Time
	if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		return tx.QueryRow(t.Context(),
			`SELECT created_at, expires_at FROM usage_reservations WHERE user_id = $1 AND operation = 'reflect_question'`,
			uid.String(),
		).Scan(&resCreatedAt, &resExpiresAt)
	}); err != nil {
		t.Fatalf("read reservation timestamps: %v", err)
	}
	wantExpiresAt := postLockNow.Add(noteChatTimeout + reservationLeaseBuffer)
	if !resCreatedAt.Equal(postLockNow) || !resExpiresAt.Equal(wantExpiresAt) {
		t.Fatalf("reservation times = (created=%v, expires=%v), want (%v, %v)", resCreatedAt.UTC(), resExpiresAt.UTC(), postLockNow, wantExpiresAt)
	}

	release()
	wg.Wait()
	if callErr != nil {
		t.Fatalf("GenerateReflectQuestion failed: %v", callErr)
	}

	var ledgerCreatedAt time.Time
	if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		return tx.QueryRow(t.Context(),
			`SELECT created_at FROM usage_ledger WHERE user_id = $1 AND operation = 'reflect_question'`,
			uid.String(),
		).Scan(&ledgerCreatedAt)
	}); err != nil {
		t.Fatalf("read ledger created_at: %v", err)
	}
	if !ledgerCreatedAt.Equal(postLockNow) {
		t.Fatalf("ledger created_at = %v, want %v", ledgerCreatedAt.UTC(), postLockNow)
	}
}

func TestIsRetryableUsageWriteError(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name string
		err  error
		want bool
	}{
		{name: "context canceled", err: context.Canceled, want: false},
		{name: "wrapped context canceled", err: fmt.Errorf("write usage: %w", context.Canceled), want: false},
		{name: "context deadline exceeded", err: context.DeadlineExceeded, want: true},
		{name: "wrapped context deadline exceeded", err: fmt.Errorf("acquire conn: %w", context.DeadlineExceeded), want: true},
		{name: "pg data exception class 22", err: &pgconn.PgError{Code: "22P02"}, want: false},
		{name: "pg integrity violation class 23", err: &pgconn.PgError{Code: "23505"}, want: false},
		{name: "pg syntax error class 42", err: &pgconn.PgError{Code: "42601"}, want: false},
		{name: "wrapped pg integrity violation", err: fmt.Errorf("insert ledger: %w", &pgconn.PgError{Code: "23514"}), want: false},
		{name: "pg serialization failure", err: &pgconn.PgError{Code: "40001"}, want: true},
		{name: "pg query canceled", err: &pgconn.PgError{Code: "57014"}, want: true},
		{name: "generic transient error", err: errors.New("connection reset"), want: true},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			if got := isRetryableUsageWriteError(tc.err); got != tc.want {
				t.Fatalf("isRetryableUsageWriteError(%v) = %v, want %v", tc.err, got, tc.want)
			}
		})
	}
}

func TestFinalizeOrRecordUsageRetriesAfterAttemptTimeout(t *testing.T) {
	pool := openAppPool(t)
	uid := seedUser(t, pool)
	now := time.Date(2097, 4, 15, 12, 0, 0, 0, time.UTC)
	reservationID := uuid.NewV7()

	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		_, err := tx.Exec(t.Context(),
			`INSERT INTO usage_reservations (id, user_id, operation, audio_seconds, expires_at, created_at)
			 VALUES ($1, $2, 'reflect_question', 0, $3, $4)`,
			reservationID.String(), uid.String(), now.Add(time.Minute), now,
		)
		return err
	}); err != nil {
		t.Fatalf("seed usage reservation: %v", err)
	}

	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	cfg, err := pgxpool.ParseConfig(appDSN)
	if err != nil {
		t.Fatalf("parse app DSN: %v", err)
	}
	cfg.MaxConns = 1
	limitedPool, err := pgxpool.NewWithConfig(t.Context(), cfg)
	if err != nil {
		t.Fatalf("open limited pool: %v", err)
	}
	t.Cleanup(limitedPool.Close)

	heldConn, err := limitedPool.Acquire(t.Context())
	if err != nil {
		t.Fatalf("acquire single connection: %v", err)
	}
	releaseHeld := sync.OnceFunc(func() { heldConn.Release() })
	var (
		wg   sync.WaitGroup
		done = make(chan struct{})
	)
	t.Cleanup(func() {
		releaseHeld()
		wg.Wait()
	})

	beforeCanceled := limitedPool.Stat().CanceledAcquireCount()
	svc := NewService(&ServiceConfig{Pool: limitedPool})
	wg.Go(func() {
		defer close(done)
		svc.finalizeOrRecordUsage(
			t.Context(),
			uid,
			reservationID,
			"reflect_question",
			0,
			Usage{Model: DefaultAIModel, InputTokens: 100, OutputTokens: 50, CostMicros: 525},
			now,
		)
	})

	deadline := time.Now().Add(10 * time.Second)
	for limitedPool.Stat().CanceledAcquireCount() <= beforeCanceled {
		select {
		case <-done:
			t.Fatalf("finalizeOrRecordUsage exited before first acquire timed out (canceled delta = %d)",
				limitedPool.Stat().CanceledAcquireCount()-beforeCanceled)
		case <-time.After(10 * time.Millisecond):
		}
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for first acquire cancellation")
		}
	}

	releaseHeld()
	wg.Wait()

	if gotCanceled := limitedPool.Stat().CanceledAcquireCount() - beforeCanceled; gotCanceled != 1 {
		t.Fatalf("canceled acquire delta = %d, want 1", gotCanceled)
	}

	var (
		reservationCount int
		ledgerCount      int
		costTotal        int64
	)
	if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		if err := tx.QueryRow(t.Context(),
			`SELECT COUNT(*) FROM usage_reservations WHERE user_id = $1`,
			uid.String(),
		).Scan(&reservationCount); err != nil {
			return err
		}
		return tx.QueryRow(t.Context(),
			`SELECT COUNT(*), COALESCE(SUM(cost_micros), 0) FROM usage_ledger WHERE user_id = $1`,
			uid.String(),
		).Scan(&ledgerCount, &costTotal)
	}); err != nil {
		t.Fatalf("inspect finalized usage state: %v", err)
	}
	if reservationCount != 0 || ledgerCount != 1 || costTotal != 525 {
		t.Fatalf("state after timeout retry = (reservations=%d, ledger=%d, cost=%d), want (0, 1, 525)",
			reservationCount, ledgerCount, costTotal)
	}
}

func TestMonthlyQuotaRollsOverAcrossUTCMonthBoundary(t *testing.T) {
	pool := openAppPool(t)

	endOfMarch := time.Date(2097, 3, 31, 23, 59, 59, 0, time.UTC)
	startOfApril := time.Date(2097, 4, 1, 0, 0, 0, 0, time.UTC)

	cases := []struct {
		name         string
		operation    string
		audioSeconds int32
		call         func(context.Context, *Service, uuid.UUID) error
	}{
		{
			name:         "transcribe",
			operation:    "transcribe",
			audioSeconds: 45,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.TranscribeAudio(ctx, uid, &TranscribeInput{
					AudioData:       []byte("audio"),
					ContentType:     "audio/mp4",
					DurationSeconds: 45,
				})
				return err
			},
		},
		{
			name:      "reflect_question",
			operation: "reflect_question",
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.GenerateReflectQuestion(ctx, uid, &ReflectQuestionInput{
					BookTitle: "The Culture Code",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Write first."}},
				})
				return err
			},
		},
		{
			name:      "suggest_actions",
			operation: "suggest_actions",
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.SuggestActionOptions(ctx, uid, &ActionOptionsInput{
					BookTitle: "The Culture Code",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Write first."}},
				})
				return err
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name+"_ledger_rollover", func(t *testing.T) {
			uid := seedUser(t, pool)
			var current atomic.Int64
			current.Store(endOfMarch.UnixNano())
			svc := NewService(&ServiceConfig{
				Pool:     pool,
				Provider: &stubProvider{},
				Now:      func() time.Time { return time.Unix(0, current.Load()).UTC() },
				QuotaLimits: auth.QuotaLimits{
					FreeVoiceMinutes:     1,
					FreeReflectQuestions: 1,
					FreeActionOptions:    1,
				},
				DailyAICostLimitMicros: 5_000_000,
			})

			if err := tc.call(t.Context(), svc, uid); err != nil {
				t.Fatalf("March call failed: %v", err)
			}
			if err := tc.call(t.Context(), svc, uid); !errors.Is(err, ErrQuotaExceeded) {
				t.Fatalf("second March call error = %v, want ErrQuotaExceeded", err)
			}
			current.Store(startOfApril.UnixNano())
			if err := tc.call(t.Context(), svc, uid); err != nil {
				t.Fatalf("April rollover call failed: %v", err)
			}
		})

		t.Run(tc.name+"_unexpired_reservation_rollover", func(t *testing.T) {
			uid := seedUser(t, pool)
			var current atomic.Int64
			current.Store(endOfMarch.UnixNano())
			svc := NewService(&ServiceConfig{
				Pool:     pool,
				Provider: &stubProvider{},
				Now:      func() time.Time { return time.Unix(0, current.Load()).UTC() },
				QuotaLimits: auth.QuotaLimits{
					FreeVoiceMinutes:     1,
					FreeReflectQuestions: 1,
					FreeActionOptions:    1,
				},
				DailyAICostLimitMicros: 5_000_000,
			})

			if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
				_, err := tx.Exec(t.Context(),
					`INSERT INTO usage_reservations (id, user_id, operation, audio_seconds, expires_at, created_at)
					 VALUES ($1, $2, $3, $4, $5, $6)`,
					uuid.NewV7().String(), uid.String(), tc.operation, tc.audioSeconds, endOfMarch.Add(2*time.Minute), endOfMarch,
				)
				return err
			}); err != nil {
				t.Fatalf("seed March reservation: %v", err)
			}
			if err := tc.call(t.Context(), svc, uid); !errors.Is(err, ErrQuotaExceeded) {
				t.Fatalf("March call with active reservation error = %v, want ErrQuotaExceeded", err)
			}
			current.Store(startOfApril.UnixNano())
			if err := tc.call(t.Context(), svc, uid); err != nil {
				t.Fatalf("April call with unexpired March reservation failed: %v", err)
			}
		})
	}
}

func TestRejectedGeminiOutputRecordsTokenUsageOnce(t *testing.T) {
	pool := openAppPool(t)

	isolatedDay := time.Date(2097, time.March, 15, 12, 0, 0, 0, time.UTC)

	cases := []struct {
		name         string
		operation    string
		responseText string
		wantErrPart  string
		wantCost     int64
		call         func(context.Context, *Service, uuid.UUID) error
	}{
		{
			name:         "reflect_question_malformed_json",
			operation:    "reflect_question",
			responseText: `{not valid json`,
			wantErrPart:  "decode gemini generate reflect question output",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.GenerateReflectQuestion(ctx, uid, &ReflectQuestionInput{
					BookTitle: "Book",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
				})
				return err
			},
		},
		{
			name:         "reflect_question_empty_output",
			operation:    "reflect_question",
			responseText: `{"question":"   ","related_note_refs":[],"insufficient_notes":false}`,
			wantErrPart:  "empty reflect question",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.GenerateReflectQuestion(ctx, uid, &ReflectQuestionInput{
					BookTitle: "Book",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
				})
				return err
			},
		},
		{
			name:         "suggest_actions_malformed_json",
			operation:    "suggest_actions",
			responseText: `{truncated`,
			wantErrPart:  "decode gemini suggest action options output",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.SuggestActionOptions(ctx, uid, &ActionOptionsInput{
					BookTitle: "Book",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
				})
				return err
			},
		},
		{
			name:         "suggest_actions_empty_output",
			operation:    "suggest_actions",
			responseText: `{"options":[],"insufficient_notes":false}`,
			wantErrPart:  "no valid action options",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.SuggestActionOptions(ctx, uid, &ActionOptionsInput{
					BookTitle: "Book",
					Notes:     []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
				})
				return err
			},
		},
		{
			name:         "reflect_malformed_json",
			operation:    "reflect",
			responseText: `{"what_stayed":`,
			wantErrPart:  "decode gemini generate reflection output",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.GenerateReflection(ctx, uid, &ReflectInput{
					BookTitle:  "Book",
					BookAuthor: "Author",
					Notes:      []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
				})
				return err
			},
		},
		{
			name:         "reflect_incomplete_output",
			operation:    "reflect",
			responseText: `{"what_stayed":"","where_stuck":"","aha_moments":"","personal_connections":"","suggested_actions":[],"summary_short":"","personal_connections_answer_ref":""}`,
			wantErrPart:  "incomplete reflection sections",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.GenerateReflection(ctx, uid, &ReflectInput{
					BookTitle:  "Book",
					BookAuthor: "Author",
					Notes:      []NoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
				})
				return err
			},
		},
		{
			name:         "suggest_skills_malformed_json",
			operation:    "suggest_skills",
			responseText: `{bad`,
			wantErrPart:  "decode gemini skills output",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.SuggestBookSkills(ctx, uid, &SkillsInput{
					Title:  "Book",
					Author: "Author",
				})
				return err
			},
		},
		{
			name:         "suggest_skills_empty_output",
			operation:    "suggest_skills",
			responseText: `{"skills":[]}`,
			wantErrPart:  "no valid skills",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.SuggestBookSkills(ctx, uid, &SkillsInput{
					Title:  "Book",
					Author: "Author",
				})
				return err
			},
		},
		{
			name:         "summarize_note_malformed_json",
			operation:    "summarize_note",
			responseText: `{bad`,
			wantErrPart:  "decode gemini note summary output",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.SummarizeNote(ctx, uid, &SummarizeNoteInput{
					Content: "Note.",
				})
				return err
			},
		},
		{
			name:         "transcribe_empty_output",
			operation:    "transcribe",
			responseText: `   `,
			wantErrPart:  "empty transcript",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.TranscribeAudio(ctx, uid, &TranscribeInput{
					AudioData:       []byte("audio"),
					ContentType:     "audio/mp4",
					DurationSeconds: 10,
				})
				return err
			},
		},
		{
			name:         "insight_malformed_json",
			operation:    "insight",
			responseText: `{bad`,
			wantErrPart:  "decode gemini generate insight output",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.GenerateInsight(ctx, uid, &InsightInput{
					Period:    "year",
					BooksRead: 2,
				})
				return err
			},
		},
		{
			name:         "ask_notes_malformed_json",
			operation:    "ask_notes",
			responseText: `{bad`,
			wantErrPart:  "decode gemini ask book notes output",
			wantCost:     3750,
			call: func(ctx context.Context, svc *Service, uid uuid.UUID) error {
				_, err := svc.AskBookNotes(ctx, uid, &AskBookNotesInput{
					BookTitle: "Book",
					Question:  "Why?",
					Notes:     []AskBookNoteInput{{ID: "n1", Kind: "text", Content: "Note."}},
				})
				return err
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			uid := seedUser(t, pool)
			beforeDailyCost, err := db.DailyAICostMicros(t.Context(), pool, isolatedDay)
			if err != nil {
				t.Fatalf("DailyAICostMicros before: %v", err)
			}

			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				resp := mockGeminiResponse{
					Candidates: []mockGeminiCandidate{
						{
							Content: mockGeminiContent{
								Role:  "model",
								Parts: []mockGeminiPart{{Text: tc.responseText}},
							},
						},
					},
					UsageMetadata: &mockGeminiUsageMetadata{
						PromptTokenCount:     500,
						CandidatesTokenCount: 100,
						ThoughtsTokenCount:   300,
					},
				}
				w.Header().Set("Content-Type", "application/json")
				_ = json.MarshalWrite(w, resp)
			}))
			t.Cleanup(srv.Close)

			sdkClient, err := genai.NewClient(t.Context(), &genai.ClientConfig{
				Backend:     genai.BackendVertexAI,
				Project:     "test-project",
				Location:    DefaultGeminiLocation,
				HTTPClient:  srv.Client(),
				HTTPOptions: genai.HTTPOptions{BaseURL: srv.URL},
			})
			if err != nil {
				t.Fatalf("genai.NewClient: %v", err)
			}
			svc := NewService(&ServiceConfig{
				Pool: pool,
				Provider: &GeminiClient{
					client:  sdkClient,
					aiModel: DefaultAIModel,
				},
				Now:                    func() time.Time { return isolatedDay },
				DailyAICostLimitMicros: 5_000_000,
			})

			callErr := tc.call(t.Context(), svc, uid)
			if callErr == nil || !strings.Contains(callErr.Error(), tc.wantErrPart) {
				t.Fatalf("%s error = %v, want error containing %q", tc.name, callErr, tc.wantErrPart)
			}

			var (
				rowCount int
				resCount int
				inTok    int32
				outTok   int32
				cost     int64
			)
			if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
				if err := tx.QueryRow(t.Context(),
					`SELECT COUNT(*), COALESCE(SUM(input_tokens), 0), COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0)
					 FROM usage_ledger WHERE user_id = $1 AND operation = $2`,
					uid.String(), tc.operation,
				).Scan(&rowCount, &inTok, &outTok, &cost); err != nil {
					return err
				}
				return tx.QueryRow(t.Context(),
					`SELECT COUNT(*) FROM usage_reservations WHERE user_id = $1`,
					uid.String(),
				).Scan(&resCount)
			}); err != nil {
				t.Fatalf("inspect usage tables: %v", err)
			}
			if rowCount != 1 || resCount != 0 || inTok != 500 || outTok != 400 || cost != tc.wantCost {
				t.Fatalf("usage = (ledger=%d, reservations=%d, in=%d, out=%d, cost=%d), want (1, 0, 500, 400, %d)", rowCount, resCount, inTok, outTok, cost, tc.wantCost)
			}

			afterDailyCost, err := db.DailyAICostMicros(t.Context(), pool, isolatedDay)
			if err != nil {
				t.Fatalf("DailyAICostMicros after: %v", err)
			}
			if delta := afterDailyCost - beforeDailyCost; delta != tc.wantCost {
				t.Fatalf("daily AI cost delta = %d, want %d", delta, tc.wantCost)
			}
		})
	}
}

func openAppPool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	if err := runMigrations(); err != nil {
		t.Fatalf("runMigrations: %v", err)
	}
	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	pool, err := db.Open(t.Context(), appDSN)
	if err != nil {
		t.Fatalf("open app pool: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

func seedUser(t *testing.T, pool *pgxpool.Pool) uuid.UUID {
	t.Helper()
	uid := uuid.NewV7()
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		_, err := tx.Exec(t.Context(), `INSERT INTO users (id) VALUES ($1)`, uid.String())
		return err
	}); err != nil {
		t.Fatalf("seed user: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(ctx, pool, uid, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `DELETE FROM users WHERE id = $1`, uid.String())
			return err
		})
	})
	return uid
}

func newTestSigner(t *testing.T) *auth.TokenSigner {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal ed25519 key: %v", err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	signer, err := auth.NewTokenSigner(pemBytes, "test-issuer", "test-aud", auth.DefaultAccessTTL, time.Now)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	return signer
}

func signToken(t *testing.T, signer *auth.TokenSigner, uid uuid.UUID) string {
	t.Helper()
	tok, err := signer.Issue(uid)
	if err != nil {
		t.Fatalf("Issue: %v", err)
	}
	return tok
}

func newH2CTestServer(t *testing.T, handler http.Handler) *httptest.Server {
	t.Helper()
	ts := httptest.NewUnstartedServer(handler)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)
	return ts
}

func newH2CClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetUnencryptedHTTP2(true)
	return &http.Client{
		Transport: &http.Transport{Protocols: protocols},
	}
}
