package db

import (
	"context"
	"errors"
	"fmt"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

const rollbackTimeout = 5 * time.Second

// ErrInvalidTenantID indicates a missing or nil tenant user UUID.
var ErrInvalidTenantID = errors.New("invalid tenant user id")

// WithTenantTx executes fn inside a PostgreSQL transaction scoped to userID via
// transaction-local app.current_user_id for Row-Level Security enforcement.
func WithTenantTx(ctx context.Context, pool *pgxpool.Pool, userID uuid.UUID, fn func(pgx.Tx) error) error {
	return withTenantTxOptions(ctx, pool, userID, pgx.TxOptions{}, false, fn)
}

// WithTenantWriteTx executes fn inside a tenant-scoped transaction serialized by a
// per-tenant PostgreSQL advisory lock so concurrent writes commit sync_seq values in order.
func WithTenantWriteTx(ctx context.Context, pool *pgxpool.Pool, userID uuid.UUID, fn func(pgx.Tx) error) error {
	return withTenantTxOptions(ctx, pool, userID, pgx.TxOptions{}, true, fn)
}

// WithTenantSnapshotTx executes fn inside a read-only REPEATABLE READ tenant transaction
// so multi-table reads observe one consistent MVCC snapshot.
func WithTenantSnapshotTx(ctx context.Context, pool *pgxpool.Pool, userID uuid.UUID, fn func(pgx.Tx) error) error {
	opts := pgx.TxOptions{
		IsoLevel:   pgx.RepeatableRead,
		AccessMode: pgx.ReadOnly,
	}
	return withTenantTxOptions(ctx, pool, userID, opts, false, fn)
}

func withTenantTxOptions(
	ctx context.Context,
	pool *pgxpool.Pool,
	userID uuid.UUID,
	opts pgx.TxOptions,
	lockSync bool,
	fn func(pgx.Tx) error,
) error {
	if userID == uuid.Nil() {
		return ErrInvalidTenantID
	}

	tx, err := pool.BeginTx(ctx, opts)
	if err != nil {
		return fmt.Errorf("begin tenant transaction: %w", err)
	}
	defer func() {
		rollbackCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), rollbackTimeout)
		defer cancel()
		_ = tx.Rollback(rollbackCtx)
	}()

	// set_config(..., true) is equivalent to SET LOCAL and binds userID safely as a query parameter.
	if _, err := tx.Exec(ctx, "SELECT set_config('app.current_user_id', $1, true)", userID.String()); err != nil {
		return fmt.Errorf("set tenant rls context: %w", err)
	}

	if lockSync {
		// Acquire the per-tenant advisory lock before any row locks to prevent deadlocks and out-of-order sync_seq commits.
		if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(hashtextextended('tenant_sync:' || $1, 0))", userID.String()); err != nil {
			return fmt.Errorf("lock tenant sync sequence: %w", err)
		}
	}

	if err := fn(tx); err != nil {
		return err
	}

	if err := tx.Commit(ctx); err != nil {
		return fmt.Errorf("commit tenant transaction: %w", err)
	}

	return nil
}
