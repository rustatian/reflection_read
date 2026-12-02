package db

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// LookupIdentityUser resolves the tenant user_id for an OIDC provider subject
// using a transaction-local RLS lookup policy under the NOBYPASSRLS app role.
func LookupIdentityUser(ctx context.Context, pool *pgxpool.Pool, provider, subject string) (uuid.UUID, bool, error) {
	if provider == "" || subject == "" {
		return uuid.Nil(), false, nil
	}

	tx, err := pool.BeginTx(ctx, pgx.TxOptions{AccessMode: pgx.ReadOnly})
	if err != nil {
		return uuid.Nil(), false, fmt.Errorf("begin identity lookup tx: %w", err)
	}
	defer func() {
		rollbackCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), rollbackTimeout)
		defer cancel()
		_ = tx.Rollback(rollbackCtx)
	}()

	if _, err := tx.Exec(ctx,
		"SELECT set_config('app.auth_lookup_provider', $1, true), set_config('app.auth_lookup_sub', $2, true)",
		provider, subject,
	); err != nil {
		return uuid.Nil(), false, fmt.Errorf("set identity lookup context: %w", err)
	}

	var rawUserID string
	err = tx.QueryRow(ctx,
		"SELECT user_id::text FROM user_identities WHERE provider = $1 AND provider_sub = $2",
		provider, subject,
	).Scan(&rawUserID)
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil(), false, nil
	}
	if err != nil {
		return uuid.Nil(), false, fmt.Errorf("query user_identities: %w", err)
	}

	userID, err := uuid.Parse(rawUserID)
	if err != nil {
		return uuid.Nil(), false, fmt.Errorf("parse looked up user_id: %w", err)
	}

	return userID, true, nil
}

// LookupSessionUser resolves the tenant user_id for a SHA-256 refresh token hash
// using a transaction-local RLS lookup policy under the NOBYPASSRLS app role.
func LookupSessionUser(ctx context.Context, pool *pgxpool.Pool, tokenHash []byte) (uuid.UUID, bool, error) {
	if len(tokenHash) == 0 {
		return uuid.Nil(), false, nil
	}

	tx, err := pool.BeginTx(ctx, pgx.TxOptions{AccessMode: pgx.ReadOnly})
	if err != nil {
		return uuid.Nil(), false, fmt.Errorf("begin session lookup tx: %w", err)
	}
	defer func() {
		rollbackCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), rollbackTimeout)
		defer cancel()
		_ = tx.Rollback(rollbackCtx)
	}()

	if _, err := tx.Exec(ctx,
		"SELECT set_config('app.auth_lookup_token_hash', $1, true)",
		hex.EncodeToString(tokenHash),
	); err != nil {
		return uuid.Nil(), false, fmt.Errorf("set session lookup context: %w", err)
	}

	var rawUserID string
	err = tx.QueryRow(ctx,
		"SELECT user_id::text FROM user_sessions WHERE refresh_token_hash = $1",
		tokenHash,
	).Scan(&rawUserID)
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil(), false, nil
	}
	if err != nil {
		return uuid.Nil(), false, fmt.Errorf("query user_sessions: %w", err)
	}

	userID, err := uuid.Parse(rawUserID)
	if err != nil {
		return uuid.Nil(), false, fmt.Errorf("parse looked up session user_id: %w", err)
	}

	return userID, true, nil
}
