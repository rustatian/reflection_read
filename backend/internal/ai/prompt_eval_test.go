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

var (
	leakedNoteRefPattern       = regexp.MustCompile(`\bN[0-9]+(?:\s*[-–]\s*N?[0-9]+)?\b`)
	leakedReflectionRefPattern = regexp.MustCompile(`\b[NTA][0-9]+(?:\s*[-–]\s*[NTA]?[0-9]+)?\b`)
	markdownLinkPattern        = regexp.MustCompile(`\[[^\]]+\]\([^)]+\)`)
	markdownLineLeadPattern    = regexp.MustCompile(`^(?:#{1,6}|[-*+]|\d+\.|>)\s+`)
)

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
			parsed, usage, callErr := client.summarizeNoteRaw(t.Context(), &SummarizeNoteInput{
				Content:    n.Content,
				BookTitle:  fx.BookTitle,
				BookAuthor: fx.BookAuthor,
			})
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
			parsed, refToNote, usage, callErr := client.askBookNotesRaw(t.Context(), &AskBookNotesInput{
				BookTitle:  fx.BookTitle,
				BookAuthor: fx.BookAuthor,
				Question:   q.Question,
				Notes:      notes,
			})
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
				normQuote := normalizeComparableText(cleanQuote)
				if normQuote == "" || !strings.Contains(normalizeComparableText(note.Content), normQuote) {
					t.Errorf("raw quote from %s is not verbatim in note %s: %q", rawQuote.NoteRef, note.ID, cleanQuote)
				}
			}
		})
	}

	reflectNotes := toReflectionNotes(notes)

	t.Run("GenerateReflection/fresh_book_themes", func(t *testing.T) {
		in := &ReflectInput{
			BookTitle:            fx.BookTitle,
			BookAuthor:           fx.BookAuthor,
			Notes:                reflectNotes,
			SkipSuggestedActions: true,
		}
		parsed, p, usage, callErr := client.generateReflectionRaw(t.Context(), in)
		if callErr != nil {
			t.Fatalf("GenerateReflection(fresh_book_themes): %v", callErr)
		}
		res, normErr := normalizeReflectionResult(&parsed, in, &p, usage)
		if normErr != nil {
			t.Fatalf("normalizeReflectionResult(fresh_book_themes): %v", normErr)
		}
		checkReflectionEvalResult(t, &parsed, &p, res)
	})

	if len(reflectNotes) >= 2 {
		t.Run("GenerateReflection/recompute_after_note_deleted", func(t *testing.T) {
			deletedID := reflectNotes[1].ID
			remainingNotes := slices.Delete(slices.Clone(reflectNotes), 1, 2)
			in := &ReflectInput{
				BookTitle:  fx.BookTitle,
				BookAuthor: fx.BookAuthor,
				Notes:      remainingNotes,
				ExistingThemes: []ExistingThemeInput{
					{
						ID:            "eval-theme-1",
						Title:         "Signals and limits",
						Headline:      "Initial link between first two notes.",
						Explanation:   "Connected two notes before deletion.",
						SourceNoteIDs: []string{reflectNotes[0].ID, deletedID},
						Affected:      false,
					},
				},
				SkipSuggestedActions: true,
			}
			parsed, p, usage, callErr := client.generateReflectionRaw(t.Context(), in)
			if callErr != nil {
				t.Fatalf("GenerateReflection(recompute_after_note_deleted): %v", callErr)
			}
			if len(p.preserved) != 0 {
				t.Fatalf("expected stale existing theme not preserved, got %+v", p.preserved)
			}
			res, normErr := normalizeReflectionResult(&parsed, in, &p, usage)
			if normErr != nil {
				t.Fatalf("normalizeReflectionResult(recompute_after_note_deleted): %v", normErr)
			}
			checkReflectionEvalResult(t, &parsed, &p, res)
		})
	}

	t.Run("GenerateReflectQuestion/specific_and_non_repeating", func(t *testing.T) {
		in1 := &ReflectQuestionInput{
			BookTitle:  fx.BookTitle,
			BookAuthor: fx.BookAuthor,
			Notes:      reflectNotes,
		}
		parsed1, noteRefToID1, usage1, callErr := client.generateReflectQuestionRaw(t.Context(), in1)
		if callErr != nil {
			t.Fatalf("GenerateReflectQuestion(first): %v", callErr)
		}
		res1, normErr := normalizeReflectQuestionResult(&parsed1, in1, noteRefToID1, usage1)
		if normErr != nil {
			t.Fatalf("normalizeReflectQuestionResult(first): %v", normErr)
		}
		if res1.InsufficientNotes {
			t.Fatalf("first reflect question returned insufficient_notes=true")
		}
		checkReflectQuestionEvalResult(t, "first", &parsed1, noteRefToID1, res1)

		in2 := &ReflectQuestionInput{
			BookTitle:         fx.BookTitle,
			BookAuthor:        fx.BookAuthor,
			Notes:             reflectNotes,
			PreviousQuestions: []string{res1.Question},
		}
		parsed2, noteRefToID2, usage2, callErr := client.generateReflectQuestionRaw(t.Context(), in2)
		if callErr != nil {
			t.Fatalf("GenerateReflectQuestion(second): %v", callErr)
		}
		if parsed2.InsufficientNotes {
			if strings.TrimSpace(os.Getenv("EVAL_FIXTURES_FILE")) == "" {
				t.Fatalf("second reflect question on synthetic fixture returned insufficient_notes=true")
			}
			t.Logf("second question returned insufficient_notes=true tokens=(in=%d out=%d cost=%d)", usage2.InputTokens, usage2.OutputTokens, usage2.CostMicros)
			return
		}
		res2, normErr := normalizeReflectQuestionResult(&parsed2, in2, noteRefToID2, usage2)
		if normErr != nil {
			t.Fatalf("normalizeReflectQuestionResult(second): %v", normErr)
		}
		if res2.InsufficientNotes {
			t.Fatalf("second reflect question repeated first question: %q", parsed2.Question)
		}
		checkReflectQuestionEvalResult(t, "second", &parsed2, noteRefToID2, res2)
	})
}

func toReflectionNotes(notes []AskBookNoteInput) []NoteInput {
	out := make([]NoteInput, len(notes))
	for i, n := range notes {
		out[i] = NoteInput(n)
	}
	return out
}

func containsMarkdownSyntax(s string) bool {
	if strings.Contains(s, "**") || strings.Contains(s, "__") || strings.Contains(s, "`") || markdownLinkPattern.MatchString(s) {
		return true
	}
	for line := range strings.SplitSeq(s, "\n") {
		if markdownLineLeadPattern.MatchString(strings.TrimSpace(line)) {
			return true
		}
	}
	return false
}

func checkReflectionEvalResult(t *testing.T, parsed *structuredReflectionJSON, p *reflectionPromptData, res *ReflectResult) {
	t.Helper()
	t.Logf("themes=%d tokens=(in=%d out=%d cost=%d)", len(res.Themes), res.Usage.InputTokens, res.Usage.OutputTokens, res.Usage.CostMicros)
	for i, th := range res.Themes {
		t.Logf("theme[%d] id=%s title=%q sources=%v\n  headline: %s\n  explanation: %s", i, th.ID, th.Title, th.SourceNoteIDs, th.Headline, th.Explanation)
	}
	if len(res.Themes) == 0 || len(res.Themes) > maxReflectionThemes {
		t.Errorf("themes count = %d, want 1..%d", len(res.Themes), maxReflectionThemes)
	}
	if len(parsed.SuggestedActions) != 0 {
		t.Errorf("raw suggested_actions = %v, want empty when skipped", parsed.SuggestedActions)
	}
	for i, raw := range parsed.Themes {
		if ref := strings.TrimSpace(raw.ExistingThemeRef); ref != "" {
			if _, ok := p.themeRefToExisting[ref]; !ok {
				t.Errorf("raw theme[%d] references unknown existing_theme_ref %q", i, ref)
			}
		}
		title := strings.TrimSpace(raw.Title)
		headline := strings.TrimSpace(raw.Headline)
		explanation := strings.TrimSpace(raw.Explanation)
		if n := utf8.RuneCountInString(title); n == 0 || n > maxThemeTitleRunes {
			t.Errorf("raw theme[%d] title runes = %d, want 1..%d (%q)", i, n, maxThemeTitleRunes, title)
		}
		if n := utf8.RuneCountInString(headline); n == 0 || n > maxThemeHeadlineRunes {
			t.Errorf("raw theme[%d] headline runes = %d, want 1..%d (%q)", i, n, maxThemeHeadlineRunes, headline)
		}
		if n := utf8.RuneCountInString(explanation); n > maxThemeExplanationRunes {
			t.Errorf("raw theme[%d] explanation runes = %d, want 0..%d", i, n, maxThemeExplanationRunes)
		}
		for _, ref := range raw.SourceNoteRefs {
			if _, ok := p.noteRefToID[strings.TrimSpace(ref)]; !ok {
				t.Errorf("raw theme[%d] references unknown source_note_ref %q", i, ref)
			}
		}
	}
	fields := []struct {
		name string
		val  string
	}{
		{"what_stayed", res.WhatStayed},
		{"where_stuck", res.WhereStuck},
		{"aha_moments", res.AhaMoments},
		{"personal_connections", res.PersonalConnections},
		{"summary_short", res.SummaryShort},
	}
	for _, f := range fields {
		if leaked := leakedReflectionRefPattern.FindString(f.val); leaked != "" {
			t.Errorf("reflection %s leaked internal ref %q", f.name, leaked)
		}
		if containsMarkdownSyntax(f.val) {
			t.Errorf("reflection %s contains Markdown syntax: %q", f.name, f.val)
		}
	}
	for i, th := range res.Themes {
		for _, val := range []string{th.Title, th.Headline, th.Explanation} {
			if leaked := leakedReflectionRefPattern.FindString(val); leaked != "" {
				t.Errorf("theme[%d] leaked internal ref %q", i, leaked)
			}
			if containsMarkdownSyntax(val) {
				t.Errorf("theme[%d] contains Markdown syntax: %q", i, val)
			}
		}
	}
}

func checkReflectQuestionEvalResult(t *testing.T, label string, parsed *structuredReflectQuestionJSON, noteRefToID map[string]string, res *ReflectQuestionResult) {
	t.Helper()
	raw := trimWrappingQuotes(strings.TrimSpace(parsed.Question))
	rawRunes := utf8.RuneCountInString(raw)
	t.Logf("%s question runes=%d related=%v tokens=(in=%d out=%d cost=%d)\n%s",
		label, rawRunes, res.RelatedNoteIDs, res.Usage.InputTokens, res.Usage.OutputTokens, res.Usage.CostMicros, raw)
	if rawRunes == 0 || rawRunes > maxReflectQuestionRunes {
		t.Errorf("%s raw question rune count = %d, want 1..%d", label, rawRunes, maxReflectQuestionRunes)
	}
	if len(res.RelatedNoteIDs) == 0 {
		t.Errorf("%s related_note_ids is empty", label)
	}
	for _, ref := range parsed.RelatedNoteRefs {
		if _, ok := noteRefToID[strings.TrimSpace(ref)]; !ok {
			t.Errorf("%s raw related_note_ref %q does not exist", label, ref)
		}
	}
	if leaked := leakedNoteRefPattern.FindString(res.Question); leaked != "" {
		t.Errorf("%s question leaked internal note ref %q", label, leaked)
	}
	if containsMarkdownSyntax(res.Question) {
		t.Errorf("%s question contains Markdown syntax: %q", label, res.Question)
	}
}
