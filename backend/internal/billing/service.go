package billing

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

// ErrInvalidWebhook indicates a malformed RevenueCat webhook payload (HTTP 400).
var ErrInvalidWebhook = errors.New("invalid revenuecat webhook payload")

// SyncBillingResult holds the updated entitlement and monthly quota summary returned by SyncBilling.
type SyncBillingResult struct {
	Entitlement auth.EntitlementSummary
	Quota       auth.QuotaSummary
}

// ServiceConfig wires dependencies for BillingService and RevenueCat webhook handling.
type ServiceConfig struct {
	Pool                 *pgxpool.Pool
	RevenueCat           SubscriberClient
	EntitlementID        string
	EntitlementLookupKey string
	WebhookSecret        string
	EnvelopeCipher       *envelope.Cipher
	QuotaLimits          auth.QuotaLimits
	Now                  func() time.Time
	Logger               *slog.Logger
}

// Service manages authoritative tenant entitlements synced from RevenueCat API and webhooks.
type Service struct {
	pool                 *pgxpool.Pool
	revenueCat           SubscriberClient
	entitlementID        string
	entitlementLookupKey string
	webhookSecret        string
	envelopeCipher       *envelope.Cipher
	quotaLimits          auth.QuotaLimits
	now                  func() time.Time
	logger               *slog.Logger
}

// NewService constructs a BillingService with safe defaults.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	return &Service{
		pool:                 cfg.Pool,
		revenueCat:           cfg.RevenueCat,
		entitlementID:        strings.TrimSpace(cfg.EntitlementID),
		entitlementLookupKey: cmp.Or(strings.TrimSpace(cfg.EntitlementLookupKey), DefaultEntitlementLookupKey),
		webhookSecret:        strings.TrimSpace(cfg.WebhookSecret),
		envelopeCipher:       cfg.EnvelopeCipher,
		quotaLimits:          cfg.QuotaLimits.Normalize(),
		now:                  nowFn,
		logger:               cmp.Or(cfg.Logger, slog.Default()),
	}
}

// HasWebhookSecret reports whether a RevenueCat webhook secret is configured.
func (s *Service) HasWebhookSecret() bool {
	return s.webhookSecret != ""
}

// SyncBilling queries RevenueCat for the authenticated user's live subscriber state,
// updates entitlements atomically, and returns the updated entitlement and quota summary.
func (s *Service) SyncBilling(ctx context.Context, userID uuid.UUID) (*SyncBillingResult, error) {
	if s.pool == nil || s.revenueCat == nil {
		return nil, errors.New("billing sync dependencies are not configured")
	}

	now := s.now().UTC()
	sub, err := s.revenueCat.GetSubscriber(ctx, userID.String(), now)
	if err != nil {
		return nil, fmt.Errorf("fetch revenuecat subscriber: %w", err)
	}

	syncAt := sub.SyncedAt
	if syncAt.IsZero() {
		syncAt = now
	}

	var out SyncBillingResult
	err = db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var exists int
		rowErr := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id = $1", userID.String()).Scan(&exists)
		if errors.Is(rowErr, pgx.ErrNoRows) {
			return auth.ErrUserNotFound
		}
		if rowErr != nil {
			return fmt.Errorf("verify billing user exists: %w", rowErr)
		}

		current, loadErr := loadStoredEntitlementTx(ctx, tx, userID)
		if loadErr != nil {
			return loadErr
		}
		if current.lastEventAt == nil || !syncAt.Before(*current.lastEventAt) {
			if err := upsertEntitlementTx(ctx, tx, userID, &entitlementUpdate{
				tier:              sub.Tier,
				status:            sub.Status,
				expiresAt:         sub.ExpiresAt,
				willRenew:         sub.WillRenew,
				originalAppUserID: sub.OriginalAppUserID,
				lastEventAt:       syncAt,
			}); err != nil {
				return err
			}
		}

		profile, err := auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		if err != nil {
			return err
		}
		out.Entitlement = profile.Entitlement
		out.Quota = profile.Quota
		return nil
	})
	if err != nil {
		return nil, err
	}

	s.logger.InfoContext(ctx, "billing entitlement synced",
		slog.String("user_id", userID.String()),
		slog.String("tier", out.Entitlement.Tier),
		slog.String("status", out.Entitlement.Status),
		slog.Bool("will_renew", out.Entitlement.WillRenew),
	)
	return &out, nil
}

type entitlementUpdate struct {
	tier              string
	status            string
	expiresAt         *time.Time
	willRenew         bool
	originalAppUserID string
	lastEventAt       time.Time
}

func upsertEntitlementTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, u *entitlementUpdate) error {
	if _, err := tx.Exec(ctx,
		`INSERT INTO entitlements (
		     user_id, tier, status, expires_at, will_renew,
		     revenuecat_original_app_user_id, last_event_at
		 ) VALUES ($1, $2, $3, $4, $5, NULLIF($6, ''), $7)
		 ON CONFLICT (user_id) DO UPDATE
		 SET tier = EXCLUDED.tier,
		     status = EXCLUDED.status,
		     expires_at = EXCLUDED.expires_at,
		     will_renew = EXCLUDED.will_renew,
		     revenuecat_original_app_user_id = COALESCE(NULLIF(EXCLUDED.revenuecat_original_app_user_id, ''), entitlements.revenuecat_original_app_user_id),
		     last_event_at = GREATEST(COALESCE(entitlements.last_event_at, EXCLUDED.last_event_at), EXCLUDED.last_event_at)`,
		userID.String(),
		u.tier,
		u.status,
		u.expiresAt,
		u.willRenew,
		strings.TrimSpace(u.originalAppUserID),
		u.lastEventAt.UTC(),
	); err != nil {
		return fmt.Errorf("upsert entitlement: %w", err)
	}
	return nil
}
