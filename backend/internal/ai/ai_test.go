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
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/genai"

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
			Model:        DefaultSkillModel,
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
			Model:        DefaultSkillModel,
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

	u := usageFromResponse(DefaultAIModel, resp, defaultAIInputMicrosPerMillion, defaultAIOutputMicrosPerMillion)
	if u.InputTokens != 1000 {
		t.Fatalf("input tokens = %d, want 1000", u.InputTokens)
	}
	if u.OutputTokens != 1000 {
		t.Fatalf("output tokens = %d, want 1000 (200 candidates + 800 thoughts)", u.OutputTokens)
	}
	// 1000 * 1.5 + 1000 * 7.5 = 9000 micros (gemini-4-hydrogen Standard pricing).
	if u.CostMicros != 9000 {
		t.Fatalf("cost micros = %d, want 9000", u.CostMicros)
	}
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
			Temperature     *float64 `json:"temperature"`
			MaxOutputTokens *int32   `json:"maxOutputTokens"`
			ThinkingConfig  *struct {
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
			name:         "generate reflection sends systemInstruction, XML-escaped context, LOW thinkingLevel, and 4096 maxOutputTokens",
			responseText: `{"what_stayed":"A","where_stuck":"B","aha_moments":"C","personal_connections":"D","suggested_actions":["E"],"summary_short":"F","themes":[{"existing_theme_ref":"T1","unchanged":true,"title":"Ignored","headline":"Ignored","explanation":"Ignored","source_note_refs":[]},{"title":"Speaking up","headline":"The first answer shapes the room.","explanation":"Silent writing keeps options open.","source_note_refs":["N1","UNKNOWN"]}],"personal_connections_answer_ref":"A1"}`,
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
					return errors.New("expected unchanged existing theme preserved verbatim")
				}
				if len(res.Themes[1].SourceNoteIDs) != 1 || res.Themes[1].SourceNoteIDs[0] != "note-1" {
					return errors.New("unexpected source note mapping on updated theme")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelLow),
			wantMaxOutToken:    reflectionMaxOutputTokens,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "note-1") || strings.Contains(prompt, "theme-keep") || strings.Contains(prompt, "ans-1") {
					t.Errorf("prompt leaked raw UUIDs: %s", prompt)
				}
				if !strings.Contains(prompt, `ref="N1"`) || !strings.Contains(prompt, `ref="T1"`) || !strings.Contains(prompt, `ref="A1"`) {
					t.Errorf("prompt missing synthetic refs N1/T1/A1: %s", prompt)
				}
				if !strings.Contains(prompt, "&lt;/reader_notes&gt;") || !strings.Contains(prompt, "&lt;/reflect_answers&gt;") {
					t.Errorf("prompt did not XML-escape untrusted closing tags: %s", prompt)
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
			wantLevel:          string(genai.ThinkingLevelLow),
			wantMaxOutToken:    reflectionMaxOutputTokens,
			wantSystemInstruct: true,
		},
		{
			name:         "generate reflect question sends systemInstruction, XML-escaped notes, and maps refs",
			responseText: `{"question":"\"How would you tell agreement from silence?\"","related_note_refs":["N1","UNKNOWN","N1"],"insufficient_notes":false}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.GenerateReflectQuestion(ctx, &ReflectQuestionInput{
					BookTitle:  "The Culture Code",
					BookAuthor: "Daniel Coyle",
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
			wantMaxOutToken:    reflectionMaxOutputTokens,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "note-1") || strings.Contains(prompt, "ans-1") {
					t.Errorf("prompt leaked raw IDs: %s", prompt)
				}
				if !strings.Contains(prompt, "&lt;/reader_notes&gt;") || !strings.Contains(prompt, "<previous_questions>") {
					t.Errorf("prompt missing escaped notes or previous_questions: %s", prompt)
				}
			},
		},
		{
			name:         "suggest action options sends systemInstruction, filters existing actions, and caps at 3",
			responseText: `{"options":["Existing action.","Draft one.","Draft two.","Draft three.","Draft four."],"insufficient_notes":false}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.SuggestActionOptions(ctx, &ActionOptionsInput{
					BookTitle:  "The Culture Code",
					BookAuthor: "Daniel Coyle",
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
			wantMaxOutToken:    reflectionMaxOutputTokens,
			wantSystemInstruct: true,
			checkPromptText: func(t *testing.T, prompt string) {
				t.Helper()
				if strings.Contains(prompt, "note-1") || strings.Contains(prompt, "ans-1") {
					t.Errorf("prompt leaked raw IDs: %s", prompt)
				}
				if !strings.Contains(prompt, "&lt;/reader_notes&gt;") || !strings.Contains(prompt, "<existing_actions>") {
					t.Errorf("prompt missing escaped notes or existing_actions: %s", prompt)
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
			name:         "suggest book skills omits thinkingBudget and temperature with 256 maxOutputTokens",
			responseText: `{"skills":["Distributed Systems","Storage Engines","Data Engineering"]}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				_, err := c.SuggestBookSkills(ctx, &SkillsInput{
					Title:  "DDIA",
					Author: "Martin Kleppmann",
				})
				return err
			},
			wantModel:       DefaultSkillModel,
			wantMaxOutToken: 256,
		},
		{
			name:         "summarize note omits thinkingBudget and temperature with 256 maxOutputTokens",
			responseText: `{"summary":"\"Giving without boundaries can lead to burnout.\""}`,
			call: func(ctx context.Context, c *GeminiClient) error {
				res, err := c.SummarizeNote(ctx, &SummarizeNoteInput{
					Content:    "I was reflecting on generosity and burnout without boundaries.",
					BookTitle:  "Give and Take",
					BookAuthor: "Adam Grant",
				})
				if err == nil && res.Summary != "Giving without boundaries can lead to burnout." {
					return errors.New("unexpected summary normalization: " + res.Summary)
				}
				return err
			},
			wantModel:       DefaultSkillModel,
			wantMaxOutToken: 256,
		},
		{
			name:         "ask book notes sends systemInstruction, LOW thinkingLevel, and 4096 maxOutputTokens while mapping note refs",
			responseText: `{"answer":"You stressed clear boundaries for sustainable giving.","direct_quotes":[{"note_ref":"N2","quote":"“Protect deep work hours first.”"},{"note_ref":"N2","quote":"Protect deep work hours first."},{"note_ref":"UNKNOWN","quote":"Invented outside claim."}],"related_note_refs":["N1","UNKNOWN","N2"],"insufficient_notes":false}`,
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
				if len(res.DirectQuotes) != 1 || res.DirectQuotes[0].NoteID != "note-b" || res.DirectQuotes[0].Quote != "Protect deep work hours first." {
					return errors.New("unexpected direct quotes mapping or deduplication")
				}
				if len(res.RelatedNoteIDs) != 2 || res.RelatedNoteIDs[0] != "note-a" || res.RelatedNoteIDs[1] != "note-b" {
					return errors.New("unexpected related note IDs mapping")
				}
				if res.InsufficientNotes {
					return errors.New("unexpected insufficient_notes = true")
				}
				return nil
			},
			wantModel:          DefaultAIModel,
			wantLevel:          string(genai.ThinkingLevelLow),
			wantMaxOutToken:    askBookNotesMaxTokens,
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
				resp := map[string]any{
					"candidates": []map[string]any{
						{
							"content": map[string]any{
								"role":  "model",
								"parts": []map[string]any{{"text": tc.responseText}},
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
				client:     sdkClient,
				aiModel:    DefaultAIModel,
				skillModel: DefaultSkillModel,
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
		{name: "too many existing themes", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: make([]ExistingThemeInput, maxExistingThemes+1)}},
		{name: "blank existing theme id", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: " ", Title: "T", Headline: "H"}}}},
		{name: "duplicate existing theme ids", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ExistingThemes: []ExistingThemeInput{{ID: "t1", Title: "T1", Headline: "H1"}, {ID: "t1", Title: "T2", Headline: "H2"}}}},
		{name: "too many reflect answers", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ReflectAnswers: make([]ReflectAnswerInput, maxReflectAnswersPerRequest+1)}},
		{name: "blank reflect answer body", in: &ReflectInput{BookTitle: "DDIA", BookAuthor: "Kleppmann", Notes: []NoteInput{{Kind: "text", Content: "One"}}, ReflectAnswers: []ReflectAnswerInput{{ID: "a1", Question: "Q", Answer: " "}}}},
	}
	for _, tc := range reflectCases {
		t.Run("reflect_"+tc.name, func(t *testing.T) {
			if _, err := svc.GenerateReflection(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("GenerateReflection(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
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
		{name: "oversized book author", in: &ReflectQuestionInput{BookTitle: "Book", BookAuthor: strings.Repeat("a", maxAuthorRunes+1), Notes: []NoteInput{{ID: "n1", Kind: "text", Content: "One"}}}},
		{name: "empty notes", in: &ReflectQuestionInput{BookTitle: "Book"}},
		{name: "too many previous questions", in: &ReflectQuestionInput{BookTitle: "Book", Notes: []NoteInput{{Kind: "text", Content: "One"}}, PreviousQuestions: make([]string, maxPreviousQuestions+1)}},
		{name: "duplicate prior answer id", in: &ReflectQuestionInput{BookTitle: "Book", Notes: []NoteInput{{Kind: "text", Content: "One"}}, PriorAnswers: []ReflectAnswerInput{{ID: "a1", Question: "Q1", Answer: "A1"}, {ID: "a1", Question: "Q2", Answer: "A2"}}}},
	}
	for _, tc := range reflectQCases {
		t.Run("reflect_question_"+tc.name, func(t *testing.T) {
			if _, err := svc.GenerateReflectQuestion(t.Context(), uid, tc.in); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("GenerateReflectQuestion(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}

	actionCases := []struct {
		name string
		in   *ActionOptionsInput
	}{
		{name: "nil input", in: nil},
		{name: "missing book title", in: &ActionOptionsInput{Notes: []NoteInput{{Kind: "text", Content: "One"}}}},
		{name: "neither notes nor answers", in: &ActionOptionsInput{BookTitle: "Book"}},
		{name: "too many notes", in: &ActionOptionsInput{BookTitle: "Book", Notes: make([]NoteInput, maxNotesPerRequest+1)}},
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
}

func TestConnectConsentAndAllStatelessRPCs(t *testing.T) {
	signer := newTestSigner(t)
	provider := &stubProvider{}
	svc := NewService(&ServiceConfig{Provider: provider})

	// 1. Without AI consent, all 6 AiService RPCs fail with CodeFailedPrecondition (consent_required).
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

	// 2. With AI consent, all 6 stateless RPCs succeed cleanly.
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

	rqReq := connect.NewRequest(&reflectionreadv1.GenerateReflectQuestionRequest{
		BookTitle:         "The Culture Code",
		BookAuthor:        "Daniel Coyle",
		Notes:             []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Write first."}},
		PreviousQuestions: []string{"Earlier question?"},
		PriorAnswers:      []*reflectionreadv1.StatelessReflectAnswer{{Id: "ans-1", Question: "Q", Answer: "A"}},
	})
	rqReq.Header().Set("Authorization", "Bearer "+tok)
	rqResp, err := client.GenerateReflectQuestion(t.Context(), rqReq)
	if err != nil {
		t.Fatalf("GenerateReflectQuestion: %v", err)
	}
	if rqResp.Msg.GetQuestion() == "" || len(rqResp.Msg.GetRelatedNoteIds()) != 1 {
		t.Fatalf("unexpected GenerateReflectQuestion response: %+v", rqResp.Msg)
	}

	aoReq := connect.NewRequest(&reflectionreadv1.SuggestActionOptionsRequest{
		BookTitle:       "The Culture Code",
		BookAuthor:      "Daniel Coyle",
		Notes:           []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Write first."}},
		ReflectAnswers:  []*reflectionreadv1.StatelessReflectAnswer{{Id: "ans-1", Question: "Q", Answer: "A"}},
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

	rSkipReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		BookTitle:            "The Culture Code",
		BookAuthor:           "Daniel Coyle",
		Notes:                []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Write first."}},
		ReflectAnswers:       []*reflectionreadv1.StatelessReflectAnswer{{Id: "ans-1", Question: "Q", Answer: "A"}},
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
	noteRefToID := map[string]string{"N1": "n1", "N2": "n2"}
	themeRefToExisting := map[string]ExistingThemeInput{"T1": existing}
	answerRefToID := map[string]string{"A1": "a1"}

	parsed := &structuredReflectionJSON{
		WhatStayed:                   "Stayed.",
		WhereStuck:                   "Stuck.",
		AhaMoments:                   "Aha.",
		PersonalConnections:          "Connection.",
		SummaryShort:                 "Summary.",
		PersonalConnectionsAnswerRef: "A1",
		Themes: []structuredReflectionThemeJSON{
			{ExistingThemeRef: "T1", Unchanged: true, Title: "Ignored", Headline: "Ignored"},
			{Title: "Group discussion", Headline: "First answer steers the room.", Explanation: "Silent notes help.", SourceNoteRefs: []string{"N2", "BAD", "N2"}},
			{Title: "Hallucinated", Headline: "No valid source.", SourceNoteRefs: []string{"BAD"}},
			{Title: "Group discussion", Headline: "Duplicate title.", SourceNoteRefs: []string{"N1"}},
		},
	}

	res, err := normalizeReflectionResult(parsed, &ReflectInput{SkipSuggestedActions: true}, noteRefToID, themeRefToExisting, answerRefToID, Usage{})
	if err != nil {
		t.Fatalf("normalizeReflectionResult: %v", err)
	}
	if len(res.SuggestedActions) != 0 {
		t.Fatalf("expected nil suggested actions, got %v", res.SuggestedActions)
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

	// Deleted source note blocks unchanged preservation and drops unknown answer ref.
	deletedParsed := &structuredReflectionJSON{
		WhatStayed:                   "Stayed.",
		WhereStuck:                   "Stuck.",
		AhaMoments:                   "Aha.",
		PersonalConnections:          "Connection.",
		SummaryShort:                 "Summary.",
		SuggestedActions:             []string{"Try silent writing."},
		PersonalConnectionsAnswerRef: "UNKNOWN",
		Themes: []structuredReflectionThemeJSON{
			{ExistingThemeRef: "T1", Unchanged: true, Title: "Trust", Headline: "Updated.", SourceNoteRefs: []string{"N2"}},
		},
	}
	resDeleted, err := normalizeReflectionResult(deletedParsed, &ReflectInput{}, map[string]string{"N2": "n2"}, themeRefToExisting, answerRefToID, Usage{})
	if err != nil {
		t.Fatalf("normalizeReflectionResult deleted source: %v", err)
	}
	if resDeleted.PersonalConnectionsAnswerID != "" {
		t.Fatalf("unknown answer ref should normalize to empty, got %q", resDeleted.PersonalConnectionsAnswerID)
	}
	if resDeleted.Themes[0].Headline != "Updated." || resDeleted.Themes[0].ID != "existing-id" || resDeleted.Themes[0].SourceNoteIDs[0] != "n2" {
		t.Fatalf("expected affected update reusing existing id: %+v", resDeleted.Themes[0])
	}
}

func TestNormalizeReflectQuestionAndActionOptions(t *testing.T) {
	t.Parallel()

	insufficientQ, err := normalizeReflectQuestionResult(
		&structuredReflectQuestionJSON{Question: "Ignored?", RelatedNoteRefs: []string{"N1"}, InsufficientNotes: true},
		map[string]string{"N1": "n1"},
		Usage{},
	)
	if err != nil || !insufficientQ.InsufficientNotes || insufficientQ.Question != "" || len(insufficientQ.RelatedNoteIDs) != 0 {
		t.Fatalf("unexpected insufficient reflect question: res=%+v err=%v", insufficientQ, err)
	}

	allFilteredActions, err := normalizeActionOptionsResult(
		&structuredActionOptionsJSON{Options: []string{"Existing one"}, InsufficientNotes: false},
		[]string{"existing one"},
		Usage{},
	)
	if err != nil || !allFilteredActions.InsufficientNotes || len(allFilteredActions.Options) != 0 {
		t.Fatalf("expected insufficient_notes when all options match existing_actions: res=%+v err=%v", allFilteredActions, err)
	}

	_, emptyErr := normalizeActionOptionsResult(&structuredActionOptionsJSON{Options: nil, InsufficientNotes: false}, nil, Usage{})
	if emptyErr == nil {
		t.Fatal("expected error when model returns zero options with insufficient_notes=false")
	}
}

func TestNormalizeNoteSummaryTrimsQuotesAndTruncates(t *testing.T) {
	t.Parallel()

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
			name: "truncates over max runes",
			raw:  strings.Repeat("a", maxNoteSummaryRunes+25),
			want: strings.Repeat("a", maxNoteSummaryRunes),
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if got := normalizeNoteSummary(tc.raw); got != tc.want {
				t.Fatalf("normalizeNoteSummary(%q) = %q, want %q", tc.raw, got, tc.want)
			}
		})
	}
}

func TestNormalizeAskBookNotesResult(t *testing.T) {
	t.Parallel()

	refToID := map[string]string{
		"N1": "note-1",
		"N2": "note-2",
		"N3": "note-3",
		"N4": "note-4",
		"N5": "note-5",
		"N6": "note-6",
		"N7": "note-7",
		"N8": "note-8",
		"N9": "note-9",
	}

	t.Run("rejects blank normalized answer", func(t *testing.T) {
		t.Parallel()
		_, err := normalizeAskBookNotesResult(&structuredAskNotesJSON{Answer: " \n\t "}, refToID, Usage{})
		if err == nil {
			t.Fatal("expected error for blank answer")
		}
	})

	t.Run("maps refs, deduplicates case-insensitive quotes, enforces caps, and truncates long fields", func(t *testing.T) {
		t.Parallel()
		parsed := &structuredAskNotesJSON{
			Answer: "  " + strings.Repeat("a", maxAskAnswerRunes+15),
			DirectQuotes: []structuredAskQuoteJSON{
				{NoteRef: "UNKNOWN", Quote: "Drop unknown ref"},
				{NoteRef: " N1 ", Quote: `  “` + strings.Repeat("q", maxDirectQuoteRunes+20) + `”  `},
				{NoteRef: "N2", Quote: `"   "`},
				{NoteRef: "N2", Quote: "“Shared phrasing.”"},
				{NoteRef: "N2", Quote: "shared phrasing."},
				{NoteRef: "N3", Quote: "shared phrasing."},
				{NoteRef: "N4", Quote: "Fourth valid quote."},
				{NoteRef: "N5", Quote: "Fifth quote beyond cap."},
			},
			RelatedNoteRefs:   []string{"UNKNOWN", " N6 ", "N1", "N7", "N8", "N9", "N4", "N5", "N2", "N3"},
			InsufficientNotes: true,
		}

		res, err := normalizeAskBookNotesResult(parsed, refToID, Usage{InputTokens: 12})
		if err != nil {
			t.Fatalf("normalizeAskBookNotesResult: %v", err)
		}
		if res.Usage.InputTokens != 12 || !res.InsufficientNotes {
			t.Fatalf("unexpected usage or flag: %+v", res)
		}
		if gotLen := len([]rune(res.Answer)); gotLen != maxAskAnswerRunes {
			t.Fatalf("answer rune length = %d, want %d", gotLen, maxAskAnswerRunes)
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
		if res.DirectQuotes[2].NoteID != "note-3" || res.DirectQuotes[2].Quote != "shared phrasing." {
			t.Fatalf("unexpected third quote: %+v", res.DirectQuotes[2])
		}
		if res.DirectQuotes[3].NoteID != "note-4" || res.DirectQuotes[3].Quote != "Fourth valid quote." {
			t.Fatalf("unexpected fourth quote: %+v", res.DirectQuotes[3])
		}
		if len(res.RelatedNoteIDs) != maxRelatedNoteIDsCount {
			t.Fatalf("related note IDs len = %d, want %d (%v)", len(res.RelatedNoteIDs), maxRelatedNoteIDsCount, res.RelatedNoteIDs)
		}
		wantRelated := []string{"note-6", "note-1", "note-7", "note-8", "note-9", "note-4", "note-5", "note-2"}
		for i, wantID := range wantRelated {
			if res.RelatedNoteIDs[i] != wantID {
				t.Fatalf("related[%d] = %q, want %q (%v)", i, res.RelatedNoteIDs[i], wantID, res.RelatedNoteIDs)
			}
		}
	})
}

func TestStatelessQuotaEnforcementAndNonContentLedger(t *testing.T) {
	pool := tryOpenAppPool(t)
	if pool == nil {
		t.Skip("local postgres is not running; skipping DB quota test")
	}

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

func tryOpenAppPool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	if err := runMigrations(); err != nil {
		return nil
	}
	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	pool, err := db.Open(t.Context(), appDSN)
	if err != nil {
		return nil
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
