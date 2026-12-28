//go:build eval

package ai

import (
	"encoding/json/v2"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"google.golang.org/genai"
)

type evalNote struct {
	ID        string    `json:"id"`
	Kind      string    `json:"kind"`
	Content   string    `json:"content"`
	CreatedAt time.Time `json:"created_at"`
}

type evalFixtures struct {
	BookTitle  string         `json:"book_title"`
	BookAuthor string         `json:"book_author"`
	Notes      []evalNote     `json:"notes"`
	Questions  []evalQuestion `json:"questions"`
}

type evalQuestion struct {
	Name                 string `json:"name"`
	Question             string `json:"question"`
	WantInsufficientNote bool   `json:"want_insufficient_notes"`
	WantSections         bool   `json:"want_sections"`
}

var leakedNoteRefPattern = regexp.MustCompile(`\bN[0-9]+(?:\s*[-–]\s*N?[0-9]+)?\b`)

func defaultSyntheticEvalFixtures() evalFixtures {
	base := time.Date(2026, 12, 10, 18, 0, 0, 0, time.UTC)
	return evalFixtures{
		BookTitle:  "Harbor Signals",
		BookAuthor: "Elena Novak",
		Notes: []evalNote{
			{
				ID:        "eval-note-1",
				Kind:      "voice",
				CreatedAt: base,
				Content:   "На стр. 42 описано правило трёх маяков: в шумном порту кораблю хватает трёх ориентиров, чтобы не сбиться с курса. Отдельно в той же главе упоминается предел в двенадцать человек для одной ночной вахты, после чего координация заметно проседает.",
			},
			{
				ID:        "eval-note-2",
				Kind:      "voice",
				CreatedAt: base.Add(30 * time.Minute),
				Content:   "Слышу ли я тихие сигналы до того, как проблема становится громкой? На стр. 58 я поймала себя на том, что задаю этот вопрос и на общих созвонах, и в разговорах один на один. Когда кто-то молчит, мне хочется сразу закрыть паузу.",
			},
			{
				ID:        "eval-note-3",
				Kind:      "voice",
				CreatedAt: base.Add(60 * time.Minute),
				Content:   "Good crews practice small resets. The passage compares a checklist to a brass compass that keeps the team steady in thick fog without replacing the captain's judgment.",
			},
		},
		Questions: []evalQuestion{
			{
				Name:     "specific lookup with page",
				Question: "Как называлось правило про ориентиры в порту и на какой странице я его отметила?",
			},
			{
				Name:     "cross-language lookup on English passage",
				Question: "Что там было про медный компас?",
			},
			{
				Name:                 "unanswerable detail",
				Question:             "Какого цвета были паруса у кораблей в примере?",
				WantInsufficientNote: true,
			},
			{
				Name:         "thematic overview with sections",
				Question:     "Напомни, что я сохранила, и разбей по секциям",
				WantSections: true,
			},
		},
	}
}

func loadEvalFixtures(t *testing.T) (evalFixtures, []AskBookNoteInput) {
	t.Helper()
	var fx evalFixtures
	path := strings.TrimSpace(os.Getenv("EVAL_FIXTURES_FILE"))
	if path == "" {
		fx = defaultSyntheticEvalFixtures()
	} else {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("read EVAL_FIXTURES_FILE: %v", err)
		}
		if err := json.Unmarshal(data, &fx, json.RejectUnknownMembers(true)); err != nil {
			t.Fatalf("decode EVAL_FIXTURES_FILE: %v", err)
		}
	}

	notes := make([]AskBookNoteInput, 0, len(fx.Notes))
	seen := make(map[string]struct{}, len(fx.Notes))
	for i, n := range fx.Notes {
		id := strings.TrimSpace(n.ID)
		content := strings.TrimSpace(n.Content)
		if id == "" || content == "" {
			t.Fatalf("fixture note[%d] must have non-empty id and content", i)
		}
		if _, dup := seen[id]; dup {
			t.Fatalf("duplicate fixture note id %q", id)
		}
		seen[id] = struct{}{}
		notes = append(notes, AskBookNoteInput{
			ID:        id,
			Kind:      n.Kind,
			Content:   content,
			CreatedAt: n.CreatedAt,
		})
	}
	return fx, notes
}

func TestLivePromptEval(t *testing.T) {
	project := strings.TrimSpace(os.Getenv("GOOGLE_CLOUD_PROJECT"))
	if project == "" {
		t.Skip("GOOGLE_CLOUD_PROJECT is not set")
	}

	client, err := NewGeminiClient(t.Context(), &GeminiConfig{
		Project:  project,
		Location: DefaultGeminiLocation,
		AIModel:  DefaultAIModel,
	})
	if err != nil {
		t.Fatalf("NewGeminiClient: %v", err)
	}

	fx, notes := loadEvalFixtures(t)
	summarySchema := &genai.Schema{
		Type: genai.TypeObject,
		Properties: map[string]*genai.Schema{
			"summary": {
				Type:        genai.TypeString,
				Description: "One compact paragraph, at most 240 characters. Preserve distinctive details and separate independent ideas into short sentences.",
			},
		},
		Required: []string{"summary"},
	}

	t.Run("SuggestBookSkills minimal smoke", func(t *testing.T) {
		res, callErr := client.SuggestBookSkills(t.Context(), &SkillsInput{
			Title:  fx.BookTitle,
			Author: fx.BookAuthor,
		})
		if callErr != nil {
			t.Fatalf("SuggestBookSkills: %v", callErr)
		}
		if len(res.Skills) < minSuggestedSkillsCount {
			t.Fatalf("SuggestBookSkills returned %d skills (%v), want at least %d", len(res.Skills), res.Skills, minSuggestedSkillsCount)
		}
		t.Logf("skills=%v tokens=(in=%d out=%d cost=%d)", res.Skills, res.Usage.InputTokens, res.Usage.OutputTokens, res.Usage.CostMicros)
	})

	for _, n := range notes {
		t.Run("SummarizeNote/"+n.ID, func(t *testing.T) {
			parsed, usage, callErr := client.generateStructuredJSON[structuredNoteSummaryJSON](
				t.Context(),
				"note summary",
				buildSummarizeNotePrompt(&SummarizeNoteInput{
					Content:    n.Content,
					BookTitle:  fx.BookTitle,
					BookAuthor: fx.BookAuthor,
				}),
				&structuredJSONConfig{
					systemInstruction: summarizeNoteSystemInstruction(),
					schema:            summarySchema,
					thinkingLevel:     genai.ThinkingLevelLow,
					maxOutputTokens:   summarizeNoteMaxOutputTokens,
				},
			)
			if callErr != nil {
				t.Fatalf("SummarizeNote(%s): %v", n.ID, callErr)
			}
			raw := trimWrappingQuotes(strings.Join(strings.Fields(parsed.Summary), " "))
			rawRunes := utf8.RuneCountInString(raw)
			t.Logf("note=%s raw_runes=%d tokens=(in=%d out=%d cost=%d)\n%s", n.ID, rawRunes, usage.InputTokens, usage.OutputTokens, usage.CostMicros, raw)
			if rawRunes == 0 || rawRunes > maxNoteSummaryRunes {
				t.Errorf("raw summary rune count = %d, want 1..%d", rawRunes, maxNoteSummaryRunes)
			}
			if strings.HasSuffix(raw, "...") || strings.HasSuffix(raw, "…") {
				t.Errorf("raw summary ends with ellipsis truncation: %q", raw)
			} else if !strings.HasSuffix(raw, ".") && !strings.HasSuffix(raw, "!") && !strings.HasSuffix(raw, "?") {
				t.Errorf("raw summary does not end with terminal punctuation: %q", raw)
			}
			if normalizeNoteSummary(parsed.Summary) == "" {
				t.Errorf("normalized summary is empty")
			}
		})
	}

	for _, q := range fx.Questions {
		t.Run("AskBookNotes/"+q.Name, func(t *testing.T) {
			prompt, refToNote := buildAskBookNotesPrompt(&AskBookNotesInput{
				BookTitle:  fx.BookTitle,
				BookAuthor: fx.BookAuthor,
				Question:   q.Question,
				Notes:      notes,
			})
			parsed, usage, callErr := client.generateStructuredJSON[structuredAskNotesJSON](
				t.Context(),
				"ask book notes",
				prompt,
				&structuredJSONConfig{
					systemInstruction: askBookNotesSystemInstruction(),
					schema:            askBookNotesResponseSchema(),
					thinkingLevel:     genai.ThinkingLevelMedium,
					maxOutputTokens:   mediumAIMaxOutputTokens,
				},
			)
			if callErr != nil {
				t.Fatalf("AskBookNotes(%s): %v", q.Name, callErr)
			}
			res, normErr := normalizeAskBookNotesResult(&parsed, refToNote, usage)
			if normErr != nil {
				t.Fatalf("normalizeAskBookNotesResult(%s): %v", q.Name, normErr)
			}
			t.Logf("question=%q insufficient=%v raw_quotes=%d kept_quotes=%d related=%v runes=%d tokens=(in=%d out=%d cost=%d)\n%s",
				q.Question,
				res.InsufficientNotes,
				len(parsed.DirectQuotes),
				len(res.DirectQuotes),
				res.RelatedNoteIDs,
				utf8.RuneCountInString(res.Answer),
				res.Usage.InputTokens,
				res.Usage.OutputTokens,
				res.Usage.CostMicros,
				res.Answer,
			)
			if strings.Contains(res.Answer, `\n`) {
				t.Errorf("answer contains literal backslash-n: %q", res.Answer)
			}
			if leaked := leakedNoteRefPattern.FindString(res.Answer); leaked != "" {
				t.Errorf("answer leaked internal note ref %q", leaked)
			}
			if res.InsufficientNotes != q.WantInsufficientNote {
				t.Errorf("insufficient_notes = %v, want %v", res.InsufficientNotes, q.WantInsufficientNote)
			}
			if !q.WantInsufficientNote && len(res.RelatedNoteIDs) == 0 {
				t.Errorf("related_note_ids is empty for answerable question")
			}
			if q.WantSections && !strings.Contains(res.Answer, "\n\n") {
				t.Errorf("overview answer missing blank line section breaks: %q", res.Answer)
			}
			for _, rawQuote := range parsed.DirectQuotes {
				note, ok := refToNote[strings.TrimSpace(rawQuote.NoteRef)]
				if !ok {
					t.Errorf("raw quote references unknown note_ref %q: %q", rawQuote.NoteRef, rawQuote.Quote)
					continue
				}
				cleanQuote := truncateRunes(trimWrappingQuotes(strings.TrimSpace(rawQuote.Quote)), maxDirectQuoteRunes)
				normQuote := normalizeForQuoteMatch(cleanQuote)
				if normQuote == "" || !strings.Contains(normalizeForQuoteMatch(note.Content), normQuote) {
					t.Errorf("raw quote from %s is not verbatim in note %s: %q", rawQuote.NoteRef, note.ID, cleanQuote)
				}
			}
		})
	}
}
