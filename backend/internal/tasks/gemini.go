package tasks

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"unicode/utf8"

	"google.golang.org/genai"
)

const (
	// DefaultAIModel is the Vertex AI Gemini model for transcription, reflections, and period insights.
	DefaultAIModel = "gemini-4-hydrogen"
	// DefaultTranscribeModel is the Vertex AI Gemini model for zero-copy voice note transcription.
	DefaultTranscribeModel = DefaultAIModel
	// DefaultGeminiLocation routes Vertex AI requests through Google Cloud's EU multi-region endpoint.
	DefaultGeminiLocation = "eu"
	// DefaultMaxTaskRetries matches Cloud Tasks max_attempts=5 (retry counts 0..4).
	DefaultMaxTaskRetries = 4

	// Conservative default microdollar rates per 1M tokens for usage_ledger cost tracking.
	defaultInputMicrosPerMillionTokens  int64 = 300_000
	defaultOutputMicrosPerMillionTokens int64 = 2_500_000
)

// GeminiConfig configures the shared Vertex AI Gemini client used by Cloud Tasks workers.
type GeminiConfig struct {
	Project                      string
	Location                     string
	Model                        string
	BaseURL                      string
	HTTPClient                   *http.Client
	InputMicrosPerMillionTokens  int64
	OutputMicrosPerMillionTokens int64
}

// GeminiClient invokes Vertex AI Gemini for transcription, structured reflections, and period insights.
type GeminiClient struct {
	client                       *genai.Client
	model                        string
	inputMicrosPerMillionTokens  int64
	outputMicrosPerMillionTokens int64
}

// NewGeminiClient constructs a Vertex AI Gemini client targeting GOOGLE_CLOUD_LOCATION (default eu).
func NewGeminiClient(ctx context.Context, cfg *GeminiConfig) (*GeminiClient, error) {
	if cfg == nil {
		return nil, errors.New("gemini config is required")
	}

	project := strings.TrimSpace(cfg.Project)
	if project == "" {
		return nil, errors.New("gcp project is required for gemini client")
	}
	location := cmp.Or(strings.TrimSpace(cfg.Location), DefaultGeminiLocation)
	model := cmp.Or(strings.TrimSpace(cfg.Model), DefaultAIModel)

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

	inRate := cfg.InputMicrosPerMillionTokens
	if inRate <= 0 {
		inRate = defaultInputMicrosPerMillionTokens
	}
	outRate := cfg.OutputMicrosPerMillionTokens
	if outRate <= 0 {
		outRate = defaultOutputMicrosPerMillionTokens
	}

	return &GeminiClient{
		client:                       client,
		model:                        model,
		inputMicrosPerMillionTokens:  inRate,
		outputMicrosPerMillionTokens: outRate,
	}, nil
}

type tokenUsage struct {
	inputTokens  int32
	outputTokens int32
	costMicros   int64
}

func (g *GeminiClient) usageFromResponse(resp *genai.GenerateContentResponse) tokenUsage {
	var inTokens, outTokens int32
	if resp != nil && resp.UsageMetadata != nil {
		inTokens = max(0, resp.UsageMetadata.PromptTokenCount)
		outTokens = max(0, resp.UsageMetadata.CandidatesTokenCount) + max(0, resp.UsageMetadata.ThoughtsTokenCount)
	}
	return tokenUsage{
		inputTokens:  inTokens,
		outputTokens: outTokens,
		costMicros:   estimateCostMicros(inTokens, outTokens, g.inputMicrosPerMillionTokens, g.outputMicrosPerMillionTokens),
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

func truncateRunes(s string, maxRunes int) string {
	count := 0
	for i := range s {
		if count == maxRunes {
			return s[:i]
		}
		count++
	}
	return s
}

func normalizeSuggestedActions(raw []string, maxCount, maxRunes int) []string {
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, min(len(raw), maxCount))
	for _, item := range raw {
		trimmed := truncateRunes(strings.TrimSpace(item), maxRunes)
		if utf8.RuneCountInString(trimmed) == 0 {
			continue
		}
		lower := strings.ToLower(trimmed)
		if _, dup := seen[lower]; dup {
			continue
		}
		seen[lower] = struct{}{}
		out = append(out, trimmed)
		if len(out) == maxCount {
			break
		}
	}
	return out
}

func isValidInsightPeriod(period string) bool {
	switch period {
	case "3m", "year", "all":
		return true
	default:
		return false
	}
}
