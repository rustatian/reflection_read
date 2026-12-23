package db_test

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"os"
	"sync"
	"testing"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
)

var (
	migrateOnce sync.Once
	migrateErr  error
)

func migratorURL() string {
	return cmp.Or(os.Getenv("MIGRATOR_DATABASE_URL"), defaultMigratorURL)
}

func openAppPoolWithMigrations(t *testing.T) *pgxpool.Pool {
	t.Helper()

	migrateOnce.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		migrateErr = db.Migrate(ctx, migratorURL())
	})
	if migrateErr != nil {
		t.Fatalf("db.Migrate failed: %v", migrateErr)
	}

	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	pool, err := db.Open(t.Context(), appDSN)
	if err != nil {
		t.Fatalf("db.Open as app_user failed: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

func assertPGCode(t *testing.T, err error, wantCode string) {
	t.Helper()

	if err == nil {
		t.Fatalf("expected PostgreSQL error code %s, got nil", wantCode)
	}
	pgErr, ok := errors.AsType[*pgconn.PgError](err)
	if !ok {
		t.Fatalf("expected *pgconn.PgError with code %s, got %T: %v", wantCode, err, err)
	}
	if pgErr.Code != wantCode {
		t.Fatalf("pg error code = %q, want %q (message: %s)", pgErr.Code, wantCode, pgErr.Message)
	}
}

func TestMigrateAndRoleIsolation(t *testing.T) {
	ctx := t.Context()

	// Re-running migrations confirms idempotency on an already-migrated database.
	if err := db.Migrate(ctx, migratorURL()); err != nil {
		t.Fatalf("first db.Migrate failed: %v", err)
	}
	if err := db.Migrate(ctx, migratorURL()); err != nil {
		t.Fatalf("second db.Migrate failed: %v", err)
	}

	appPool := openAppPoolWithMigrations(t)

	var isSuper, bypassRLS bool
	err := appPool.QueryRow(ctx,
		"SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user",
	).Scan(&isSuper, &bypassRLS)
	if err != nil {
		t.Fatalf("query app_user role attributes: %v", err)
	}
	if isSuper {
		t.Fatal("app_user must not be a superuser")
	}
	if bypassRLS {
		t.Fatal("app_user must have NOBYPASSRLS")
	}

	// app_user must not be allowed to tamper with migration version tracking.
	_, err = appPool.Exec(ctx, "DELETE FROM goose_db_version")
	assertPGCode(t, err, "42501")
}

func TestWithTenantTxBehavior(t *testing.T) {
	appPool := openAppPoolWithMigrations(t)

	tests := []struct {
		name string
		run  func(t *testing.T)
	}{
		{
			name: "rejects nil tenant UUID before opening transaction",
			run: func(t *testing.T) {
				called := false
				err := db.WithTenantTx(t.Context(), appPool, uuid.Nil(), func(pgx.Tx) error {
					called = true
					return nil
				})
				if !errors.Is(err, db.ErrInvalidTenantID) {
					t.Fatalf("err = %v, want %v", err, db.ErrInvalidTenantID)
				}
				if called {
					t.Fatal("callback must not run for nil tenant ID")
				}
			},
		},
		{
			name: "rolls back writes when callback returns an error",
			run: func(t *testing.T) {
				tenantID := uuid.NewV7()
				errBoom := errors.New("abort tx")

				err := db.WithTenantTx(t.Context(), appPool, tenantID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(t.Context(), "INSERT INTO users (id) VALUES ($1)", tenantID.String()); err != nil {
						return err
					}
					return errBoom
				})
				if !errors.Is(err, errBoom) {
					t.Fatalf("err = %v, want %v", err, errBoom)
				}

				var count int
				err = db.WithTenantTx(t.Context(), appPool, tenantID, func(tx pgx.Tx) error {
					return tx.QueryRow(t.Context(), "SELECT count(*) FROM users").Scan(&count)
				})
				if err != nil {
					t.Fatalf("verify rollback: %v", err)
				}
				if count != 0 {
					t.Fatalf("users count = %d, want 0 after rollback", count)
				}
			},
		},
		{
			name: "rolls back cleanly when request context is canceled mid-transaction",
			run: func(t *testing.T) {
				tenantID := uuid.NewV7()
				reqCtx, cancel := context.WithCancel(t.Context())

				err := db.WithTenantTx(reqCtx, appPool, tenantID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(reqCtx, "INSERT INTO users (id) VALUES ($1)", tenantID.String()); err != nil {
						return err
					}
					cancel()
					return reqCtx.Err()
				})
				if !errors.Is(err, context.Canceled) {
					t.Fatalf("err = %v, want %v", err, context.Canceled)
				}

				var count int
				err = db.WithTenantTx(t.Context(), appPool, tenantID, func(tx pgx.Tx) error {
					return tx.QueryRow(t.Context(), "SELECT count(*) FROM users").Scan(&count)
				})
				if err != nil {
					t.Fatalf("verify rollback after cancel: %v", err)
				}
				if count != 0 {
					t.Fatalf("users count = %d, want 0 after canceled transaction", count)
				}
			},
		},
		{
			name: "snapshot transaction rejects writes and preserves repeatable read isolation",
			run: func(t *testing.T) {
				f := seedTenantFixture(t, appPool, "snapshot-iso")
				ctx := t.Context()

				err := db.WithTenantSnapshotTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					_, execErr := tx.Exec(ctx, "UPDATE users SET ai_consent_version = 'forbidden' WHERE id = $1", f.userID.String())
					return execErr
				})
				assertPGCode(t, err, "25006")

				// A read-only REPEATABLE READ snapshot must not see writes committed after its first query.
				var beforeVer, afterVer *string
				err = db.WithTenantSnapshotTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					if err := tx.QueryRow(ctx, "SELECT ai_consent_version FROM users WHERE id = $1", f.userID.String()).Scan(&beforeVer); err != nil {
						return err
					}
					if err := db.WithTenantWriteTx(ctx, appPool, f.userID, func(wtx pgx.Tx) error {
						_, execErr := wtx.Exec(ctx, "UPDATE users SET ai_consent_version = 'updated-concurrently' WHERE id = $1", f.userID.String())
						return execErr
					}); err != nil {
						return err
					}
					return tx.QueryRow(ctx, "SELECT ai_consent_version FROM users WHERE id = $1", f.userID.String()).Scan(&afterVer)
				})
				if err != nil {
					t.Fatalf("verify repeatable read snapshot: %v", err)
				}
				if beforeVer == nil || afterVer == nil || *beforeVer != "snapshot-iso" || *afterVer != "snapshot-iso" {
					t.Fatalf("snapshot read versions = (%v, %v), want (%q, %q)", beforeVer, afterVer, "snapshot-iso", "snapshot-iso")
				}
			},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, tc.run)
	}
}

type tenantFixture struct {
	userID   uuid.UUID
	recordID uuid.UUID
	blobID   uuid.UUID
}

func seedTenantFixture(t *testing.T, pool *pgxpool.Pool, label string) tenantFixture {
	t.Helper()

	f := tenantFixture{
		userID:   uuid.NewV7(),
		recordID: uuid.NewV7(),
		blobID:   uuid.NewV7(),
	}

	salt := bytes.Repeat([]byte{0x11}, 32)
	wrappedKey := bytes.Repeat([]byte{0x22}, 61)
	recordCT := bytes.Repeat([]byte{0x33}, 80)

	err := db.WithTenantTx(t.Context(), pool, f.userID, func(tx pgx.Tx) error {
		ctx := t.Context()
		stmts := []struct {
			sql  string
			args []any
		}{
			{
				sql:  "INSERT INTO users (id, ai_consent_version) VALUES ($1, $2)",
				args: []any{f.userID.String(), label},
			},
			{
				sql:  "INSERT INTO user_identities (id, user_id, provider, provider_sub) VALUES ($1, $2, 'apple', $3)",
				args: []any{uuid.NewV7().String(), f.userID.String(), "sub-" + f.userID.String()},
			},
			{
				sql:  "INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, $5)",
				args: []any{uuid.NewV7().String(), f.userID.String(), uuid.NewV7().String(), []byte("hash-" + f.userID.String()), time.Now().Add(time.Hour)},
			},
			{
				sql:  "INSERT INTO user_vaults (user_id, vault_version, kdf_id, recovery_salt, wrapped_master_key, recovery_key_version) VALUES ($1, 1, 'hkdf-sha256-v1', $2, $3, 1)",
				args: []any{f.userID.String(), salt, wrappedKey},
			},
			{
				sql:  "INSERT INTO encrypted_records (user_id, record_id, version, ciphertext) VALUES ($1, $2, 1, $3)",
				args: []any{f.userID.String(), f.recordID.String(), recordCT},
			},
			{
				sql:  "INSERT INTO encrypted_blobs (user_id, blob_id, object_key, size_bytes, status) VALUES ($1, $2, $3, 256, 'ready')",
				args: []any{f.userID.String(), f.blobID.String(), "users/" + f.userID.String() + "/blobs/" + f.blobID.String() + ".enc"},
			},
			{
				sql:  "INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'free', 'active')",
				args: []any{f.userID.String()},
			},
			{
				sql:  "INSERT INTO iap_events (event_id, user_id, event_type, payload) VALUES ($1, $2, 'INITIAL_PURCHASE', '{}'::jsonb)",
				args: []any{"evt-" + uuid.NewV7().String(), f.userID.String()},
			},
			{
				sql:  "INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model) VALUES ($1, $2, $3, 'reflect', 'gemini-4-hydrogen')",
				args: []any{uuid.NewV7().String(), f.userID.String(), "ledger-" + f.userID.String()},
			},
			{
				sql:  "INSERT INTO usage_reservations (id, user_id, operation, expires_at) VALUES ($1, $2, 'reflect', $3)",
				args: []any{uuid.NewV7().String(), f.userID.String(), time.Now().Add(time.Minute)},
			},
			{
				sql:  "INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version) VALUES ($1, $2, 'ai_processing', 'granted', '2026-12-v1')",
				args: []any{uuid.NewV7().String(), f.userID.String()},
			},
		}

		for _, s := range stmts {
			if _, err := tx.Exec(ctx, s.sql, s.args...); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("seed fixture %s: %v", label, err)
	}

	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanupCtx, pool, f.userID, func(tx pgx.Tx) error {
			_, err := tx.Exec(cleanupCtx, "DELETE FROM users")
			return err
		})
	})

	return f
}

func TestRowLevelSecurityIsolation(t *testing.T) {
	appPool := openAppPoolWithMigrations(t)

	tenantA := seedTenantFixture(t, appPool, "tenant-a")
	tenantB := seedTenantFixture(t, appPool, "tenant-b")

	forgedSalt := bytes.Repeat([]byte{0x99}, 32)
	forgedKey := bytes.Repeat([]byte{0x88}, 61)
	forgedCT := bytes.Repeat([]byte{0x77}, 80)

	// Table covers every tenant-owned table for read, cross-tenant insert, update, and delete without WHERE user_id.
	tests := []struct {
		name               string
		table              string
		crossInsertSQL     string
		crossInsertArgs    []any
		unfilteredUpdate   string
		unfilteredDelete   string
		checkTenantBIntact string
		wantBValue         string
	}{
		{
			name:               "user_consent_events",
			table:              "user_consent_events",
			crossInsertSQL:     "INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version) VALUES ($1, $2, 'ai_processing', 'revoked', 'forged')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String()},
			unfilteredDelete:   "DELETE FROM user_consent_events",
			checkTenantBIntact: "SELECT consent_version FROM user_consent_events",
			wantBValue:         "2026-12-v1",
		},
		{
			name:               "usage_reservations",
			table:              "usage_reservations",
			crossInsertSQL:     "INSERT INTO usage_reservations (id, user_id, operation, expires_at) VALUES ($1, $2, 'reflect', now())",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String()},
			unfilteredUpdate:   "UPDATE usage_reservations SET operation = 'insight'",
			unfilteredDelete:   "DELETE FROM usage_reservations",
			checkTenantBIntact: "SELECT operation FROM usage_reservations",
			wantBValue:         "reflect",
		},
		{
			name:               "usage_ledger",
			table:              "usage_ledger",
			crossInsertSQL:     "INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model) VALUES ($1, $2, $3, 'reflect', 'forged')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String(), "forged-" + uuid.NewV7().String()},
			unfilteredUpdate:   "UPDATE usage_ledger SET model = 'hijacked'",
			unfilteredDelete:   "DELETE FROM usage_ledger",
			checkTenantBIntact: "SELECT model FROM usage_ledger",
			wantBValue:         "gemini-4-hydrogen",
		},
		{
			name:               "iap_events",
			table:              "iap_events",
			crossInsertSQL:     "INSERT INTO iap_events (event_id, user_id, event_type, payload) VALUES ($1, $2, 'RENEWAL', '{}'::jsonb)",
			crossInsertArgs:    []any{"forged-" + uuid.NewV7().String(), tenantB.userID.String()},
			unfilteredUpdate:   "UPDATE iap_events SET event_type = 'HIJACKED'",
			unfilteredDelete:   "DELETE FROM iap_events",
			checkTenantBIntact: "SELECT event_type FROM iap_events",
			wantBValue:         "INITIAL_PURCHASE",
		},
		{
			name:               "entitlements",
			table:              "entitlements",
			crossInsertSQL:     "INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'pro', 'active')",
			crossInsertArgs:    []any{tenantB.userID.String()},
			unfilteredUpdate:   "UPDATE entitlements SET tier = 'pro'",
			unfilteredDelete:   "DELETE FROM entitlements",
			checkTenantBIntact: "SELECT tier FROM entitlements",
			wantBValue:         "free",
		},
		{
			name:               "encrypted_blobs",
			table:              "encrypted_blobs",
			crossInsertSQL:     "INSERT INTO encrypted_blobs (user_id, blob_id, object_key, size_bytes, status) VALUES ($1, $2, 'users/forged/blobs/x.enc', 128, 'ready')",
			crossInsertArgs:    []any{tenantB.userID.String(), uuid.NewV7().String()},
			unfilteredUpdate:   "UPDATE encrypted_blobs SET status = 'pending'",
			unfilteredDelete:   "DELETE FROM encrypted_blobs",
			checkTenantBIntact: "SELECT status FROM encrypted_blobs",
			wantBValue:         "ready",
		},
		{
			name:               "encrypted_records",
			table:              "encrypted_records",
			crossInsertSQL:     "INSERT INTO encrypted_records (user_id, record_id, version, ciphertext) VALUES ($1, $2, 1, $3)",
			crossInsertArgs:    []any{tenantB.userID.String(), uuid.NewV7().String(), forgedCT},
			unfilteredUpdate:   "UPDATE encrypted_records SET version = 99",
			unfilteredDelete:   "DELETE FROM encrypted_records",
			checkTenantBIntact: "SELECT version::text FROM encrypted_records",
			wantBValue:         "1",
		},
		{
			name:               "user_vaults",
			table:              "user_vaults",
			crossInsertSQL:     "INSERT INTO user_vaults (user_id, vault_version, kdf_id, recovery_salt, wrapped_master_key, recovery_key_version) VALUES ($1, 1, 'hkdf-sha256-v1', $2, $3, 1)",
			crossInsertArgs:    []any{tenantB.userID.String(), forgedSalt, forgedKey},
			unfilteredUpdate:   "UPDATE user_vaults SET recovery_key_version = 9",
			unfilteredDelete:   "DELETE FROM user_vaults",
			checkTenantBIntact: "SELECT recovery_key_version::text FROM user_vaults",
			wantBValue:         "1",
		},
		{
			name:               "user_sessions",
			table:              "user_sessions",
			crossInsertSQL:     "INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, now())",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String(), uuid.NewV7().String(), []byte("forged-" + uuid.NewV7().String())},
			unfilteredUpdate:   "UPDATE user_sessions SET revoked_at = now()",
			unfilteredDelete:   "DELETE FROM user_sessions",
			checkTenantBIntact: "SELECT CASE WHEN revoked_at IS NULL THEN 'active' ELSE 'revoked' END FROM user_sessions",
			wantBValue:         "active",
		},
		{
			name:               "user_identities",
			table:              "user_identities",
			crossInsertSQL:     "INSERT INTO user_identities (id, user_id, provider, provider_sub) VALUES ($1, $2, 'google', $3)",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String(), "forged-" + uuid.NewV7().String()},
			unfilteredUpdate:   "UPDATE user_identities SET encrypted_apple_refresh_token = E'\\\\xdeadbeef'",
			unfilteredDelete:   "DELETE FROM user_identities",
			checkTenantBIntact: "SELECT provider FROM user_identities",
			wantBValue:         "apple",
		},
		{
			name:               "users",
			table:              "users",
			crossInsertSQL:     "INSERT INTO users (id, ai_consent_version) VALUES ($1, 'forged')",
			crossInsertArgs:    []any{uuid.NewV7().String()},
			unfilteredUpdate:   "UPDATE users SET ai_consent_version = 'hijacked'",
			unfilteredDelete:   "DELETE FROM users",
			checkTenantBIntact: "SELECT ai_consent_version FROM users",
			wantBValue:         "tenant-b",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			ctx := t.Context()

			// Without SET LOCAL app.current_user_id, pooled queries must fail closed and return 0 rows.
			var unsetCount int
			if err := appPool.QueryRow(ctx, "SELECT count(*) FROM "+tc.table).Scan(&unsetCount); err != nil {
				t.Fatalf("unset tenant SELECT on %s: %v", tc.table, err)
			}
			if unsetCount != 0 {
				t.Fatalf("unset tenant SELECT count on %s = %d, want 0", tc.table, unsetCount)
			}

			// Tenant A sees only its own row without any WHERE clause.
			var seenA int
			err := db.WithTenantTx(ctx, appPool, tenantA.userID, func(tx pgx.Tx) error {
				return tx.QueryRow(ctx, "SELECT count(*) FROM "+tc.table).Scan(&seenA)
			})
			if err != nil {
				t.Fatalf("tenant A SELECT on %s: %v", tc.table, err)
			}
			if seenA != 1 {
				t.Fatalf("tenant A SELECT count on %s = %d, want 1", tc.table, seenA)
			}

			// Tenant A cannot insert a row belonging to Tenant B or another UUID.
			err = db.WithTenantTx(ctx, appPool, tenantA.userID, func(tx pgx.Tx) error {
				_, execErr := tx.Exec(ctx, tc.crossInsertSQL, tc.crossInsertArgs...)
				return execErr
			})
			assertPGCode(t, err, "42501")

			// Unfiltered UPDATE by Tenant A must affect only Tenant A's row.
			if tc.unfilteredUpdate != "" {
				var updated int64
				err = db.WithTenantTx(ctx, appPool, tenantA.userID, func(tx pgx.Tx) error {
					tag, execErr := tx.Exec(ctx, tc.unfilteredUpdate)
					updated = tag.RowsAffected()
					return execErr
				})
				if err != nil {
					t.Fatalf("tenant A UPDATE on %s: %v", tc.table, err)
				}
				if updated != 1 {
					t.Fatalf("tenant A UPDATE affected %d rows on %s, want 1", updated, tc.table)
				}
			}

			// Unfiltered DELETE by Tenant A must remove only Tenant A's row.
			var deleted int64
			err = db.WithTenantTx(ctx, appPool, tenantA.userID, func(tx pgx.Tx) error {
				tag, execErr := tx.Exec(ctx, tc.unfilteredDelete)
				deleted = tag.RowsAffected()
				return execErr
			})
			if err != nil {
				t.Fatalf("tenant A DELETE on %s: %v", tc.table, err)
			}
			if deleted != 1 {
				t.Fatalf("tenant A DELETE affected %d rows on %s, want 1", deleted, tc.table)
			}

			// Tenant B's row must remain completely intact.
			var gotB string
			err = db.WithTenantTx(ctx, appPool, tenantB.userID, func(tx pgx.Tx) error {
				return tx.QueryRow(ctx, tc.checkTenantBIntact).Scan(&gotB)
			})
			if err != nil {
				t.Fatalf("verify tenant B on %s: %v", tc.table, err)
			}
			if gotB != tc.wantBValue {
				t.Fatalf("tenant B value on %s = %q, want %q", tc.table, gotB, tc.wantBValue)
			}
		})
	}
}

func TestSyncSequenceAndSchemaConstraints(t *testing.T) {
	appPool := openAppPoolWithMigrations(t)

	t.Run("encrypted_records sync trigger advances sync_seq on update and tombstone", func(t *testing.T) {
		f := seedTenantFixture(t, appPool, "sync-trigger")
		ctx := t.Context()

		var seq1, seq2, seq3 int64
		var upd1, upd2 time.Time
		if err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx,
				"SELECT sync_seq, updated_at FROM encrypted_records WHERE record_id = $1",
				f.recordID.String(),
			).Scan(&seq1, &upd1)
		}); err != nil {
			t.Fatalf("read initial sync_seq: %v", err)
		}

		if err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx,
				"UPDATE encrypted_records SET version = 2, ciphertext = $2 WHERE record_id = $1 RETURNING sync_seq, updated_at",
				f.recordID.String(), bytes.Repeat([]byte{0x44}, 96),
			).Scan(&seq2, &upd2)
		}); err != nil {
			t.Fatalf("update encrypted_records: %v", err)
		}
		if seq2 <= seq1 {
			t.Fatalf("sync_seq after update = %d, want > %d", seq2, seq1)
		}
		if upd2.Before(upd1) {
			t.Fatalf("updated_at moved backward: %v < %v", upd2, upd1)
		}

		if err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx,
				"UPDATE encrypted_records SET version = 3, deleted_at = now() WHERE record_id = $1 RETURNING sync_seq",
				f.recordID.String(),
			).Scan(&seq3)
		}); err != nil {
			t.Fatalf("tombstone encrypted_records: %v", err)
		}
		if seq3 <= seq2 {
			t.Fatalf("sync_seq after tombstone = %d, want > %d", seq3, seq2)
		}
	})

	t.Run("encrypted_records and encrypted_blobs enforce ciphertext and size bounds", func(t *testing.T) {
		f := seedTenantFixture(t, appPool, "bounds")
		ctx := t.Context()

		err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				"INSERT INTO encrypted_records (user_id, record_id, version, ciphertext) VALUES ($1, $2, 1, $3)",
				f.userID.String(), uuid.NewV7().String(), []byte("too-short"),
			)
			return execErr
		})
		assertPGCode(t, err, "23514")

		err = db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				"INSERT INTO encrypted_blobs (user_id, blob_id, object_key, size_bytes, status) VALUES ($1, $2, 'users/x/blobs/y.enc', 10, 'pending')",
				f.userID.String(), uuid.NewV7().String(),
			)
			return execErr
		})
		assertPGCode(t, err, "23514")
	})

	t.Run("validates usage_ledger operation check and usage_reservations CHECK constraints", func(t *testing.T) {
		f := seedTenantFixture(t, appPool, "usage-checks")
		ctx := t.Context()

		var validated bool
		if err := appPool.QueryRow(ctx,
			"SELECT convalidated FROM pg_constraint WHERE conname = 'usage_ledger_operation_check'",
		).Scan(&validated); err != nil {
			t.Fatalf("query usage_ledger_operation_check convalidated: %v", err)
		}
		if !validated {
			t.Fatal("usage_ledger_operation_check convalidated = false, want true")
		}

		err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				"INSERT INTO usage_reservations (id, user_id, operation, audio_seconds, expires_at) VALUES ($1, $2, 'transcribe', -1, now() + interval '1 minute')",
				uuid.NewV7().String(), f.userID.String(),
			)
			return execErr
		})
		assertPGCode(t, err, "23514")

		err = db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				"INSERT INTO usage_reservations (id, user_id, operation, expires_at) VALUES ($1, $2, 'suggest_skills', now() + interval '1 minute')",
				uuid.NewV7().String(), f.userID.String(),
			)
			return execErr
		})
		assertPGCode(t, err, "23514")
	})

	t.Run("supports pg_trgm search on shared books_catalog", func(t *testing.T) {
		ctx := t.Context()
		catalogID := uuid.NewV7()
		t.Cleanup(func() {
			cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_, _ = appPool.Exec(cleanupCtx, "DELETE FROM books_catalog WHERE id = $1", catalogID.String())
		})

		_, err := appPool.Exec(ctx,
			"INSERT INTO books_catalog (id, title, author, suggested_skills) VALUES ($1, 'Give and Take', 'Adam Grant', ARRAY['Leadership', 'Collaboration'])",
			catalogID.String(),
		)
		if err != nil {
			t.Fatalf("insert books_catalog: %v", err)
		}

		var matchedTitle string
		err = appPool.QueryRow(ctx,
			"SELECT title FROM books_catalog WHERE title % 'Give and Tak' AND id = $1",
			catalogID.String(),
		).Scan(&matchedTitle)
		if err != nil {
			t.Fatalf("pg_trgm search on books_catalog: %v", err)
		}
		if matchedTitle != "Give and Take" {
			t.Fatalf("matchedTitle = %q, want %q", matchedTitle, "Give and Take")
		}
	})

	t.Run("hard deleting users cascades to all child tenant tables", func(t *testing.T) {
		f := seedTenantFixture(t, appPool, "cascade-delete")
		ctx := t.Context()

		err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "DELETE FROM users"); err != nil {
				return err
			}
			for _, tbl := range []string{
				"user_identities",
				"user_sessions",
				"user_vaults",
				"encrypted_records",
				"encrypted_blobs",
				"entitlements",
				"iap_events",
				"usage_ledger",
				"usage_reservations",
				"user_consent_events",
			} {
				var n int
				if err := tx.QueryRow(ctx, "SELECT count(*) FROM "+tbl).Scan(&n); err != nil {
					return err
				}
				if n != 0 {
					t.Fatalf("%s count = %d after user delete, want 0", tbl, n)
				}
			}
			return nil
		})
		if err != nil {
			t.Fatalf("cascade delete check: %v", err)
		}
	})
}
