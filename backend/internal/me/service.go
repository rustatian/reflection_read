// Package me implements account metadata retrieval, AI consent gating, and full account deletion.
package me

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
)

const maxConsentVersionLength = 32

// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
var ErrInvalidInput = errors.New("invalid input")

// MediaStore purges tenant GCS object prefixes during account deletion.
type MediaStore interface {
	DeletePrefix(ctx context.Context, prefix string) error
}

// AppleRevoker revokes a Sign in with Apple refresh token during account deletion.
type AppleRevoker interface {
	RevokeRefreshToken(ctx context.Context, refreshToken string) error
}

// BillingCustomerDeleter deletes a user's customer record from the billing provider during account deletion.
type BillingCustomerDeleter interface {
	DeleteCustomer(ctx context.Context, appUserID string) error
}

// ConsentChecker checks whether a user has recorded cloud AI processing consent.
type ConsentChecker interface {
	HasAIConsent(ctx context.Context, userID uuid.UUID) (bool, error)
}

// ServiceConfig wires dependencies for the account and compliance service.
type ServiceConfig struct {
	Pool           *pgxpool.Pool
	Media          MediaStore
	AppleRevoker   AppleRevoker
	BillingDeleter BillingCustomerDeleter
	TokenCipher    *auth.TokenCipher
	QuotaLimits    auth.QuotaLimits
	Now            func() time.Time
	Logger         *slog.Logger
}

// Service implements MeService business logic and AI consent verification.
type Service struct {
	pool           *pgxpool.Pool
	media          MediaStore
	appleRevoker   AppleRevoker
	billingDeleter BillingCustomerDeleter
	tokenCipher    *auth.TokenCipher
	quotaLimits    auth.QuotaLimits
	now            func() time.Time
	logger         *slog.Logger
}

// NewService constructs a MeService with default clock and logger fallbacks.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	return &Service{
		pool:           cfg.Pool,
		media:          cfg.Media,
		appleRevoker:   cfg.AppleRevoker,
		billingDeleter: cfg.BillingDeleter,
		tokenCipher:    cfg.TokenCipher,
		quotaLimits:    cfg.QuotaLimits.Normalize(),
		now:            nowFn,
		logger:         cmp.Or(cfg.Logger, slog.Default()),
	}
}

// GetMe loads the authenticated user's non-content account metadata, entitlement, and monthly quota.
func (s *Service) GetMe(ctx context.Context, userID uuid.UUID) (*auth.MeResponse, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	now := s.now().UTC()
	var profile *auth.MeResponse
	err := db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var loadErr error
		profile, loadErr = auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits)
		return loadErr
	})
	if err != nil {
		return nil, err
	}
	return profile, nil
}

// RecordAIConsent records the user's cloud AI processing consent timestamp, version, and audit event.
func (s *Service) RecordAIConsent(ctx context.Context, userID uuid.UUID, consentVersion string) (*auth.MeResponse, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	trimmed := strings.TrimSpace(consentVersion)
	runeCount := utf8.RuneCountInString(trimmed)
	if runeCount < 1 || runeCount > maxConsentVersionLength {
		return nil, fmt.Errorf("%w: consent_version must be between 1 and %d characters", ErrInvalidInput, maxConsentVersionLength)
	}

	var (
		profile  *auth.MeResponse
		recorded bool
	)

	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		now := s.now().UTC()
		var (
			currentAt      *time.Time
			currentVersion *string
		)
		err := tx.QueryRow(ctx,
			`SELECT ai_consent_at, ai_consent_version
			 FROM users
			 WHERE id = $1
			 FOR UPDATE`,
			userID.String(),
		).Scan(&currentAt, &currentVersion)
		if errors.Is(err, pgx.ErrNoRows) {
			return auth.ErrUserNotFound
		}
		if err != nil {
			return fmt.Errorf("load ai consent for grant: %w", err)
		}

		// Keep retries with the active consent version idempotent without duplicating audit events.
		alreadyCurrent := currentAt != nil && currentVersion != nil && *currentVersion == trimmed
		if !alreadyCurrent {
			if _, err := tx.Exec(ctx,
				`UPDATE users
				 SET ai_consent_at = $2, ai_consent_version = $3
				 WHERE id = $1`,
				userID.String(), now, trimmed,
			); err != nil {
				return fmt.Errorf("record ai consent: %w", err)
			}

			if _, err := tx.Exec(ctx,
				`INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version, created_at)
				 VALUES ($1, $2, 'ai_processing', 'granted', $3, $4)`,
				uuid.NewV7().String(), userID.String(), trimmed, now,
			); err != nil {
				return fmt.Errorf("record ai consent audit event: %w", err)
			}
			recorded = true
		}

		var loadErr error
		profile, loadErr = auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits)
		return loadErr
	})
	if err != nil {
		return nil, err
	}

	if recorded {
		s.logger.InfoContext(ctx, "ai consent granted",
			slog.String("user_id", userID.String()),
			slog.String("consent_version", trimmed),
		)
	}
	return profile, nil
}

// RevokeAIConsent withdraws cloud AI processing consent (GDPR Art. 7(3)) and records an audit event.
func (s *Service) RevokeAIConsent(ctx context.Context, userID uuid.UUID) (*auth.MeResponse, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	var (
		profile      *auth.MeResponse
		wasConsented bool
		prevVersion  *string
	)

	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		now := s.now().UTC()
		var currentConsentAt *time.Time
		err := tx.QueryRow(ctx,
			`SELECT ai_consent_at, ai_consent_version
			 FROM users
			 WHERE id = $1
			 FOR UPDATE`,
			userID.String(),
		).Scan(&currentConsentAt, &prevVersion)
		if errors.Is(err, pgx.ErrNoRows) {
			return auth.ErrUserNotFound
		}
		if err != nil {
			return fmt.Errorf("load ai consent for revocation: %w", err)
		}
		wasConsented = currentConsentAt != nil

		if wasConsented || prevVersion != nil {
			if _, err := tx.Exec(ctx,
				`UPDATE users
				 SET ai_consent_at = NULL, ai_consent_version = NULL
				 WHERE id = $1`,
				userID.String(),
			); err != nil {
				return fmt.Errorf("clear ai consent: %w", err)
			}
		}

		if wasConsented {
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version, created_at)
				 VALUES ($1, $2, 'ai_processing', 'revoked', $3, $4)`,
				uuid.NewV7().String(), userID.String(), prevVersion, now,
			); err != nil {
				return fmt.Errorf("record ai consent revocation audit event: %w", err)
			}
		}

		var loadErr error
		profile, loadErr = auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits)
		return loadErr
	})
	if err != nil {
		return nil, err
	}

	if wasConsented {
		s.logger.InfoContext(ctx, "ai consent revoked", slog.String("user_id", userID.String()))
	}
	return profile, nil
}

// HasAIConsent reports whether userID has a non-null users.ai_consent_at timestamp.
func (s *Service) HasAIConsent(ctx context.Context, userID uuid.UUID) (bool, error) {
	if s.pool == nil {
		return false, errors.New("me service database pool is not configured")
	}

	var consented bool
	err := db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx,
			"SELECT ai_consent_at IS NOT NULL FROM users WHERE id = $1",
			userID.String(),
		).Scan(&consented)
		if errors.Is(err, pgx.ErrNoRows) {
			return auth.ErrUserNotFound
		}
		if err != nil {
			return fmt.Errorf("check ai consent: %w", err)
		}
		return nil
	})
	if err != nil {
		return false, err
	}
	return consented, nil
}

// DeleteMe revokes sessions and Sign in with Apple refresh tokens (App Store Guideline 5.1.1(v) / TN3194),
// deletes the RevenueCat customer record and all GCS objects under users/{user_id}/,
// and hard-deletes the users row cascading all tenant data including user_vaults, encrypted_records, and encrypted_blobs.
func (s *Service) DeleteMe(ctx context.Context, userID uuid.UUID) error {
	if s.pool == nil || s.media == nil {
		return errors.New("account deletion dependencies are not configured")
	}

	now := s.now().UTC()
	var (
		userExists         bool
		encryptedTokens    [][]byte
		missingAppleTokens int
	)

	// Commit session revocation before making outbound Apple or GCS calls so tokens cannot refresh during deletion.
	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var exists int
		err := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id = $1", userID.String()).Scan(&exists)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("check user for deletion: %w", err)
		}
		userExists = true

		if _, err := tx.Exec(ctx,
			`UPDATE user_sessions
			 SET revoked_at = $2
			 WHERE user_id = $1 AND revoked_at IS NULL`,
			userID.String(), now,
		); err != nil {
			return fmt.Errorf("revoke user sessions: %w", err)
		}

		rows, err := tx.Query(ctx,
			`SELECT encrypted_apple_refresh_token
			 FROM user_identities
			 WHERE user_id = $1 AND provider = 'apple'`,
			userID.String(),
		)
		if err != nil {
			return fmt.Errorf("load apple identities: %w", err)
		}
		defer rows.Close()

		for rows.Next() {
			var encrypted []byte
			if err := rows.Scan(&encrypted); err != nil {
				return fmt.Errorf("scan apple refresh token: %w", err)
			}
			if len(encrypted) == 0 {
				missingAppleTokens++
				continue
			}
			encryptedTokens = append(encryptedTokens, encrypted)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	if !userExists {
		return nil
	}

	if missingAppleTokens > 0 {
		s.logger.WarnContext(ctx, "apple identity missing refresh token during account deletion", slog.Int("count", missingAppleTokens))
	}

	if len(encryptedTokens) > 0 {
		if s.tokenCipher == nil || s.appleRevoker == nil {
			return errors.New("apple token revocation is not configured")
		}
		for _, ciphertext := range encryptedTokens {
			refreshToken, err := s.tokenCipher.Decrypt(ciphertext)
			if err != nil {
				return fmt.Errorf("decrypt apple refresh token: %w", err)
			}
			if err := s.appleRevoker.RevokeRefreshToken(ctx, refreshToken); err != nil {
				return fmt.Errorf("revoke apple refresh token: %w", err)
			}
		}
	}

	if s.billingDeleter != nil {
		if err := s.billingDeleter.DeleteCustomer(ctx, userID.String()); err != nil {
			return fmt.Errorf("delete billing customer: %w", err)
		}
	}

	if err := s.media.DeletePrefix(ctx, "users/"+userID.String()+"/"); err != nil {
		return fmt.Errorf("delete user media objects: %w", err)
	}

	return db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, "DELETE FROM users WHERE id = $1", userID.String()); err != nil {
			return fmt.Errorf("hard-delete user: %w", err)
		}
		return nil
	})
}
