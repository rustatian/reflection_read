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
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

type apiConfig struct {
	Port                           string
	DatabaseURL                    string
	JWTKeyPEM                      string
	JWTIssuer                      string
	JWTAudience                    string
	TokenEncryptionKeyB64          string
	CloudKMSKeyName                string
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
		CloudKMSKeyName:                strings.TrimSpace(lookup("CLOUD_KMS_KEY_NAME")),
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
		CloudTasksLocation:             strings.TrimSpace(lookup("CLOUD_TASKS_LOCATION")),
		CloudTasksQueue:                strings.TrimSpace(lookup("CLOUD_TASKS_QUEUE")),
		CloudTasksTargetURL:            strings.TrimSpace(lookup("CLOUD_TASKS_TARGET_URL")),
		CloudTasksInvokerEmail:         strings.TrimSpace(lookup("CLOUD_TASKS_INVOKER_EMAIL")),
		CloudTasksAudience:             strings.TrimSpace(lookup("CLOUD_TASKS_AUDIENCE")),
		RevenueCatAPIKey:               strings.TrimSpace(lookup("REVENUECAT_API_KEY")),
		RevenueCatProjectID:            strings.TrimSpace(lookup("REVENUECAT_PROJECT_ID")),
		RevenueCatWebhookSecret:        strings.TrimSpace(lookup("REVENUECAT_WEBHOOK_SECRET")),
		RevenueCatEntitlementID:        strings.TrimSpace(lookup("REVENUECAT_ENTITLEMENT_ID")),
		RevenueCatEntitlementLookupKey: strings.TrimSpace(lookup("REVENUECAT_ENTITLEMENT_LOOKUP_KEY")),
		FreeVoiceMinutesLimit:          strings.TrimSpace(lookup("FREE_VOICE_MINUTES_LIMIT")),
		ProVoiceMinutesLimit:           strings.TrimSpace(lookup("PRO_VOICE_MINUTES_LIMIT")),
		FreeReflectionsLimit:           strings.TrimSpace(lookup("FREE_REFLECTIONS_LIMIT")),
		ProReflectionsLimit:            strings.TrimSpace(lookup("PRO_REFLECTIONS_LIMIT")),
		DailyAICostLimitMicros:         strings.TrimSpace(lookup("DAILY_AI_COST_LIMIT_MICROS")),
	}, nil
}

func (c *apiConfig) hasCloudTasksConfig() bool {
	return c.CloudTasksTargetURL != "" || c.CloudTasksInvokerEmail != ""
}

func (c *apiConfig) hasBillingConfig() bool {
	return c.RevenueCatAPIKey != "" || c.RevenueCatProjectID != "" || c.RevenueCatWebhookSecret != ""
}

func (c *apiConfig) hasDependentFeatureConfig() bool {
	return c.TokenEncryptionKeyB64 != "" ||
		c.CloudKMSKeyName != "" ||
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
	if (c.AppleClientID != "" || c.GoogleClientID != "") && c.CloudKMSKeyName == "" {
		return errors.New("CLOUD_KMS_KEY_NAME is required when OIDC authentication is configured")
	}
	if c.CloudKMSKeyName != "" {
		if err := envelope.ValidateKMSKeyName(c.CloudKMSKeyName); err != nil {
			return fmt.Errorf("CLOUD_KMS_KEY_NAME: %w", err)
		}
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

func envPEM(lookup func(string) string, key string) string {
	raw := strings.TrimSpace(lookup(key))
	if raw == "" {
		return ""
	}
	return strings.ReplaceAll(raw, `\n`, "\n")
}
