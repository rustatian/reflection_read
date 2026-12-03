package db_test

import (
	"net/url"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

func TestResolveDatabaseURL(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name         string
		env          map[string]string
		wantEmpty    bool
		wantExact    string
		wantHost     string
		wantPort     uint16
		wantDatabase string
		wantUser     string
		wantPassword string
		wantSSLMode  string
		wantTLS      bool
		wantErr      string
	}{
		{
			name:      "returns empty string when neither DATABASE_URL nor DB variables are set",
			env:       map[string]string{},
			wantEmpty: true,
		},
		{
			name: "prefers DATABASE_URL over discrete DB variables",
			env: map[string]string{
				"DATABASE_URL": "  postgres://explicit:pw@127.0.0.1:5432/explicit?sslmode=disable  ",
				"DB_HOST":      "10.20.0.3",
				"DB_NAME":      "reflection_read",
				"DB_USER":      "app_user",
				"DB_PASSWORD":  "ignored",
			},
			wantExact: "postgres://explicit:pw@127.0.0.1:5432/explicit?sslmode=disable",
		},
		{
			name: "builds PostgreSQL URL from discrete DB variables with default port and require sslmode",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_NAME":     "reflection_read",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "secret-password",
			},
			wantHost:     "10.20.0.3",
			wantPort:     5432,
			wantDatabase: "reflection_read",
			wantUser:     "app_user",
			wantPassword: "secret-password",
			wantSSLMode:  "require",
			wantTLS:      true,
		},
		{
			name: "preserves custom port, sslmode, and special characters in password",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_PORT":     "6432",
				"DB_NAME":     "reflection_read",
				"DB_USER":     "migrator",
				"DB_PASSWORD": "p@ss/w:rd%#?+=&\n",
				"DB_SSLMODE":  "verify-full",
			},
			wantHost:     "10.20.0.3",
			wantPort:     6432,
			wantDatabase: "reflection_read",
			wantUser:     "migrator",
			wantPassword: "p@ss/w:rd%#?+=&",
			wantSSLMode:  "verify-full",
			wantTLS:      true,
		},
		{
			name: "brackets IPv6 host and disables TLS when DB_SSLMODE is disable",
			env: map[string]string{
				"DB_HOST":     "::1",
				"DB_PORT":     "5432",
				"DB_NAME":     "reflection_read",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "pw",
				"DB_SSLMODE":  "disable",
			},
			wantHost:     "::1",
			wantPort:     5432,
			wantDatabase: "reflection_read",
			wantUser:     "app_user",
			wantPassword: "pw",
			wantSSLMode:  "disable",
			wantTLS:      false,
		},
		{
			name: "rejects partial DB variables when DB_HOST is missing",
			env: map[string]string{
				"DB_NAME":     "reflection_read",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "secret",
			},
			wantErr: "DB_HOST",
		},
		{
			name: "rejects partial DB variables when DB_NAME is missing",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "secret",
			},
			wantErr: "DB_NAME",
		},
		{
			name: "rejects partial DB variables when DB_USER is missing",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_NAME":     "reflection_read",
				"DB_PASSWORD": "secret",
			},
			wantErr: "DB_USER",
		},
		{
			name: "rejects partial DB variables when DB_PASSWORD is missing",
			env: map[string]string{
				"DB_HOST": "10.20.0.3",
				"DB_NAME": "reflection_read",
				"DB_USER": "app_user",
			},
			wantErr: "DB_PASSWORD",
		},
		{
			name: "rejects whitespace-only DB_PASSWORD",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_NAME":     "reflection_read",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "   \n",
			},
			wantErr: "DB_PASSWORD",
		},
		{
			name: "rejects non-numeric DB_PORT",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_PORT":     "abc",
				"DB_NAME":     "reflection_read",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "secret",
			},
			wantErr: "DB_PORT",
		},
		{
			name: "rejects out-of-range DB_PORT",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_PORT":     "70000",
				"DB_NAME":     "reflection_read",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "secret",
			},
			wantErr: "DB_PORT",
		},
		{
			name: "rejects zero DB_PORT",
			env: map[string]string{
				"DB_HOST":     "10.20.0.3",
				"DB_PORT":     "0",
				"DB_NAME":     "reflection_read",
				"DB_USER":     "app_user",
				"DB_PASSWORD": "secret",
			},
			wantErr: "DB_PORT",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			got, err := db.ResolveDatabaseURL(func(key string) string {
				return tc.env[key]
			})
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("ResolveDatabaseURL() error = %v, want error containing %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("ResolveDatabaseURL() unexpected error: %v", err)
			}
			if tc.wantEmpty {
				if got != "" {
					t.Fatalf("ResolveDatabaseURL() = %q, want empty string", got)
				}
				return
			}
			if tc.wantExact != "" {
				if got != tc.wantExact {
					t.Fatalf("ResolveDatabaseURL() = %q, want %q", got, tc.wantExact)
				}
				return
			}

			parsedURL, err := url.Parse(got)
			if err != nil {
				t.Fatalf("url.Parse(%q) failed: %v", got, err)
			}
			if sslMode := parsedURL.Query().Get("sslmode"); sslMode != tc.wantSSLMode {
				t.Fatalf("sslmode = %q, want %q", sslMode, tc.wantSSLMode)
			}

			pgxCfg, err := pgx.ParseConfig(got)
			if err != nil {
				t.Fatalf("pgx.ParseConfig(%q) failed: %v", got, err)
			}
			if pgxCfg.Host != tc.wantHost {
				t.Fatalf("Host = %q, want %q", pgxCfg.Host, tc.wantHost)
			}
			if pgxCfg.Port != tc.wantPort {
				t.Fatalf("Port = %d, want %d", pgxCfg.Port, tc.wantPort)
			}
			if pgxCfg.Database != tc.wantDatabase {
				t.Fatalf("Database = %q, want %q", pgxCfg.Database, tc.wantDatabase)
			}
			if pgxCfg.User != tc.wantUser {
				t.Fatalf("User = %q, want %q", pgxCfg.User, tc.wantUser)
			}
			if pgxCfg.Password != tc.wantPassword {
				t.Fatalf("Password = %q, want %q", pgxCfg.Password, tc.wantPassword)
			}
			if (pgxCfg.TLSConfig != nil) != tc.wantTLS {
				t.Fatalf("TLS enabled = %v, want %v", pgxCfg.TLSConfig != nil, tc.wantTLS)
			}
		})
	}
}
