package main

import (
	"cmp"
	"errors"
	"os"
	"strings"
)

type apiConfig struct {
	Port                   string
	DatabaseURL            string
	JWTKeyPEM              string
	JWTIssuer              string
	JWTAudience            string
	TokenEncryptionKeyB64  string
	AppleClientID          string
	AppleTeamID            string
	AppleKeyID             string
	ApplePrivateKeyPEM     string
	GoogleClientID         string
	UserMediaBucket        string
	SigningServiceAccount  string
	CatalogCoversBucket    string
	ISBNdbAPIKey           string
	GCPProject             string
	GCPLocation            string
	GeminiSkillModel       string
	GeminiAIModel          string
	CloudTasksLocation     string
	CloudTasksQueue        string
	CloudTasksTargetURL    string
	CloudTasksInvokerEmail string
	CloudTasksAudience     string
}

func loadAPIConfig() *apiConfig {
	return &apiConfig{
		Port:                   cmp.Or(strings.TrimSpace(os.Getenv("PORT")), "8080"),
		DatabaseURL:            strings.TrimSpace(os.Getenv("DATABASE_URL")),
		JWTKeyPEM:              envPEM("JWT_SIGNING_KEY_PEM"),
		JWTIssuer:              cmp.Or(strings.TrimSpace(os.Getenv("JWT_ISSUER")), defaultJWTIssuer),
		JWTAudience:            cmp.Or(strings.TrimSpace(os.Getenv("JWT_AUDIENCE")), defaultJWTAudience),
		TokenEncryptionKeyB64:  strings.TrimSpace(os.Getenv("TOKEN_ENCRYPTION_KEY_BASE64")),
		AppleClientID:          strings.TrimSpace(os.Getenv("APPLE_CLIENT_ID")),
		AppleTeamID:            strings.TrimSpace(os.Getenv("APPLE_TEAM_ID")),
		AppleKeyID:             strings.TrimSpace(os.Getenv("APPLE_KEY_ID")),
		ApplePrivateKeyPEM:     envPEM("APPLE_PRIVATE_KEY_PEM"),
		GoogleClientID:         strings.TrimSpace(os.Getenv("GOOGLE_CLIENT_ID")),
		UserMediaBucket:        strings.TrimSpace(os.Getenv("USER_MEDIA_BUCKET")),
		SigningServiceAccount:  strings.TrimSpace(os.Getenv("GCS_SIGNING_SERVICE_ACCOUNT")),
		CatalogCoversBucket:    strings.TrimSpace(os.Getenv("CATALOG_COVERS_BUCKET")),
		ISBNdbAPIKey:           strings.TrimSpace(os.Getenv("ISBNDB_API_KEY")),
		GCPProject:             strings.TrimSpace(os.Getenv("GOOGLE_CLOUD_PROJECT")),
		GCPLocation:            strings.TrimSpace(os.Getenv("GOOGLE_CLOUD_LOCATION")),
		GeminiSkillModel:       strings.TrimSpace(os.Getenv("GEMINI_SKILL_MODEL")),
		GeminiAIModel:          strings.TrimSpace(os.Getenv("GEMINI_AI_MODEL")),
		CloudTasksLocation:     strings.TrimSpace(os.Getenv("CLOUD_TASKS_LOCATION")),
		CloudTasksQueue:        strings.TrimSpace(os.Getenv("CLOUD_TASKS_QUEUE")),
		CloudTasksTargetURL:    strings.TrimSpace(os.Getenv("CLOUD_TASKS_TARGET_URL")),
		CloudTasksInvokerEmail: strings.TrimSpace(os.Getenv("CLOUD_TASKS_INVOKER_EMAIL")),
		CloudTasksAudience:     strings.TrimSpace(os.Getenv("CLOUD_TASKS_AUDIENCE")),
	}
}

func (c *apiConfig) hasCloudTasksConfig() bool {
	return c.CloudTasksTargetURL != "" || c.CloudTasksInvokerEmail != ""
}

func (c *apiConfig) hasDependentFeatureConfig() bool {
	return c.TokenEncryptionKeyB64 != "" ||
		c.AppleClientID != "" ||
		c.GoogleClientID != "" ||
		c.UserMediaBucket != "" ||
		c.CatalogCoversBucket != "" ||
		c.ISBNdbAPIKey != "" ||
		c.hasCloudTasksConfig()
}

func (c *apiConfig) validate(hasPool bool) error {
	if c.JWTKeyPEM == "" {
		if c.hasDependentFeatureConfig() {
			return errors.New("JWT_SIGNING_KEY_PEM is required when auth, media, catalog, or task settings are configured")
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
	return nil
}

func envPEM(key string) string {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return ""
	}
	return strings.ReplaceAll(raw, `\n`, "\n")
}
