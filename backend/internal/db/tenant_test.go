package db_test

import (
	"cmp"
	"context"
	"errors"
	"os"
	"strings"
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
					if _, err := tx.Exec(t.Context(),
						"INSERT INTO users (id, display_name) VALUES ($1, $2)",
						tenantID.String(), "Rollback User",
					); err != nil {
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
					if _, err := tx.Exec(reqCtx,
						"INSERT INTO users (id, display_name) VALUES ($1, $2)",
						tenantID.String(), "Canceled User",
					); err != nil {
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
					_, execErr := tx.Exec(ctx, "UPDATE users SET display_name = 'forbidden' WHERE id = $1", f.userID.String())
					return execErr
				})
				assertPGCode(t, err, "25006")

				// A read-only REPEATABLE READ snapshot must not see writes committed after its first query.
				var beforeName, afterName string
				err = db.WithTenantSnapshotTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					if err := tx.QueryRow(ctx, "SELECT display_name FROM users WHERE id = $1", f.userID.String()).Scan(&beforeName); err != nil {
						return err
					}
					if err := db.WithTenantWriteTx(ctx, appPool, f.userID, func(wtx pgx.Tx) error {
						_, execErr := wtx.Exec(ctx, "UPDATE users SET display_name = 'updated-concurrently' WHERE id = $1", f.userID.String())
						return execErr
					}); err != nil {
						return err
					}
					return tx.QueryRow(ctx, "SELECT display_name FROM users WHERE id = $1", f.userID.String()).Scan(&afterName)
				})
				if err != nil {
					t.Fatalf("verify repeatable read snapshot: %v", err)
				}
				if beforeName != "snapshot-iso" || afterName != "snapshot-iso" {
					t.Fatalf("snapshot read names = (%q, %q), want (%q, %q)", beforeName, afterName, "snapshot-iso", "snapshot-iso")
				}
			},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, tc.run)
	}
}

type tenantFixture struct {
	userID       uuid.UUID
	bookID       uuid.UUID
	skillID      uuid.UUID
	noteID       uuid.UUID
	reflectionID uuid.UUID
	actionID     uuid.UUID
	snapshotID   uuid.UUID
}

func seedTenantFixture(t *testing.T, pool *pgxpool.Pool, label string) tenantFixture {
	t.Helper()

	f := tenantFixture{
		userID:       uuid.NewV7(),
		bookID:       uuid.NewV7(),
		skillID:      uuid.NewV7(),
		noteID:       uuid.NewV7(),
		reflectionID: uuid.NewV7(),
		actionID:     uuid.NewV7(),
		snapshotID:   uuid.NewV7(),
	}

	err := db.WithTenantTx(t.Context(), pool, f.userID, func(tx pgx.Tx) error {
		ctx := t.Context()
		stmts := []struct {
			sql  string
			args []any
		}{
			{
				sql:  "INSERT INTO users (id, display_name) VALUES ($1, $2)",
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
				sql:  "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, $3, 'Adam Grant', 'reading')",
				args: []any{f.bookID.String(), f.userID.String(), "Book " + label},
			},
			{
				sql:  "INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, 'Leadership')",
				args: []any{f.skillID.String(), f.userID.String()},
			},
			{
				sql:  "INSERT INTO user_book_skills (user_id, user_book_id, user_skill_id) VALUES ($1, $2, $3)",
				args: []any{f.userID.String(), f.bookID.String(), f.skillID.String()},
			},
			{
				sql:  "INSERT INTO user_focus_skills (user_id, user_skill_id) VALUES ($1, $2)",
				args: []any{f.userID.String(), f.skillID.String()},
			},
			{
				sql:  "INSERT INTO notes (id, user_id, user_book_id, kind, content) VALUES ($1, $2, $3, 'text', $4)",
				args: []any{f.noteID.String(), f.userID.String(), f.bookID.String(), "Note " + label},
			},
			{
				sql:  "INSERT INTO reflections (id, user_id, user_book_id, version, status, summary_short) VALUES ($1, $2, $3, 1, 'ready', $4)",
				args: []any{f.reflectionID.String(), f.userID.String(), f.bookID.String(), "Summary " + label},
			},
			{
				sql:  "INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text) VALUES ($1, $2, $3, $4, $5)",
				args: []any{f.actionID.String(), f.userID.String(), f.bookID.String(), f.reflectionID.String(), "Action " + label},
			},
			{
				sql:  "INSERT INTO insight_snapshots (id, user_id, period, status, key_insight) VALUES ($1, $2, 'year', 'ready', $3)",
				args: []any{f.snapshotID.String(), f.userID.String(), "Insight " + label},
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
				sql:  "INSERT INTO idempotency_keys (user_id, idempotency_key, procedure, request_hash, response_payload, expires_at) VALUES ($1, $2, '/reflectionread.v1.LibraryService/AddBook', $3, $4, $5)",
				args: []any{f.userID.String(), "idem-key-" + f.userID.String(), []byte("reqhash"), []byte("resp-" + label), time.Now().Add(time.Hour)},
			},
			{
				sql:  "INSERT INTO user_keys (user_id, wrapped_dek, kms_key_version) VALUES ($1, $2, 'v1')",
				args: []any{f.userID.String(), []byte("wrapped-dek-" + label)},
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

	// Verify composite tenant foreign keys block Tenant A from referencing Tenant B's rows under its own user_id.
	t.Run("composite foreign keys reject cross-tenant parent references", func(t *testing.T) {
		err := db.WithTenantTx(t.Context(), appPool, tenantA.userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(t.Context(),
				"INSERT INTO notes (id, user_id, user_book_id, kind, content) VALUES ($1, $2, $3, 'text', 'cross-link')",
				uuid.NewV7().String(), tenantA.userID.String(), tenantB.bookID.String(),
			)
			return execErr
		})
		assertPGCode(t, err, "23503")
	})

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
			name:               "user_keys",
			table:              "user_keys",
			crossInsertSQL:     "INSERT INTO user_keys (user_id, wrapped_dek, kms_key_version) VALUES ($1, $2, 'forged')",
			crossInsertArgs:    []any{tenantB.userID.String(), []byte("forged-dek")},
			unfilteredUpdate:   "UPDATE user_keys SET kms_key_version = 'hijacked'",
			unfilteredDelete:   "DELETE FROM user_keys",
			checkTenantBIntact: "SELECT kms_key_version FROM user_keys",
			wantBValue:         "v1",
		},
		{
			name:               "idempotency_keys",
			table:              "idempotency_keys",
			crossInsertSQL:     "INSERT INTO idempotency_keys (user_id, idempotency_key, procedure, request_hash, response_payload, expires_at) VALUES ($1, $2, '/reflectionread.v1.LibraryService/AddBook', $3, $4, now())",
			crossInsertArgs:    []any{tenantB.userID.String(), "forged-key-" + uuid.NewV7().String(), []byte("h"), []byte("p")},
			unfilteredUpdate:   "UPDATE idempotency_keys SET procedure = '/hijacked'",
			unfilteredDelete:   "DELETE FROM idempotency_keys",
			checkTenantBIntact: "SELECT procedure FROM idempotency_keys",
			wantBValue:         "/reflectionread.v1.LibraryService/AddBook",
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
			name:               "insight_snapshots",
			table:              "insight_snapshots",
			crossInsertSQL:     "INSERT INTO insight_snapshots (id, user_id, period, status) VALUES ($1, $2, '3m', 'ready')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String()},
			unfilteredUpdate:   "UPDATE insight_snapshots SET key_insight = 'hijacked'",
			unfilteredDelete:   "DELETE FROM insight_snapshots",
			checkTenantBIntact: "SELECT key_insight FROM insight_snapshots",
			wantBValue:         "Insight tenant-b",
		},
		{
			name:               "reflection_actions",
			table:              "reflection_actions",
			crossInsertSQL:     "INSERT INTO reflection_actions (id, user_id, user_book_id, text) VALUES ($1, $2, $3, 'forged')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String(), tenantB.bookID.String()},
			unfilteredUpdate:   "UPDATE reflection_actions SET text = 'hijacked'",
			unfilteredDelete:   "DELETE FROM reflection_actions",
			checkTenantBIntact: "SELECT text FROM reflection_actions",
			wantBValue:         "Action tenant-b",
		},
		{
			name:               "reflections",
			table:              "reflections",
			crossInsertSQL:     "INSERT INTO reflections (id, user_id, user_book_id, version, status) VALUES ($1, $2, $3, 2, 'ready')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String(), tenantB.bookID.String()},
			unfilteredUpdate:   "UPDATE reflections SET summary_short = 'hijacked'",
			unfilteredDelete:   "DELETE FROM reflections",
			checkTenantBIntact: "SELECT summary_short FROM reflections",
			wantBValue:         "Summary tenant-b",
		},
		{
			name:               "notes",
			table:              "notes",
			crossInsertSQL:     "INSERT INTO notes (id, user_id, user_book_id, kind, content) VALUES ($1, $2, $3, 'text', 'forged')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String(), tenantB.bookID.String()},
			unfilteredUpdate:   "UPDATE notes SET content = 'hijacked'",
			unfilteredDelete:   "DELETE FROM notes",
			checkTenantBIntact: "SELECT content FROM notes",
			wantBValue:         "Note tenant-b",
		},
		{
			name:               "user_focus_skills",
			table:              "user_focus_skills",
			crossInsertSQL:     "INSERT INTO user_focus_skills (user_id, user_skill_id) VALUES ($1, $2)",
			crossInsertArgs:    []any{tenantB.userID.String(), tenantB.skillID.String()},
			unfilteredDelete:   "DELETE FROM user_focus_skills",
			checkTenantBIntact: "SELECT count(*)::text FROM user_focus_skills",
			wantBValue:         "1",
		},
		{
			name:               "user_book_skills",
			table:              "user_book_skills",
			crossInsertSQL:     "INSERT INTO user_book_skills (user_id, user_book_id, user_skill_id) VALUES ($1, $2, $3)",
			crossInsertArgs:    []any{tenantB.userID.String(), tenantB.bookID.String(), tenantB.skillID.String()},
			unfilteredDelete:   "DELETE FROM user_book_skills",
			checkTenantBIntact: "SELECT count(*)::text FROM user_book_skills",
			wantBValue:         "1",
		},
		{
			name:               "user_skills",
			table:              "user_skills",
			crossInsertSQL:     "INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, 'Forged')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String()},
			unfilteredUpdate:   "UPDATE user_skills SET name = 'Hijacked'",
			unfilteredDelete:   "DELETE FROM user_skills",
			checkTenantBIntact: "SELECT name FROM user_skills",
			wantBValue:         "Leadership",
		},
		{
			name:               "user_books",
			table:              "user_books",
			crossInsertSQL:     "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Forged', 'Author', 'reading')",
			crossInsertArgs:    []any{uuid.NewV7().String(), tenantB.userID.String()},
			unfilteredUpdate:   "UPDATE user_books SET title = 'Hijacked'",
			unfilteredDelete:   "DELETE FROM user_books",
			checkTenantBIntact: "SELECT title FROM user_books",
			wantBValue:         "Book tenant-b",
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
			unfilteredUpdate:   "UPDATE user_identities SET email = 'hijacked@example.com'",
			unfilteredDelete:   "DELETE FROM user_identities",
			checkTenantBIntact: "SELECT coalesce(email, 'none') FROM user_identities",
			wantBValue:         "none",
		},
		{
			name:               "users",
			table:              "users",
			crossInsertSQL:     "INSERT INTO users (id, display_name) VALUES ($1, 'Forged')",
			crossInsertArgs:    []any{uuid.NewV7().String()},
			unfilteredUpdate:   "UPDATE users SET display_name = 'Hijacked'",
			unfilteredDelete:   "DELETE FROM users",
			checkTenantBIntact: "SELECT display_name FROM users",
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

	syncTables := []struct {
		name      string
		selectSQL string
		updateSQL string
		deleteSQL string
		id        func(tenantFixture) uuid.UUID
	}{
		{
			name:      "user_books sync trigger",
			selectSQL: "SELECT sync_seq, updated_at FROM user_books WHERE id = $1",
			updateSQL: "UPDATE user_books SET current_page = 42 WHERE id = $1 RETURNING sync_seq, updated_at",
			deleteSQL: "UPDATE user_books SET deleted_at = now() WHERE id = $1 RETURNING sync_seq",
			id:        func(f tenantFixture) uuid.UUID { return f.bookID },
		},
		{
			name:      "user_skills sync trigger",
			selectSQL: "SELECT sync_seq, updated_at FROM user_skills WHERE id = $1",
			updateSQL: "UPDATE user_skills SET name = 'Strategy' WHERE id = $1 RETURNING sync_seq, updated_at",
			deleteSQL: "UPDATE user_skills SET deleted_at = now() WHERE id = $1 RETURNING sync_seq",
			id:        func(f tenantFixture) uuid.UUID { return f.skillID },
		},
		{
			name:      "notes sync trigger",
			selectSQL: "SELECT sync_seq, updated_at FROM notes WHERE id = $1",
			updateSQL: "UPDATE notes SET content = 'Updated note' WHERE id = $1 RETURNING sync_seq, updated_at",
			deleteSQL: "UPDATE notes SET deleted_at = now() WHERE id = $1 RETURNING sync_seq",
			id:        func(f tenantFixture) uuid.UUID { return f.noteID },
		},
		{
			name:      "reflections sync trigger",
			selectSQL: "SELECT sync_seq, updated_at FROM reflections WHERE id = $1",
			updateSQL: "UPDATE reflections SET summary_short = 'Updated' WHERE id = $1 RETURNING sync_seq, updated_at",
			deleteSQL: "UPDATE reflections SET deleted_at = now() WHERE id = $1 RETURNING sync_seq",
			id:        func(f tenantFixture) uuid.UUID { return f.reflectionID },
		},
		{
			name:      "reflection_actions sync trigger",
			selectSQL: "SELECT sync_seq, updated_at FROM reflection_actions WHERE id = $1",
			updateSQL: "UPDATE reflection_actions SET is_completed = true WHERE id = $1 RETURNING sync_seq, updated_at",
			deleteSQL: "UPDATE reflection_actions SET deleted_at = now() WHERE id = $1 RETURNING sync_seq",
			id:        func(f tenantFixture) uuid.UUID { return f.actionID },
		},
		{
			name:      "insight_snapshots sync trigger",
			selectSQL: "SELECT sync_seq, updated_at FROM insight_snapshots WHERE id = $1",
			updateSQL: "UPDATE insight_snapshots SET key_insight = 'Updated' WHERE id = $1 RETURNING sync_seq, updated_at",
			deleteSQL: "UPDATE insight_snapshots SET deleted_at = now() WHERE id = $1 RETURNING sync_seq",
			id:        func(f tenantFixture) uuid.UUID { return f.snapshotID },
		},
	}

	for _, tc := range syncTables {
		t.Run(tc.name, func(t *testing.T) {
			f := seedTenantFixture(t, appPool, tc.name)
			ctx := t.Context()
			rowID := tc.id(f).String()

			var seq1, seq2, seq3 int64
			var upd1, upd2 time.Time

			err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
				return tx.QueryRow(ctx, tc.selectSQL, rowID).Scan(&seq1, &upd1)
			})
			if err != nil {
				t.Fatalf("read initial sync_seq: %v", err)
			}

			err = db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
				return tx.QueryRow(ctx, tc.updateSQL, rowID).Scan(&seq2, &upd2)
			})
			if err != nil {
				t.Fatalf("update row: %v", err)
			}
			if seq2 <= seq1 {
				t.Fatalf("sync_seq after update = %d, want > %d", seq2, seq1)
			}
			if upd2.Before(upd1) {
				t.Fatalf("updated_at moved backward: %v < %v", upd2, upd1)
			}

			err = db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
				return tx.QueryRow(ctx, tc.deleteSQL, rowID).Scan(&seq3)
			})
			if err != nil {
				t.Fatalf("soft-delete row: %v", err)
			}
			if seq3 <= seq2 {
				t.Fatalf("sync_seq after soft delete = %d, want > %d", seq3, seq2)
			}
		})
	}

	constraintCases := []struct {
		name string
		run  func(t *testing.T)
	}{
		{
			name: "book skill changes advance user_books.sync_seq",
			run: func(t *testing.T) {
				f := seedTenantFixture(t, appPool, "book-skills-sync")
				ctx := t.Context()

				var beforeSeq, afterSeq int64
				err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					if err := tx.QueryRow(ctx, "SELECT sync_seq FROM user_books WHERE id = $1", f.bookID.String()).Scan(&beforeSeq); err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, "DELETE FROM user_book_skills WHERE user_book_id = $1 AND user_skill_id = $2", f.bookID.String(), f.skillID.String()); err != nil {
						return err
					}
					return tx.QueryRow(ctx, "SELECT sync_seq FROM user_books WHERE id = $1", f.bookID.String()).Scan(&afterSeq)
				})
				if err != nil {
					t.Fatalf("verify book skill sync bump: %v", err)
				}
				if afterSeq <= beforeSeq {
					t.Fatalf("user_books.sync_seq = %d after skill removal, want > %d", afterSeq, beforeSeq)
				}
			},
		},
		{
			name: "enforces case-insensitive unique active skill names while allowing re-creation after soft delete",
			run: func(t *testing.T) {
				f := seedTenantFixture(t, appPool, "skills-uniq")
				ctx := t.Context()

				err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					_, execErr := tx.Exec(ctx,
						"INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, 'leadership')",
						uuid.NewV7().String(), f.userID.String(),
					)
					return execErr
				})
				assertPGCode(t, err, "23505")

				// Soft-deleting the original skill lets an offline client create a new UUIDv7 row with the same name.
				err = db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "UPDATE user_skills SET deleted_at = now() WHERE id = $1", f.skillID.String()); err != nil {
						return err
					}
					_, err := tx.Exec(ctx,
						"INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, 'leadership')",
						uuid.NewV7().String(), f.userID.String(),
					)
					return err
				})
				if err != nil {
					t.Fatalf("re-create soft-deleted skill failed: %v", err)
				}
			},
		},
		{
			name: "deleting a reflection clears reflection_id on actions without dropping the action",
			run: func(t *testing.T) {
				f := seedTenantFixture(t, appPool, "action-preserve")
				ctx := t.Context()

				var refID *string
				err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "DELETE FROM reflections WHERE id = $1", f.reflectionID.String()); err != nil {
						return err
					}
					return tx.QueryRow(ctx, "SELECT reflection_id::text FROM reflection_actions WHERE id = $1", f.actionID.String()).Scan(&refID)
				})
				if err != nil {
					t.Fatalf("delete reflection and inspect preserved action: %v", err)
				}
				if refID != nil {
					t.Fatalf("reflection_id = %q, want nil after reflection delete", *refID)
				}
			},
		},
		{
			name: "supports pg_trgm search on shared books_catalog",
			run: func(t *testing.T) {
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
			},
		},
		{
			name: "reflection_actions text accepts ciphertext over 500 characters while rejecting blank text",
			run: func(t *testing.T) {
				f := seedTenantFixture(t, appPool, "action-ciphertext-len")
				ctx := t.Context()

				longCiphertext := "enc:v1:" + strings.Repeat("a", 900)
				err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					_, execErr := tx.Exec(ctx,
						"INSERT INTO reflection_actions (id, user_id, user_book_id, text) VALUES ($1, $2, $3, $4)",
						uuid.NewV7().String(), f.userID.String(), f.bookID.String(), longCiphertext,
					)
					return execErr
				})
				if err != nil {
					t.Fatalf("insert long encrypted reflection action: %v", err)
				}

				err = db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					_, execErr := tx.Exec(ctx,
						"INSERT INTO reflection_actions (id, user_id, user_book_id, text) VALUES ($1, $2, $3, '   ')",
						uuid.NewV7().String(), f.userID.String(), f.bookID.String(),
					)
					return execErr
				})
				assertPGCode(t, err, "23514")
			},
		},
		{
			name: "hard deleting users cascades to child tenant tables",
			run: func(t *testing.T) {
				f := seedTenantFixture(t, appPool, "cascade-delete")
				ctx := t.Context()

				err := db.WithTenantTx(ctx, appPool, f.userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "DELETE FROM users"); err != nil {
						return err
					}
					for _, tbl := range []string{"user_keys", "user_books", "notes", "reflections", "reflection_actions", "entitlements", "usage_ledger", "idempotency_keys"} {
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
			},
		},
	}

	for _, tc := range constraintCases {
		t.Run(tc.name, tc.run)
	}
}
