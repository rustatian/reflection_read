package main

import (
	"strings"
	"testing"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
)

func TestAPIConfigValidate(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name            string
		cfg             apiConfig
		hasPool         bool
		wantErr         string
		wantQuota       auth.QuotaLimits
		wantDailyMicros int64
	}{
		{
			name: "allows probe-only mode when no auth or feature settings are configured",
			cfg:  apiConfig{},
			wantQuota: auth.QuotaLimits{
				FreeVoiceMinutes:     5,
				ProVoiceMinutes:      120,
				FreeReflections:      2,
				ProReflections:       30,
				FreeInsights:         2,
				ProInsights:          30,
				FreeNoteSummaries:    60,
				ProNoteSummaries:     600,
				FreeNoteQuestions:    15,
				ProNoteQuestions:     200,
				FreeReflectQuestions: 15,
				ProReflectQuestions:  200,
				FreeActionOptions:    10,
				ProActionOptions:     100,
			},
			wantDailyMicros: db.DefaultDailyAICostLimitMicros,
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
			name:    "rejects Vertex AI project when JWT_SIGNING_KEY_PEM is missing",
			cfg:     apiConfig{GCPProject: "reflection-read"},
			wantErr: "JWT_SIGNING_KEY_PEM is required",
		},
		{
			name:    "rejects GCS signing service account when JWT_SIGNING_KEY_PEM is missing",
			cfg:     apiConfig{SigningServiceAccount: "api@reflection-read.iam.gserviceaccount.com"},
			wantErr: "JWT_SIGNING_KEY_PEM is required",
		},
		{
			name:    "rejects RevenueCat entitlement ID when JWT_SIGNING_KEY_PEM is missing",
			cfg:     apiConfig{RevenueCatEntitlementID: "entl89c69535b2"},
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
				FreeVoiceMinutesLimit:          "7",
				ProVoiceMinutesLimit:           "130",
				FreeReflectionsLimit:           "3",
				ProReflectionsLimit:            "35",
				FreeInsightsLimit:              "4",
				ProInsightsLimit:               "40",
				FreeNoteSummariesLimit:         "65",
				ProNoteSummariesLimit:          "650",
				FreeNoteQuestionsLimit:         "19",
				ProNoteQuestionsLimit:          "220",
				FreeReflectQuestionsLimit:      "17",
				ProReflectQuestionsLimit:       "210",
				FreeActionOptionsLimit:         "12",
				ProActionOptionsLimit:          "105",
				DailyAICostLimitMicros:         "10000000",
			},
			hasPool: true,
			wantQuota: auth.QuotaLimits{
				FreeVoiceMinutes:     7,
				ProVoiceMinutes:      130,
				FreeReflections:      3,
				ProReflections:       35,
				FreeInsights:         4,
				ProInsights:          40,
				FreeNoteSummaries:    65,
				ProNoteSummaries:     650,
				FreeNoteQuestions:    19,
				ProNoteQuestions:     220,
				FreeReflectQuestions: 17,
				ProReflectQuestions:  210,
				FreeActionOptions:    12,
				ProActionOptions:     105,
			},
			wantDailyMicros: 10000000,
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
		{
			name:    "rejects zero FREE_REFLECT_QUESTIONS_LIMIT",
			cfg:     apiConfig{FreeReflectQuestionsLimit: "0"},
			wantErr: "FREE_REFLECT_QUESTIONS_LIMIT must be a positive integer",
		},
		{
			name:    "rejects non-numeric PRO_REFLECT_QUESTIONS_LIMIT",
			cfg:     apiConfig{ProReflectQuestionsLimit: "many"},
			wantErr: "PRO_REFLECT_QUESTIONS_LIMIT must be a positive integer",
		},
		{
			name:    "rejects zero FREE_ACTION_OPTIONS_LIMIT",
			cfg:     apiConfig{FreeActionOptionsLimit: "0"},
			wantErr: "FREE_ACTION_OPTIONS_LIMIT must be a positive integer",
		},
		{
			name:    "rejects non-numeric PRO_ACTION_OPTIONS_LIMIT",
			cfg:     apiConfig{ProActionOptionsLimit: "many"},
			wantErr: "PRO_ACTION_OPTIONS_LIMIT must be a positive integer",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			limits, err := tc.cfg.validate(tc.hasPool)
			if tc.wantErr == "" {
				if err != nil {
					t.Fatalf("validate() = %v, want nil", err)
				}
				if limits.quota != tc.wantQuota {
					t.Fatalf("quota = %+v, want %+v", limits.quota, tc.wantQuota)
				}
				if limits.dailyAICostLimitMicros != tc.wantDailyMicros {
					t.Fatalf("dailyAICostLimitMicros = %d, want %d", limits.dailyAICostLimitMicros, tc.wantDailyMicros)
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
		name            string
		env             map[string]string
		wantHasDB       bool
		wantPort        string
		wantIssuer      string
		wantAudience    string
		wantJWTKey      string
		wantAppleKey    string
		wantGCPProj     string
		wantFreeReflect string
		wantProReflect  string
		wantFreeAction  string
		wantProAction   string
		wantErrPart     string
	}{
		{
			name:         "applies defaults when environment is empty",
			env:          map[string]string{},
			wantHasDB:    false,
			wantPort:     "8080",
			wantIssuer:   defaultJWTIssuer,
			wantAudience: defaultJWTAudience,
		},
		{
			name: "trims values, unescapes PEM newlines, and loads discrete DB variables",
			env: map[string]string{
				"PORT":                         " 9090 ",
				"JWT_ISSUER":                   " custom-issuer ",
				"JWT_AUDIENCE":                 " custom-aud ",
				"JWT_SIGNING_KEY_PEM":          `  PEM_HEADER\nLINE1\nPEM_FOOTER  `,
				"APPLE_PRIVATE_KEY_PEM":        `PEM_HEADER\nAPPLE\nPEM_FOOTER`,
				"GOOGLE_CLOUD_PROJECT":         " reflection-read ",
				"FREE_REFLECT_QUESTIONS_LIMIT": " 17 ",
				"PRO_REFLECT_QUESTIONS_LIMIT":  " 210 ",
				"FREE_ACTION_OPTIONS_LIMIT":    " 12 ",
				"PRO_ACTION_OPTIONS_LIMIT":     " 105 ",
				"DB_HOST":                      "10.20.0.3",
				"DB_NAME":                      "reflection_read",
				"DB_USER":                      "app_user",
				"DB_PASSWORD":                  "secret",
			},
			wantHasDB:       true,
			wantPort:        "9090",
			wantIssuer:      "custom-issuer",
			wantAudience:    "custom-aud",
			wantJWTKey:      "PEM_HEADER\nLINE1\nPEM_FOOTER",
			wantAppleKey:    "PEM_HEADER\nAPPLE\nPEM_FOOTER",
			wantGCPProj:     "reflection-read",
			wantFreeReflect: "17",
			wantProReflect:  "210",
			wantFreeAction:  "12",
			wantProAction:   "105",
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
			if cfg.Port != tc.wantPort {
				t.Fatalf("Port = %q, want %q", cfg.Port, tc.wantPort)
			}
			if cfg.JWTIssuer != tc.wantIssuer {
				t.Fatalf("JWTIssuer = %q, want %q", cfg.JWTIssuer, tc.wantIssuer)
			}
			if cfg.JWTAudience != tc.wantAudience {
				t.Fatalf("JWTAudience = %q, want %q", cfg.JWTAudience, tc.wantAudience)
			}
			if cfg.JWTKeyPEM != tc.wantJWTKey {
				t.Fatalf("JWTKeyPEM = %q, want %q", cfg.JWTKeyPEM, tc.wantJWTKey)
			}
			if cfg.ApplePrivateKeyPEM != tc.wantAppleKey {
				t.Fatalf("ApplePrivateKeyPEM = %q, want %q", cfg.ApplePrivateKeyPEM, tc.wantAppleKey)
			}
			if cfg.GCPProject != tc.wantGCPProj {
				t.Fatalf("GCPProject = %q, want %q", cfg.GCPProject, tc.wantGCPProj)
			}
			if cfg.FreeReflectQuestionsLimit != tc.wantFreeReflect {
				t.Fatalf("FreeReflectQuestionsLimit = %q, want %q", cfg.FreeReflectQuestionsLimit, tc.wantFreeReflect)
			}
			if cfg.ProReflectQuestionsLimit != tc.wantProReflect {
				t.Fatalf("ProReflectQuestionsLimit = %q, want %q", cfg.ProReflectQuestionsLimit, tc.wantProReflect)
			}
			if cfg.FreeActionOptionsLimit != tc.wantFreeAction {
				t.Fatalf("FreeActionOptionsLimit = %q, want %q", cfg.FreeActionOptionsLimit, tc.wantFreeAction)
			}
			if cfg.ProActionOptionsLimit != tc.wantProAction {
				t.Fatalf("ProActionOptionsLimit = %q, want %q", cfg.ProActionOptionsLimit, tc.wantProAction)
			}
		})
	}
}
