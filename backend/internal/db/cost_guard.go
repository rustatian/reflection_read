package db

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
)

// DefaultDailyAICostLimitMicros is the default UTC daily global AI spend cap ($5.00/day in microdollars).
const DefaultDailyAICostLimitMicros int64 = 5_000_000

// ErrDailyAICostLimitExceeded indicates the UTC daily global AI spend circuit breaker has tripped.
var ErrDailyAICostLimitExceeded = errors.New("daily global ai cost limit exceeded")

// RowQuerier matches *pgxpool.Pool and pgx.Tx for single-row queries.
type RowQuerier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}

// DailyAICostMicros returns total AI spend in microdollars across all tenants for the UTC calendar day of now.
func DailyAICostMicros(ctx context.Context, q RowQuerier, now time.Time) (int64, error) {
	if q == nil {
		return 0, errors.New("database querier is required")
	}

	utcNow := now.UTC()
	dayStart := time.Date(utcNow.Year(), utcNow.Month(), utcNow.Day(), 0, 0, 0, 0, time.UTC)
	dayEnd := dayStart.AddDate(0, 0, 1)

	var total int64
	if err := q.QueryRow(ctx, "SELECT app_daily_ai_cost_micros($1, $2)", dayStart, dayEnd).Scan(&total); err != nil {
		return 0, fmt.Errorf("query daily global ai cost: %w", err)
	}
	return total, nil
}

// CheckDailyAICostLimit returns ErrDailyAICostLimitExceeded when UTC daily global spend reaches or exceeds limitMicros.
func CheckDailyAICostLimit(ctx context.Context, q RowQuerier, now time.Time, limitMicros int64) error {
	if limitMicros <= 0 {
		limitMicros = DefaultDailyAICostLimitMicros
	}

	spent, err := DailyAICostMicros(ctx, q, now)
	if err != nil {
		return err
	}
	if spent >= limitMicros {
		return ErrDailyAICostLimitExceeded
	}
	return nil
}
