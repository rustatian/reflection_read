package main

import (
	"cmp"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
)

type apiConfig struct {
	Port                           string
	DatabaseURL                    string
	JWTKeyPEM                      string
	JWTIssuer                      string
	JWTAudience                    string
	TokenEncryptionKeyB64          string
	AppleClientID                  string
	AppleTeamID                    string
	AppleKeyID                     string
	ApplePrivateKeyPEM             string
	GoogleClientID                 string
	UserMediaBucket                string
	SigningServiceAccount          string
	CatalogCoversBucket            string
	ISBNdbAPIKey                   string
	GCPProject                     string
	GCPLocation                    string
	GeminiSkillModel               string
	GeminiAIModel                  string
	RevenueCatAPIKey               string
	RevenueCatProjectID            string
	RevenueCatWebhookSecret        string
	RevenueCatEntitlementID        string
	RevenueCatEntitlementLookupKey string
	FreeVoiceMinutesLimit          string
	ProVoiceMinutesLimit           string
	FreeReflectionsLimit           string
	ProReflectionsLimit            string
	FreeInsightsLimit              string
	ProInsightsLimit               string
	FreeNoteSummariesLimit         string
	ProNoteSummariesLimit          string
	FreeNoteQuestionsLimit         string
	ProNoteQuestionsLimit          string
	FreeReflectQuestionsLimit      string
	ProReflectQuestionsLimit       string
	FreeActionOptionsLimit         string
	ProActionOptionsLimit          string
	DailyAICostLimitMicros         string
}

type apiLimits struct {
	quota                  auth.QuotaLimits
	dailyAICostLimitMicros int64
}

func loadAPIConfig(lookup func(string) string) (*apiConfig, error) {
	if lookup == nil {
		lookup = os.Getenv
	}

	databaseURL, err := db.ResolveDatabaseURL(lookup)
	if err != nil {
		return nil, err
	}

	return &apiConfig{
		Port:                           cmp.Or(strings.TrimSpace(lookup("PORT")), "8080"),
		DatabaseURL:                    databaseURL,
		JWTKeyPEM:                      envPEM(lookup, "JWT_SIGNING_KEY_PEM"),
		JWTIssuer:                      cmp.Or(strings.TrimSpace(lookup("JWT_ISSUER")), defaultJWTIssuer),
		JWTAudience:                    cmp.Or(strings.TrimSpace(lookup("JWT_AUDIENCE")), defaultJWTAudience),
		TokenEncryptionKeyB64:          strings.TrimSpace(lookup("TOKEN_ENCRYPTION_KEY_BASE64")),
		AppleClientID:                  strings.TrimSpace(lookup("APPLE_CLIENT_ID")),
		AppleTeamID:                    strings.TrimSpace(lookup("APPLE_TEAM_ID")),
		AppleKeyID:                     strings.TrimSpace(lookup("APPLE_KEY_ID")),
		ApplePrivateKeyPEM:             envPEM(lookup, "APPLE_PRIVATE_KEY_PEM"),
		GoogleClientID:                 strings.TrimSpace(lookup("GOOGLE_CLIENT_ID")),
		UserMediaBucket:                strings.TrimSpace(lookup("USER_MEDIA_BUCKET")),
		SigningServiceAccount:          strings.TrimSpace(lookup("GCS_SIGNING_SERVICE_ACCOUNT")),
		CatalogCoversBucket:            strings.TrimSpace(lookup("CATALOG_COVERS_BUCKET")),
		ISBNdbAPIKey:                   strings.TrimSpace(lookup("ISBNDB_API_KEY")),
		GCPProject:                     strings.TrimSpace(lookup("GOOGLE_CLOUD_PROJECT")),
		GCPLocation:                    strings.TrimSpace(lookup("GOOGLE_CLOUD_LOCATION")),
		GeminiSkillModel:               strings.TrimSpace(lookup("GEMINI_SKILL_MODEL")),
		GeminiAIModel:                  strings.TrimSpace(lookup("GEMINI_AI_MODEL")),
		RevenueCatAPIKey:               strings.TrimSpace(lookup("REVENUECAT_API_KEY")),
		RevenueCatProjectID:            strings.TrimSpace(lookup("REVENUECAT_PROJECT_ID")),
		RevenueCatWebhookSecret:        strings.TrimSpace(lookup("REVENUECAT_WEBHOOK_SECRET")),
		RevenueCatEntitlementID:        strings.TrimSpace(lookup("REVENUECAT_ENTITLEMENT_ID")),
		RevenueCatEntitlementLookupKey: strings.TrimSpace(lookup("REVENUECAT_ENTITLEMENT_LOOKUP_KEY")),
		FreeVoiceMinutesLimit:          strings.TrimSpace(lookup("FREE_VOICE_MINUTES_LIMIT")),
		ProVoiceMinutesLimit:           strings.TrimSpace(lookup("PRO_VOICE_MINUTES_LIMIT")),
		FreeReflectionsLimit:           strings.TrimSpace(lookup("FREE_REFLECTIONS_LIMIT")),
		ProReflectionsLimit:            strings.TrimSpace(lookup("PRO_REFLECTIONS_LIMIT")),
		FreeInsightsLimit:              strings.TrimSpace(lookup("FREE_INSIGHTS_LIMIT")),
		ProInsightsLimit:               strings.TrimSpace(lookup("PRO_INSIGHTS_LIMIT")),
		FreeNoteSummariesLimit:         strings.TrimSpace(lookup("FREE_NOTE_SUMMARIES_LIMIT")),
		ProNoteSummariesLimit:          strings.TrimSpace(lookup("PRO_NOTE_SUMMARIES_LIMIT")),
		FreeNoteQuestionsLimit:         strings.TrimSpace(lookup("FREE_NOTE_QUESTIONS_LIMIT")),
		ProNoteQuestionsLimit:          strings.TrimSpace(lookup("PRO_NOTE_QUESTIONS_LIMIT")),
		FreeReflectQuestionsLimit:      strings.TrimSpace(lookup("FREE_REFLECT_QUESTIONS_LIMIT")),
		ProReflectQuestionsLimit:       strings.TrimSpace(lookup("PRO_REFLECT_QUESTIONS_LIMIT")),
		FreeActionOptionsLimit:         strings.TrimSpace(lookup("FREE_ACTION_OPTIONS_LIMIT")),
		ProActionOptionsLimit:          strings.TrimSpace(lookup("PRO_ACTION_OPTIONS_LIMIT")),
		DailyAICostLimitMicros:         strings.TrimSpace(lookup("DAILY_AI_COST_LIMIT_MICROS")),
	}, nil
}

func (c *apiConfig) hasBillingConfig() bool {
	return c.RevenueCatAPIKey != "" ||
		c.RevenueCatProjectID != "" ||
		c.RevenueCatWebhookSecret != "" ||
		c.RevenueCatEntitlementID != "" ||
		c.RevenueCatEntitlementLookupKey != ""
}

func (c *apiConfig) hasDependentFeatureConfig() bool {
	return c.TokenEncryptionKeyB64 != "" ||
		c.AppleClientID != "" ||
		c.AppleTeamID != "" ||
		c.AppleKeyID != "" ||
		c.ApplePrivateKeyPEM != "" ||
		c.GoogleClientID != "" ||
		c.UserMediaBucket != "" ||
		c.SigningServiceAccount != "" ||
		c.CatalogCoversBucket != "" ||
		c.ISBNdbAPIKey != "" ||
		c.GCPProject != "" ||
		c.hasBillingConfig()
}

func (c *apiConfig) parseLimits() (apiLimits, error) {
	defaults := auth.DefaultQuotaLimits()

	freeVoice, err := parseOptionalPositiveInt("FREE_VOICE_MINUTES_LIMIT", c.FreeVoiceMinutesLimit, defaults.FreeVoiceMinutes)
	if err != nil {
		return apiLimits{}, err
	}
	proVoice, err := parseOptionalPositiveInt("PRO_VOICE_MINUTES_LIMIT", c.ProVoiceMinutesLimit, defaults.ProVoiceMinutes)
	if err != nil {
		return apiLimits{}, err
	}
	freeReflect, err := parseOptionalPositiveInt("FREE_REFLECTIONS_LIMIT", c.FreeReflectionsLimit, defaults.FreeReflections)
	if err != nil {
		return apiLimits{}, err
	}
	proReflect, err := parseOptionalPositiveInt("PRO_REFLECTIONS_LIMIT", c.ProReflectionsLimit, defaults.ProReflections)
	if err != nil {
		return apiLimits{}, err
	}
	freeInsights, err := parseOptionalPositiveInt("FREE_INSIGHTS_LIMIT", c.FreeInsightsLimit, defaults.FreeInsights)
	if err != nil {
		return apiLimits{}, err
	}
	proInsights, err := parseOptionalPositiveInt("PRO_INSIGHTS_LIMIT", c.ProInsightsLimit, defaults.ProInsights)
	if err != nil {
		return apiLimits{}, err
	}
	freeNoteSummaries, err := parseOptionalPositiveInt("FREE_NOTE_SUMMARIES_LIMIT", c.FreeNoteSummariesLimit, defaults.FreeNoteSummaries)
	if err != nil {
		return apiLimits{}, err
	}
	proNoteSummaries, err := parseOptionalPositiveInt("PRO_NOTE_SUMMARIES_LIMIT", c.ProNoteSummariesLimit, defaults.ProNoteSummaries)
	if err != nil {
		return apiLimits{}, err
	}
	freeNoteQuestions, err := parseOptionalPositiveInt("FREE_NOTE_QUESTIONS_LIMIT", c.FreeNoteQuestionsLimit, defaults.FreeNoteQuestions)
	if err != nil {
		return apiLimits{}, err
	}
	proNoteQuestions, err := parseOptionalPositiveInt("PRO_NOTE_QUESTIONS_LIMIT", c.ProNoteQuestionsLimit, defaults.ProNoteQuestions)
	if err != nil {
		return apiLimits{}, err
	}
	freeReflectQuestions, err := parseOptionalPositiveInt("FREE_REFLECT_QUESTIONS_LIMIT", c.FreeReflectQuestionsLimit, defaults.FreeReflectQuestions)
	if err != nil {
		return apiLimits{}, err
	}
	proReflectQuestions, err := parseOptionalPositiveInt("PRO_REFLECT_QUESTIONS_LIMIT", c.ProReflectQuestionsLimit, defaults.ProReflectQuestions)
	if err != nil {
		return apiLimits{}, err
	}
	freeActionOptions, err := parseOptionalPositiveInt("FREE_ACTION_OPTIONS_LIMIT", c.FreeActionOptionsLimit, defaults.FreeActionOptions)
	if err != nil {
		return apiLimits{}, err
	}
	proActionOptions, err := parseOptionalPositiveInt("PRO_ACTION_OPTIONS_LIMIT", c.ProActionOptionsLimit, defaults.ProActionOptions)
	if err != nil {
		return apiLimits{}, err
	}
	dailyMicros, err := parseOptionalPositiveInt64("DAILY_AI_COST_LIMIT_MICROS", c.DailyAICostLimitMicros, db.DefaultDailyAICostLimitMicros)
	if err != nil {
		return apiLimits{}, err
	}

	return apiLimits{
		quota: auth.QuotaLimits{
			FreeVoiceMinutes:     freeVoice,
			ProVoiceMinutes:      proVoice,
			FreeReflections:      freeReflect,
			ProReflections:       proReflect,
			FreeInsights:         freeInsights,
			ProInsights:          proInsights,
			FreeNoteSummaries:    freeNoteSummaries,
			ProNoteSummaries:     proNoteSummaries,
			FreeNoteQuestions:    freeNoteQuestions,
			ProNoteQuestions:     proNoteQuestions,
			FreeReflectQuestions: freeReflectQuestions,
			ProReflectQuestions:  proReflectQuestions,
			FreeActionOptions:    freeActionOptions,
			ProActionOptions:     proActionOptions,
		},
		dailyAICostLimitMicros: dailyMicros,
	}, nil
}

func (c *apiConfig) validate(hasPool bool) (apiLimits, error) {
	limits, err := c.parseLimits()
	if err != nil {
		return apiLimits{}, err
	}
	if c.JWTKeyPEM == "" {
		if c.hasDependentFeatureConfig() {
			return apiLimits{}, errors.New("JWT_SIGNING_KEY_PEM is required when auth, media, catalog, AI, or billing settings are configured")
		}
		return limits, nil
	}
	if !hasPool {
		return apiLimits{}, errors.New("DATABASE_URL is required when JWT_SIGNING_KEY_PEM is configured")
	}
	if c.AppleClientID != "" && c.TokenEncryptionKeyB64 == "" {
		return apiLimits{}, errors.New("TOKEN_ENCRYPTION_KEY_BASE64 is required when APPLE_CLIENT_ID is configured")
	}
	if c.RevenueCatAPIKey != "" && c.RevenueCatProjectID == "" {
		return apiLimits{}, errors.New("REVENUECAT_PROJECT_ID is required when REVENUECAT_API_KEY is configured")
	}
	if c.RevenueCatAPIKey != "" && c.RevenueCatEntitlementID == "" {
		return apiLimits{}, errors.New("REVENUECAT_ENTITLEMENT_ID is required when REVENUECAT_API_KEY is configured")
	}
	return limits, nil
}

func parseOptionalPositiveInt(envName, raw string, fallback int) (int, error) {
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v <= 0 {
		return 0, fmt.Errorf("%s must be a positive integer", envName)
	}
	return v, nil
}

func parseOptionalPositiveInt64(envName, raw string, fallback int64) (int64, error) {
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || v <= 0 {
		return 0, fmt.Errorf("%s must be a positive integer", envName)
	}
	return v, nil
}

func envPEM(lookup func(string) string, key string) string {
	raw := strings.TrimSpace(lookup(key))
	if raw == "" {
		return ""
	}
	return strings.ReplaceAll(raw, `\n`, "\n")
}
