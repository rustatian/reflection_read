package main

import (
	"strings"
	"testing"
)

func TestAPIConfigValidate(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name    string
		cfg     apiConfig
		hasPool bool
		wantErr string
	}{
		{
			name: "allows probe-only mode when no auth or feature settings are configured",
			cfg:  apiConfig{},
		},
		{
			name:    "rejects auth settings when JWT_SIGNING_KEY_PEM is missing",
			cfg:     apiConfig{GoogleClientID: "google-client-id"},
			wantErr: "JWT_SIGNING_KEY_PEM is required",
		},
		{
			name:    "rejects JWT_SIGNING_KEY_PEM without database pool",
			cfg:     apiConfig{JWTKeyPEM: "pem"},
			hasPool: false,
			wantErr: "DATABASE_URL is required",
		},
		{
			name:    "rejects Apple client without TOKEN_ENCRYPTION_KEY_BASE64",
			cfg:     apiConfig{JWTKeyPEM: "pem", AppleClientID: "com.example.app"},
			hasPool: true,
			wantErr: "TOKEN_ENCRYPTION_KEY_BASE64 is required",
		},
		{
			name:    "rejects RevenueCat settings when JWT_SIGNING_KEY_PEM is missing",
			cfg:     apiConfig{RevenueCatWebhookSecret: "rc-secret"},
			wantErr: "JWT_SIGNING_KEY_PEM is required",
		},
		{
			name:    "rejects REVENUECAT_API_KEY without REVENUECAT_PROJECT_ID",
			cfg:     apiConfig{JWTKeyPEM: "pem", RevenueCatAPIKey: "sk_rc_v2", RevenueCatEntitlementID: "entl89c69535b2"},
			hasPool: true,
			wantErr: "REVENUECAT_PROJECT_ID is required",
		},
		{
			name:    "rejects REVENUECAT_API_KEY without REVENUECAT_ENTITLEMENT_ID",
			cfg:     apiConfig{JWTKeyPEM: "pem", RevenueCatAPIKey: "sk_rc_v2", RevenueCatProjectID: "proj48524acb"},
			hasPool: true,
			wantErr: "REVENUECAT_ENTITLEMENT_ID is required",
		},
		{
			name: "accepts valid full configuration with explicit quota and daily cost limits",
			cfg: apiConfig{
				JWTKeyPEM:                      "pem",
				TokenEncryptionKeyB64:          "enc",
				AppleClientID:                  "com.example.app",
				UserMediaBucket:                "reflection-read-user-media",
				RevenueCatAPIKey:               "sk_rc_test",
				RevenueCatProjectID:            "proj48524acb",
				RevenueCatWebhookSecret:        "rc-webhook-secret",
				RevenueCatEntitlementID:        "entl89c69535b2",
				RevenueCatEntitlementLookupKey: "reflection_read_pro",
				FreeVoiceMinutesLimit:          "5",
				ProVoiceMinutesLimit:           "120",
				FreeReflectionsLimit:           "2",
				ProReflectionsLimit:            "30",
				FreeInsightsLimit:              "2",
				ProInsightsLimit:               "30",
				FreeNoteSummariesLimit:         "60",
				ProNoteSummariesLimit:          "600",
				FreeNoteQuestionsLimit:         "15",
				ProNoteQuestionsLimit:          "200",
				DailyAICostLimitMicros:         "10000000",
			},
			hasPool: true,
		},
		{
			name:    "rejects non-positive DAILY_AI_COST_LIMIT_MICROS",
			cfg:     apiConfig{DailyAICostLimitMicros: "0"},
			wantErr: "DAILY_AI_COST_LIMIT_MICROS must be a positive integer",
		},
		{
			name:    "rejects non-numeric FREE_REFLECTIONS_LIMIT",
			cfg:     apiConfig{FreeReflectionsLimit: "abc"},
			wantErr: "FREE_REFLECTIONS_LIMIT must be a positive integer",
		},
		{
			name:    "rejects negative PRO_VOICE_MINUTES_LIMIT",
			cfg:     apiConfig{ProVoiceMinutesLimit: "-10"},
			wantErr: "PRO_VOICE_MINUTES_LIMIT must be a positive integer",
		},
		{
			name:    "rejects zero FREE_INSIGHTS_LIMIT",
			cfg:     apiConfig{FreeInsightsLimit: "0"},
			wantErr: "FREE_INSIGHTS_LIMIT must be a positive integer",
		},
		{
			name:    "rejects non-numeric PRO_INSIGHTS_LIMIT",
			cfg:     apiConfig{ProInsightsLimit: "many"},
			wantErr: "PRO_INSIGHTS_LIMIT must be a positive integer",
		},
		{
			name:    "rejects zero FREE_NOTE_SUMMARIES_LIMIT",
			cfg:     apiConfig{FreeNoteSummariesLimit: "0"},
			wantErr: "FREE_NOTE_SUMMARIES_LIMIT must be a positive integer",
		},
		{
			name:    "rejects non-numeric PRO_NOTE_SUMMARIES_LIMIT",
			cfg:     apiConfig{ProNoteSummariesLimit: "many"},
			wantErr: "PRO_NOTE_SUMMARIES_LIMIT must be a positive integer",
		},
		{
			name:    "rejects zero FREE_NOTE_QUESTIONS_LIMIT",
			cfg:     apiConfig{FreeNoteQuestionsLimit: "0"},
			wantErr: "FREE_NOTE_QUESTIONS_LIMIT must be a positive integer",
		},
		{
			name:    "rejects non-numeric PRO_NOTE_QUESTIONS_LIMIT",
			cfg:     apiConfig{ProNoteQuestionsLimit: "many"},
			wantErr: "PRO_NOTE_QUESTIONS_LIMIT must be a positive integer",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			err := tc.cfg.validate(tc.hasPool)
			if tc.wantErr == "" {
				if err != nil {
					t.Fatalf("validate() = %v, want nil", err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("validate() = %v, want error containing %q", err, tc.wantErr)
			}
		})
	}
}

func TestLoadAPIConfig(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		env         map[string]string
		wantHasDB   bool
		wantErrPart string
	}{
		{
			name:      "loads discrete DB variables",
			env:       map[string]string{"DB_HOST": "10.20.0.3", "DB_NAME": "reflection_read", "DB_USER": "app_user", "DB_PASSWORD": "secret"},
			wantHasDB: true,
		},
		{
			name:        "returns error on incomplete discrete DB variables",
			env:         map[string]string{"DB_HOST": "10.20.0.3", "DB_USER": "app_user"},
			wantErrPart: "DB_NAME",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			cfg, err := loadAPIConfig(func(key string) string {
				return tc.env[key]
			})
			if tc.wantErrPart != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErrPart) {
					t.Fatalf("loadAPIConfig() error = %v, want error containing %q", err, tc.wantErrPart)
				}
				return
			}
			if err != nil {
				t.Fatalf("loadAPIConfig() unexpected error: %v", err)
			}
			if (cfg.DatabaseURL != "") != tc.wantHasDB {
				t.Fatalf("DatabaseURL populated = %v, want %v", cfg.DatabaseURL != "", tc.wantHasDB)
			}
		})
	}
}
