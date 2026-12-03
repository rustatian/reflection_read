package db_test

import (
	"context"
	"errors"
	"testing"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

func TestDailyAICostMicrosAndCircuitBreaker(t *testing.T) {
	appPool := openAppPoolWithMigrations(t)
	ctx := t.Context()

	userA := uuid.NewV7()
	userB := uuid.NewV7()
	for _, uid := range []uuid.UUID{userA, userB} {
		err := db.WithTenantTx(ctx, appPool, uid, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'Cost Guard Reader')", uid.String())
			return execErr
		})
		if err != nil {
			t.Fatalf("seed user %s: %v", uid, err)
		}
		t.Cleanup(func() {
			cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanCtx, appPool, uid, func(tx pgx.Tx) error {
				_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", uid.String())
				return nil
			})
		})
	}

	// Use an isolated UTC calendar day so concurrent test data from today cannot skew sums.
	targetDay := time.Date(2099, time.May, 15, 14, 30, 0, 0, time.UTC)
	dayStart := time.Date(2099, time.May, 15, 0, 0, 0, 0, time.UTC)
	nextDayStart := time.Date(2099, time.May, 16, 0, 0, 0, 0, time.UTC)

	seedUsage := func(userID uuid.UUID, key, op string, costMicros int64, createdAt time.Time) {
		t.Helper()
		err := db.WithTenantTx(ctx, appPool, userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, $3, $4, 'gemini-4-hydrogen', $5, $6)`,
				uuid.NewV7().String(), userID.String(), key, op, costMicros, createdAt,
			)
			return execErr
		})
		if err != nil {
			t.Fatalf("seed usage_ledger %s: %v", key, err)
		}
	}

	// Rows inside [dayStart, nextDayStart) across two tenants: 1_200_000 + 800_000 = 2_000_000 micros.
	seedUsage(userA, "cg-day-start", "reflect", 1_200_000, dayStart)
	seedUsage(userB, "cg-day-mid", "insight", 800_000, dayStart.Add(18*time.Hour))
	// Rows outside the UTC day window must be excluded.
	seedUsage(userA, "cg-prev-day", "transcribe", 9_000_000, dayStart.Add(-time.Microsecond))
	seedUsage(userB, "cg-next-day", "reflect", 9_000_000, nextDayStart)

	gotPoolSpent, err := db.DailyAICostMicros(ctx, appPool, targetDay)
	if err != nil {
		t.Fatalf("DailyAICostMicros(pool): %v", err)
	}
	if gotPoolSpent != 2_000_000 {
		t.Fatalf("DailyAICostMicros(pool) = %d, want 2000000", gotPoolSpent)
	}

	// Also works inside an active tenant transaction while still summing globally across tenants.
	var gotTxSpent int64
	err = db.WithTenantTx(ctx, appPool, userA, func(tx pgx.Tx) error {
		var sumErr error
		gotTxSpent, sumErr = db.DailyAICostMicros(ctx, tx, targetDay)
		return sumErr
	})
	if err != nil {
		t.Fatalf("DailyAICostMicros(tenant tx): %v", err)
	}
	if gotTxSpent != 2_000_000 {
		t.Fatalf("DailyAICostMicros(tenant tx) = %d, want 2000000", gotTxSpent)
	}

	// Direct queries by app_user must still obey FORCE ROW LEVEL SECURITY.
	var unsetVisible int
	if err := appPool.QueryRow(ctx, "SELECT count(*) FROM usage_ledger WHERE idempotency_key LIKE 'cg-%'").Scan(&unsetVisible); err != nil {
		t.Fatalf("direct unset usage_ledger select: %v", err)
	}
	if unsetVisible != 0 {
		t.Fatalf("unset usage_ledger visible rows = %d, want 0", unsetVisible)
	}

	var tenantAVisible int
	err = db.WithTenantTx(ctx, appPool, userA, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, "SELECT count(*) FROM usage_ledger WHERE idempotency_key LIKE 'cg-%'").Scan(&tenantAVisible)
	})
	if err != nil {
		t.Fatalf("tenant A usage_ledger select: %v", err)
	}
	if tenantAVisible != 2 {
		t.Fatalf("tenant A usage_ledger visible rows = %d, want 2", tenantAVisible)
	}

	tests := []struct {
		name        string
		limitMicros int64
		wantErr     error
	}{
		{
			name:        "allows requests when daily spend is below limit",
			limitMicros: 2_000_001,
			wantErr:     nil,
		},
		{
			name:        "trips circuit breaker when daily spend equals limit",
			limitMicros: 2_000_000,
			wantErr:     db.ErrDailyAICostLimitExceeded,
		},
		{
			name:        "trips circuit breaker when daily spend exceeds limit",
			limitMicros: 1_500_000,
			wantErr:     db.ErrDailyAICostLimitExceeded,
		},
		{
			name:        "zero limit falls back to DefaultDailyAICostLimitMicros",
			limitMicros: 0,
			wantErr:     nil,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			checkErr := db.CheckDailyAICostLimit(ctx, appPool, targetDay, tc.limitMicros)
			if tc.wantErr == nil {
				if checkErr != nil {
					t.Fatalf("CheckDailyAICostLimit(%d) = %v, want nil", tc.limitMicros, checkErr)
				}
				return
			}
			if !errors.Is(checkErr, tc.wantErr) {
				t.Fatalf("CheckDailyAICostLimit(%d) = %v, want %v", tc.limitMicros, checkErr, tc.wantErr)
			}
		})
	}
}
