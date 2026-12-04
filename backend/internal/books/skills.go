package books

import (
	"cmp"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"unicode/utf8"

	"google.golang.org/genai"
)

const (
	// DefaultSkillModel is the Gemini model used for globally cached catalog skill suggestions.
	DefaultSkillModel = "gemini-3.5-flash-lite"
	// DefaultGeminiLocation routes Vertex AI Gemini requests through Google Cloud's EU multi-region endpoint.
	DefaultGeminiLocation = "eu"

	minSuggestedSkills   = 3
	maxSuggestedSkills   = 4
	maxSuggestedSkillLen = 60
)

// SkillSuggestInput holds book metadata used to generate clean skill tags.
type SkillSuggestInput struct {
	Title    string
	Author   string
	Subjects []string
}

// SkillSuggestResult holds normalized skill tags and token accounting from the model.
type SkillSuggestResult struct {
	Skills       []string
	Model        string
	InputTokens  int32
	OutputTokens int32
}

// SkillSuggester generates skill tag suggestions for a book.
type SkillSuggester interface {
	SuggestSkills(ctx context.Context, input *SkillSuggestInput) (*SkillSuggestResult, error)
}

// GeminiSkillConfig configures the Vertex AI Gemini skill suggester.
type GeminiSkillConfig struct {
	Project    string
	Location   string
	Model      string
	BaseURL    string
	HTTPClient *http.Client
}

// GeminiSkillSuggester calls Vertex AI Gemini via google.golang.org/genai with structured JSON output.
type GeminiSkillSuggester struct {
	client *genai.Client
	model  string
}

// NewGeminiSkillSuggester creates a Vertex AI Gemini client targeting GOOGLE_CLOUD_LOCATION (default eu).
func NewGeminiSkillSuggester(ctx context.Context, cfg *GeminiSkillConfig) (*GeminiSkillSuggester, error) {
	if cfg == nil {
		return nil, errors.New("gemini skill config is required")
	}

	project := strings.TrimSpace(cfg.Project)
	if project == "" {
		return nil, errors.New("gcp project is required for gemini skill suggester")
	}

	location := cmp.Or(strings.TrimSpace(cfg.Location), DefaultGeminiLocation)
	model := cmp.Or(strings.TrimSpace(cfg.Model), DefaultSkillModel)

	clientCfg := &genai.ClientConfig{
		Backend:    genai.BackendVertexAI,
		Project:    project,
		Location:   location,
		HTTPClient: cfg.HTTPClient,
	}
	if baseURL := strings.TrimSpace(cfg.BaseURL); baseURL != "" {
		clientCfg.HTTPOptions = genai.HTTPOptions{BaseURL: baseURL}
	}

	client, err := genai.NewClient(ctx, clientCfg)
	if err != nil {
		return nil, fmt.Errorf("create genai client: %w", err)
	}

	return &GeminiSkillSuggester{
		client: client,
		model:  model,
	}, nil
}

// SuggestSkills asks Gemini for 3 to 4 concise reader skill tags using a structured JSON schema.
func (g *GeminiSkillSuggester) SuggestSkills(ctx context.Context, input *SkillSuggestInput) (*SkillSuggestResult, error) {
	if input == nil || strings.TrimSpace(input.Title) == "" || strings.TrimSpace(input.Author) == "" {
		return nil, fmt.Errorf("%w: title and author are required", ErrInvalidInput)
	}

	var prompt strings.Builder
	prompt.WriteString("Suggest 3 to 4 concise, reusable personal or professional skill tags for this book.\n")
	prompt.WriteString("Use short Title Case labels (1 to 3 words each, no hashtags, no punctuation).\n")
	prompt.WriteString("Title: ")
	prompt.WriteString(strings.TrimSpace(input.Title))
	prompt.WriteString("\nAuthor: ")
	prompt.WriteString(strings.TrimSpace(input.Author))
	if len(input.Subjects) > 0 {
		prompt.WriteString("\nSubjects: ")
		prompt.WriteString(strings.Join(input.Subjects, ", "))
	}

	genCfg := &genai.GenerateContentConfig{
		Temperature:      new(float32(0.2)),
		MaxOutputTokens:  128,
		ResponseMIMEType: "application/json",
		ResponseSchema: &genai.Schema{
			Type: genai.TypeObject,
			Properties: map[string]*genai.Schema{
				"skills": {
					Type:        genai.TypeArray,
					Description: "3 to 4 concise skill tags for the book.",
					MinItems:    new(int64(minSuggestedSkills)),
					MaxItems:    new(int64(maxSuggestedSkills)),
					Items: &genai.Schema{
						Type: genai.TypeString,
					},
				},
			},
			Required: []string{"skills"},
		},
	}

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.model,
		[]*genai.Content{genai.NewContentFromText(prompt.String(), genai.RoleUser)},
		genCfg,
	)
	if err != nil {
		return nil, fmt.Errorf("gemini suggest skills: %w", err)
	}

	var parsed struct {
		Skills []string `json:"skills"`
	}
	if err := json.Unmarshal([]byte(resp.Text()), &parsed); err != nil {
		return nil, fmt.Errorf("decode gemini skill suggestions: %w", err)
	}

	skills := normalizeSuggestedSkills(parsed.Skills)
	if len(skills) == 0 {
		return nil, errors.New("gemini returned no valid skill tags")
	}

	result := &SkillSuggestResult{
		Skills: skills,
		Model:  g.model,
	}
	if resp.UsageMetadata != nil {
		result.InputTokens = max(0, resp.UsageMetadata.PromptTokenCount)
		result.OutputTokens = max(0, resp.UsageMetadata.CandidatesTokenCount)
	}
	return result, nil
}

func normalizeSuggestedSkills(raw []string) []string {
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, min(len(raw), maxSuggestedSkills))
	for _, s := range raw {
		trimmed := strings.TrimSpace(s)
		n := utf8.RuneCountInString(trimmed)
		if n < 1 || n > maxSuggestedSkillLen {
			continue
		}
		lower := strings.ToLower(trimmed)
		if _, dup := seen[lower]; dup {
			continue
		}
		seen[lower] = struct{}{}
		out = append(out, trimmed)
		if len(out) == maxSuggestedSkills {
			break
		}
	}
	return out
}
