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
	CloudTasksLocation             string
	CloudTasksQueue                string
	CloudTasksTargetURL            string
	CloudTasksInvokerEmail         string
	CloudTasksAudience             string
	RevenueCatAPIKey               string
	RevenueCatProjectID            string
	RevenueCatWebhookSecret        string
	RevenueCatEntitlementID        string
	RevenueCatEntitlementLookupKey string
	FreeVoiceMinutesLimit          string
	ProVoiceMinutesLimit           string
	FreeReflectionsLimit           string
	ProReflectionsLimit            string
	DailyAICostLimitMicros         string
}

type apiLimits struct {
	quota                  auth.QuotaLimits
	dailyAICostLimitMicros int64
}

func loadAPIConfig() *apiConfig {
	return &apiConfig{
		Port:                           cmp.Or(strings.TrimSpace(os.Getenv("PORT")), "8080"),
		DatabaseURL:                    strings.TrimSpace(os.Getenv("DATABASE_URL")),
		JWTKeyPEM:                      envPEM("JWT_SIGNING_KEY_PEM"),
		JWTIssuer:                      cmp.Or(strings.TrimSpace(os.Getenv("JWT_ISSUER")), defaultJWTIssuer),
		JWTAudience:                    cmp.Or(strings.TrimSpace(os.Getenv("JWT_AUDIENCE")), defaultJWTAudience),
		TokenEncryptionKeyB64:          strings.TrimSpace(os.Getenv("TOKEN_ENCRYPTION_KEY_BASE64")),
		AppleClientID:                  strings.TrimSpace(os.Getenv("APPLE_CLIENT_ID")),
		AppleTeamID:                    strings.TrimSpace(os.Getenv("APPLE_TEAM_ID")),
		AppleKeyID:                     strings.TrimSpace(os.Getenv("APPLE_KEY_ID")),
		ApplePrivateKeyPEM:             envPEM("APPLE_PRIVATE_KEY_PEM"),
		GoogleClientID:                 strings.TrimSpace(os.Getenv("GOOGLE_CLIENT_ID")),
		UserMediaBucket:                strings.TrimSpace(os.Getenv("USER_MEDIA_BUCKET")),
		SigningServiceAccount:          strings.TrimSpace(os.Getenv("GCS_SIGNING_SERVICE_ACCOUNT")),
		CatalogCoversBucket:            strings.TrimSpace(os.Getenv("CATALOG_COVERS_BUCKET")),
		ISBNdbAPIKey:                   strings.TrimSpace(os.Getenv("ISBNDB_API_KEY")),
		GCPProject:                     strings.TrimSpace(os.Getenv("GOOGLE_CLOUD_PROJECT")),
		GCPLocation:                    strings.TrimSpace(os.Getenv("GOOGLE_CLOUD_LOCATION")),
		GeminiSkillModel:               strings.TrimSpace(os.Getenv("GEMINI_SKILL_MODEL")),
		GeminiAIModel:                  strings.TrimSpace(os.Getenv("GEMINI_AI_MODEL")),
		CloudTasksLocation:             strings.TrimSpace(os.Getenv("CLOUD_TASKS_LOCATION")),
		CloudTasksQueue:                strings.TrimSpace(os.Getenv("CLOUD_TASKS_QUEUE")),
		CloudTasksTargetURL:            strings.TrimSpace(os.Getenv("CLOUD_TASKS_TARGET_URL")),
		CloudTasksInvokerEmail:         strings.TrimSpace(os.Getenv("CLOUD_TASKS_INVOKER_EMAIL")),
		CloudTasksAudience:             strings.TrimSpace(os.Getenv("CLOUD_TASKS_AUDIENCE")),
		RevenueCatAPIKey:               strings.TrimSpace(os.Getenv("REVENUECAT_API_KEY")),
		RevenueCatProjectID:            strings.TrimSpace(os.Getenv("REVENUECAT_PROJECT_ID")),
		RevenueCatWebhookSecret:        strings.TrimSpace(os.Getenv("REVENUECAT_WEBHOOK_SECRET")),
		RevenueCatEntitlementID:        strings.TrimSpace(os.Getenv("REVENUECAT_ENTITLEMENT_ID")),
		RevenueCatEntitlementLookupKey: strings.TrimSpace(os.Getenv("REVENUECAT_ENTITLEMENT_LOOKUP_KEY")),
		FreeVoiceMinutesLimit:          strings.TrimSpace(os.Getenv("FREE_VOICE_MINUTES_LIMIT")),
		ProVoiceMinutesLimit:           strings.TrimSpace(os.Getenv("PRO_VOICE_MINUTES_LIMIT")),
		FreeReflectionsLimit:           strings.TrimSpace(os.Getenv("FREE_REFLECTIONS_LIMIT")),
		ProReflectionsLimit:            strings.TrimSpace(os.Getenv("PRO_REFLECTIONS_LIMIT")),
		DailyAICostLimitMicros:         strings.TrimSpace(os.Getenv("DAILY_AI_COST_LIMIT_MICROS")),
	}
}

func (c *apiConfig) hasCloudTasksConfig() bool {
	return c.CloudTasksTargetURL != "" || c.CloudTasksInvokerEmail != ""
}

func (c *apiConfig) hasBillingConfig() bool {
	return c.RevenueCatAPIKey != "" || c.RevenueCatProjectID != "" || c.RevenueCatWebhookSecret != ""
}

func (c *apiConfig) hasDependentFeatureConfig() bool {
	return c.TokenEncryptionKeyB64 != "" ||
		c.AppleClientID != "" ||
		c.GoogleClientID != "" ||
		c.UserMediaBucket != "" ||
		c.CatalogCoversBucket != "" ||
		c.ISBNdbAPIKey != "" ||
		c.hasCloudTasksConfig() ||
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
	dailyMicros, err := parseOptionalPositiveInt64("DAILY_AI_COST_LIMIT_MICROS", c.DailyAICostLimitMicros, db.DefaultDailyAICostLimitMicros)
	if err != nil {
		return apiLimits{}, err
	}

	return apiLimits{
		quota: auth.QuotaLimits{
			FreeVoiceMinutes: freeVoice,
			ProVoiceMinutes:  proVoice,
			FreeReflections:  freeReflect,
			ProReflections:   proReflect,
		},
		dailyAICostLimitMicros: dailyMicros,
	}, nil
}

func (c *apiConfig) validate(hasPool bool) error {
	if _, err := c.parseLimits(); err != nil {
		return err
	}
	if c.JWTKeyPEM == "" {
		if c.hasDependentFeatureConfig() {
			return errors.New("JWT_SIGNING_KEY_PEM is required when auth, media, catalog, billing, or task settings are configured")
		}
		return nil
	}
	if !hasPool {
		return errors.New("DATABASE_URL is required when JWT_SIGNING_KEY_PEM is configured")
	}
	if c.AppleClientID != "" && c.TokenEncryptionKeyB64 == "" {
		return errors.New("TOKEN_ENCRYPTION_KEY_BASE64 is required when APPLE_CLIENT_ID is configured")
	}
	if c.hasCloudTasksConfig() && c.UserMediaBucket == "" {
		return errors.New("USER_MEDIA_BUCKET is required when Cloud Tasks settings are configured")
	}
	if c.RevenueCatAPIKey != "" && c.RevenueCatProjectID == "" {
		return errors.New("REVENUECAT_PROJECT_ID is required when REVENUECAT_API_KEY is configured")
	}
	if c.RevenueCatAPIKey != "" && c.RevenueCatEntitlementID == "" {
		return errors.New("REVENUECAT_ENTITLEMENT_ID is required when REVENUECAT_API_KEY is configured")
	}
	return nil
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

func envPEM(key string) string {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return ""
	}
	return strings.ReplaceAll(raw, `\n`, "\n")
}
