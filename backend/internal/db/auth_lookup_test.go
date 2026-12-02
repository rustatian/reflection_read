package db_test

import (
	"crypto/sha256"
	"testing"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

func TestAuthLookupPolicies(t *testing.T) {
	appPool := openAppPoolWithMigrations(t)

	tenantA := seedTenantFixture(t, appPool, "lookup-a")
	tenantB := seedTenantFixture(t, appPool, "lookup-b")

	ctx := t.Context()

	tokenA := sha256.Sum256([]byte("refresh-token-a-" + tenantA.userID.String()))
	tokenB := sha256.Sum256([]byte("refresh-token-b-" + tenantB.userID.String()))

	err := db.WithTenantTx(ctx, appPool, tenantA.userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx,
			"INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, $5)",
			uuid.NewV7().String(), tenantA.userID.String(), uuid.NewV7().String(), tokenA[:], time.Now().Add(time.Hour),
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed session A: %v", err)
	}

	err = db.WithTenantTx(ctx, appPool, tenantB.userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx,
			"INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, $5)",
			uuid.NewV7().String(), tenantB.userID.String(), uuid.NewV7().String(), tokenB[:], time.Now().Add(time.Hour),
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed session B: %v", err)
	}

	identityCases := []struct {
		name      string
		provider  string
		sub       string
		wantFound bool
		wantUser  uuid.UUID
	}{
		{
			name:      "resolves tenant A by exact provider and sub",
			provider:  "apple",
			sub:       "sub-" + tenantA.userID.String(),
			wantFound: true,
			wantUser:  tenantA.userID,
		},
		{
			name:      "resolves tenant B by exact provider and sub",
			provider:  "apple",
			sub:       "sub-" + tenantB.userID.String(),
			wantFound: true,
			wantUser:  tenantB.userID,
		},
		{
			name:      "returns not found for mismatched provider",
			provider:  "google",
			sub:       "sub-" + tenantA.userID.String(),
			wantFound: false,
		},
		{
			name:      "returns not found for unknown subject",
			provider:  "apple",
			sub:       "sub-unknown",
			wantFound: false,
		},
	}

	for _, tc := range identityCases {
		t.Run("identity/"+tc.name, func(t *testing.T) {
			gotUser, found, err := db.LookupIdentityUser(t.Context(), appPool, tc.provider, tc.sub)
			if err != nil {
				t.Fatalf("LookupIdentityUser failed: %v", err)
			}
			if found != tc.wantFound {
				t.Fatalf("found = %v, want %v", found, tc.wantFound)
			}
			if gotUser != tc.wantUser {
				t.Fatalf("user = %s, want %s", gotUser, tc.wantUser)
			}
		})
	}

	sessionCases := []struct {
		name      string
		hash      []byte
		wantFound bool
		wantUser  uuid.UUID
	}{
		{
			name:      "resolves tenant A by exact refresh token hash",
			hash:      tokenA[:],
			wantFound: true,
			wantUser:  tenantA.userID,
		},
		{
			name:      "resolves tenant B by exact refresh token hash",
			hash:      tokenB[:],
			wantFound: true,
			wantUser:  tenantB.userID,
		},
		{
			name:      "returns not found for unknown hash",
			hash:      []byte("not-a-real-token-hash"),
			wantFound: false,
		},
	}

	for _, tc := range sessionCases {
		t.Run("session/"+tc.name, func(t *testing.T) {
			gotUser, found, err := db.LookupSessionUser(t.Context(), appPool, tc.hash)
			if err != nil {
				t.Fatalf("LookupSessionUser failed: %v", err)
			}
			if found != tc.wantFound {
				t.Fatalf("found = %v, want %v", found, tc.wantFound)
			}
			if gotUser != tc.wantUser {
				t.Fatalf("user = %s, want %s", gotUser, tc.wantUser)
			}
		})
	}

	t.Run("lookup settings do not leak to unscoped queries", func(t *testing.T) {
		var identityCount, sessionCount int
		if err := appPool.QueryRow(t.Context(), "SELECT count(*) FROM user_identities").Scan(&identityCount); err != nil {
			t.Fatalf("count user_identities: %v", err)
		}
		if err := appPool.QueryRow(t.Context(), "SELECT count(*) FROM user_sessions").Scan(&sessionCount); err != nil {
			t.Fatalf("count user_sessions: %v", err)
		}
		if identityCount != 0 || sessionCount != 0 {
			t.Fatalf("unscoped counts = (%d, %d), want (0, 0)", identityCount, sessionCount)
		}
	})
}
