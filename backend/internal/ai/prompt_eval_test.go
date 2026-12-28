//go:build eval

package ai

import (
	"encoding/json/v2"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

type evalFixtures struct {
	BookTitle  string             `json:"book_title"`
	BookAuthor string             `json:"book_author"`
	Notes      []AskBookNoteInput `json:"notes"`
	Questions  []evalQuestion     `json:"questions"`
}

type evalQuestion struct {
	Name                 string `json:"name"`
	Question             string `json:"question"`
	WantInsufficientNote bool   `json:"want_insufficient_notes"`
}

var leakedNoteRefPattern = regexp.MustCompile(`\bN[0-9]+(?:\s*[-–]\s*N?[0-9]+)?\b`)

func defaultSyntheticEvalFixtures() evalFixtures {
	base := time.Date(2026, 12, 10, 18, 0, 0, 0, time.UTC)
	return evalFixtures{
		BookTitle:  "Harbor Signals",
		BookAuthor: "Elena Novak",
		Notes: []AskBookNoteInput{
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
				Name:     "thematic overview with sections",
				Question: "Напомни, что я сохранила, и разбей по секциям",
			},
		},
	}
}

func loadEvalFixtures(t *testing.T) evalFixtures {
	t.Helper()
	path := strings.TrimSpace(os.Getenv("EVAL_FIXTURES_FILE"))
	if path == "" {
		return defaultSyntheticEvalFixtures()
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read EVAL_FIXTURES_FILE: %v", err)
	}
	var fx evalFixtures
	if err := json.Unmarshal(data, &fx); err != nil {
		t.Fatalf("decode EVAL_FIXTURES_FILE: %v", err)
	}
	return fx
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

	fx := loadEvalFixtures(t)
	notesByID := make(map[string]string, len(fx.Notes))
	for _, n := range fx.Notes {
		notesByID[n.ID] = n.Content
	}

	t.Run("SuggestBookSkills minimal smoke", func(t *testing.T) {
		res, callErr := client.SuggestBookSkills(t.Context(), &SkillsInput{
			Title:  fx.BookTitle,
			Author: fx.BookAuthor,
		})
		if callErr != nil {
			t.Fatalf("SuggestBookSkills: %v", callErr)
		}
		if len(res.Skills) == 0 {
			t.Fatal("SuggestBookSkills returned zero skills")
		}
		t.Logf("skills=%v tokens=(in=%d out=%d cost=%d)", res.Skills, res.Usage.InputTokens, res.Usage.OutputTokens, res.Usage.CostMicros)
	})

	for _, n := range fx.Notes {
		t.Run("SummarizeNote/"+n.ID, func(t *testing.T) {
			res, callErr := client.SummarizeNote(t.Context(), &SummarizeNoteInput{
				Content:    n.Content,
				BookTitle:  fx.BookTitle,
				BookAuthor: fx.BookAuthor,
			})
			if callErr != nil {
				t.Fatalf("SummarizeNote(%s): %v", n.ID, callErr)
			}
			runeCount := utf8.RuneCountInString(res.Summary)
			t.Logf("note=%s runes=%d tokens=(in=%d out=%d cost=%d)\n%s", n.ID, runeCount, res.Usage.InputTokens, res.Usage.OutputTokens, res.Usage.CostMicros, res.Summary)
			if runeCount == 0 || runeCount > maxNoteSummaryRunes {
				t.Errorf("summary rune count = %d, want 1..%d", runeCount, maxNoteSummaryRunes)
			}
			if !strings.HasSuffix(res.Summary, ".") && !strings.HasSuffix(res.Summary, "!") && !strings.HasSuffix(res.Summary, "?") {
				t.Errorf("summary does not end with terminal punctuation: %q", res.Summary)
			}
		})
	}

	for _, q := range fx.Questions {
		t.Run("AskBookNotes/"+q.Name, func(t *testing.T) {
			res, callErr := client.AskBookNotes(t.Context(), &AskBookNotesInput{
				BookTitle:  fx.BookTitle,
				BookAuthor: fx.BookAuthor,
				Question:   q.Question,
				Notes:      fx.Notes,
			})
			if callErr != nil {
				t.Fatalf("AskBookNotes(%s): %v", q.Name, callErr)
			}
			t.Logf("question=%q insufficient=%v quotes=%d related=%v runes=%d tokens=(in=%d out=%d cost=%d)\n%s",
				q.Question,
				res.InsufficientNotes,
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
			if q.WantInsufficientNote && !res.InsufficientNotes {
				t.Errorf("insufficient_notes = false, want true")
			}
			for _, dq := range res.DirectQuotes {
				src := notesByID[dq.NoteID]
				if !quoteMatchesSourceNote(dq.Quote, src) {
					t.Errorf("direct quote not verbatim in note %s: %q", dq.NoteID, dq.Quote)
				}
				if !slices.Contains(res.RelatedNoteIDs, dq.NoteID) {
					t.Errorf("quoted note %s missing from related_note_ids %v", dq.NoteID, res.RelatedNoteIDs)
				}
			}
		})
	}
}
