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
			name:    "rejects Cloud Tasks settings when JWT_SIGNING_KEY_PEM is missing",
			cfg:     apiConfig{CloudTasksTargetURL: "https://api.example.com"},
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
			name:    "rejects Apple client without CLOUD_KMS_KEY_NAME",
			cfg:     apiConfig{JWTKeyPEM: "pem", TokenEncryptionKeyB64: "enc", AppleClientID: "com.example.app"},
			hasPool: true,
			wantErr: "CLOUD_KMS_KEY_NAME is required",
		},
		{
			name:    "rejects Google client without CLOUD_KMS_KEY_NAME",
			cfg:     apiConfig{JWTKeyPEM: "pem", GoogleClientID: "google-client-id"},
			hasPool: true,
			wantErr: "CLOUD_KMS_KEY_NAME is required",
		},
		{
			name:    "rejects CLOUD_KMS_KEY_NAME when JWT_SIGNING_KEY_PEM is missing",
			cfg:     apiConfig{CloudKMSKeyName: "projects/reflection-read/locations/europe-west4/keyRings/reflection-read-keyring/cryptoKeys/user-dek-kek"},
			wantErr: "JWT_SIGNING_KEY_PEM is required",
		},
		{
			name:    "rejects malformed CLOUD_KMS_KEY_NAME",
			cfg:     apiConfig{JWTKeyPEM: "pem", CloudKMSKeyName: "invalid-kms-key"},
			hasPool: true,
			wantErr: "CLOUD_KMS_KEY_NAME",
		},
		{
			name:    "rejects Cloud Tasks settings without USER_MEDIA_BUCKET",
			cfg:     apiConfig{JWTKeyPEM: "pem", CloudTasksTargetURL: "https://api.example.com", CloudTasksInvokerEmail: "tasks@example.iam.gserviceaccount.com"},
			hasPool: true,
			wantErr: "USER_MEDIA_BUCKET is required",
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
				CloudKMSKeyName:                "projects/reflection-read/locations/europe-west4/keyRings/reflection-read-keyring/cryptoKeys/user-dek-kek",
				AppleClientID:                  "com.example.app",
				UserMediaBucket:                "reflection-read-user-media",
				CloudTasksTargetURL:            "https://api.example.com",
				CloudTasksInvokerEmail:         "tasks@example.iam.gserviceaccount.com",
				RevenueCatAPIKey:               "sk_rc_test",
				RevenueCatProjectID:            "proj48524acb",
				RevenueCatWebhookSecret:        "rc-webhook-secret",
				RevenueCatEntitlementID:        "entl89c69535b2",
				RevenueCatEntitlementLookupKey: "reflection_read_pro",
				FreeVoiceMinutesLimit:          "15",
				ProVoiceMinutesLimit:           "400",
				FreeReflectionsLimit:           "3",
				ProReflectionsLimit:            "200",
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
		wantKMSKey  string
		wantErrPart string
	}{
		{
			name:       "loads discrete DB variables and CLOUD_KMS_KEY_NAME",
			env:        map[string]string{"DB_HOST": "10.20.0.3", "DB_NAME": "reflection_read", "DB_USER": "app_user", "DB_PASSWORD": "secret", "CLOUD_KMS_KEY_NAME": "  projects/p/locations/l/keyRings/r/cryptoKeys/k  "},
			wantHasDB:  true,
			wantKMSKey: "projects/p/locations/l/keyRings/r/cryptoKeys/k",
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
			if cfg.CloudKMSKeyName != tc.wantKMSKey {
				t.Fatalf("CloudKMSKeyName = %q, want %q", cfg.CloudKMSKeyName, tc.wantKMSKey)
			}
		})
	}
}
