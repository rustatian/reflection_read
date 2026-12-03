package billing

import (
	"cmp"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json/v2"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

// WebhookRequest represents the outer RevenueCat webhook JSON envelope.
type WebhookRequest struct {
	APIVersion string        `json:"api_version"`
	Event      *WebhookEvent `json:"event"`
}

// WebhookEvent represents the event payload delivered by RevenueCat webhooks.
type WebhookEvent struct {
	ID                        string   `json:"id"`
	Type                      string   `json:"type"`
	AppUserID                 string   `json:"app_user_id"`
	OriginalAppUserID         string   `json:"original_app_user_id"`
	Aliases                   []string `json:"aliases"`
	EntitlementID             string   `json:"entitlement_id"`
	EntitlementIDs            []string `json:"entitlement_ids"`
	EventTimestampMs          *int64   `json:"event_timestamp_ms"`
	ExpirationAtMs            *int64   `json:"expiration_at_ms"`
	GracePeriodExpirationAtMs *int64   `json:"grace_period_expiration_at_ms"`
	CancelReason              string   `json:"cancel_reason"`
	ExpirationReason          string   `json:"expiration_reason"`
}

// WebhookAck matches WebhookAckResponse in api/openapi.yaml.
type WebhookAck struct {
	Status    string `json:"status"`
	Duplicate bool   `json:"duplicate"`
}

type storedEntitlement struct {
	status      string
	expiresAt   *time.Time
	lastEventAt *time.Time
}

type webhookTransition struct {
	apply  bool
	update entitlementUpdate
}

// VerifyWebhookAuth checks the incoming Authorization header in constant time against the configured secret.
// Both exact `<secret>` and `Bearer <secret>` formats are accepted.
func (s *Service) VerifyWebhookAuth(authHeader string) bool {
	if s.webhookSecret == "" {
		return false
	}

	trimmed := strings.TrimSpace(authHeader)
	if trimmed == "" {
		return false
	}
	if constantTimeSecretEqual(trimmed, s.webhookSecret) {
		return true
	}

	scheme, token, ok := strings.Cut(trimmed, " ")
	if !ok || !strings.EqualFold(scheme, "Bearer") {
		return false
	}
	return constantTimeSecretEqual(strings.TrimSpace(token), s.webhookSecret)
}

func constantTimeSecretEqual(a, b string) bool {
	sumA := sha256.Sum256([]byte(a))
	sumB := sha256.Sum256([]byte(b))
	return subtle.ConstantTimeCompare(sumA[:], sumB[:]) == 1
}

// HandleWebhook validates, deduplicates by event.id in iap_events, protects against out-of-order
// deliveries using entitlements.last_event_at, and updates tenant entitlements atomically.
func (s *Service) HandleWebhook(ctx context.Context, rawBody []byte) (*WebhookAck, error) {
	if s.pool == nil {
		return nil, errors.New("billing database pool is not configured")
	}

	var req WebhookRequest
	if err := json.Unmarshal(rawBody, &req); err != nil {
		return nil, fmt.Errorf("%w: invalid json body", ErrInvalidWebhook)
	}
	if err := validateWebhookRequest(&req); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrInvalidWebhook, err)
	}

	event := req.Event
	eventType := strings.ToUpper(strings.TrimSpace(event.Type))
	if eventType == "TEST" {
		s.logger.InfoContext(ctx, "revenuecat test webhook acknowledged", slog.String("event_id", event.ID))
		return &WebhookAck{Status: "ok", Duplicate: false}, nil
	}

	userID, ok := resolveWebhookUserID(event)
	if !ok {
		s.logger.WarnContext(ctx, "ignoring revenuecat webhook without valid user uuidv7",
			slog.String("event_id", event.ID),
			slog.String("event_type", eventType),
		)
		return &WebhookAck{Status: "ok", Duplicate: false}, nil
	}

	now := s.now().UTC()
	eventTime := now
	if event.EventTimestampMs != nil && *event.EventTimestampMs > 0 {
		eventTime = time.UnixMilli(*event.EventTimestampMs).UTC()
	}

	ack := &WebhookAck{Status: "ok"}
	var appliedStatus, appliedTier string

	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var exists int
		rowErr := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id = $1", userID.String()).Scan(&exists)
		if errors.Is(rowErr, pgx.ErrNoRows) {
			return nil
		}
		if rowErr != nil {
			return fmt.Errorf("check webhook user exists: %w", rowErr)
		}

		var insertedID string
		insertErr := tx.QueryRow(ctx,
			`INSERT INTO iap_events (event_id, user_id, event_type, event_timestamp, payload)
			 VALUES ($1, $2, $3, $4, $5::jsonb)
			 ON CONFLICT (event_id) DO NOTHING
			 RETURNING event_id`,
			event.ID, userID.String(), eventType, eventTime, rawBody,
		).Scan(&insertedID)
		if errors.Is(insertErr, pgx.ErrNoRows) {
			ack.Duplicate = true
			return nil
		}
		if insertErr != nil {
			return fmt.Errorf("insert iap_event: %w", insertErr)
		}

		if !eventMatchesEntitlement(event, s.entitlementLookupKey, s.entitlementID) {
			return nil
		}

		current, loadErr := loadStoredEntitlementTx(ctx, tx, userID)
		if loadErr != nil {
			return loadErr
		}
		if current.lastEventAt != nil && eventTime.Before(*current.lastEventAt) {
			return nil
		}

		transition := resolveWebhookTransition(event, eventType, current, eventTime, now)
		if !transition.apply {
			return nil
		}

		if err := upsertEntitlementTx(ctx, tx, userID, &transition.update); err != nil {
			return err
		}
		appliedTier = transition.update.tier
		appliedStatus = transition.update.status
		return nil
	})
	if err != nil {
		return nil, err
	}

	s.logger.InfoContext(ctx, "revenuecat webhook processed",
		slog.String("user_id", userID.String()),
		slog.String("event_id", event.ID),
		slog.String("event_type", eventType),
		slog.Bool("duplicate", ack.Duplicate),
		slog.String("tier", appliedTier),
		slog.String("status", appliedStatus),
	)
	return ack, nil
}

func validateWebhookRequest(req *WebhookRequest) error {
	if req == nil || strings.TrimSpace(req.APIVersion) == "" {
		return errors.New("api_version is required")
	}
	if req.Event == nil {
		return errors.New("event is required")
	}
	if strings.TrimSpace(req.Event.ID) == "" {
		return errors.New("event.id is required")
	}
	if strings.TrimSpace(req.Event.Type) == "" {
		return errors.New("event.type is required")
	}
	if strings.TrimSpace(req.Event.AppUserID) == "" {
		return errors.New("event.app_user_id is required")
	}
	return nil
}

func resolveWebhookUserID(event *WebhookEvent) (uuid.UUID, bool) {
	if uid, ok := parseLowercaseUUIDv7(event.AppUserID); ok {
		return uid, true
	}
	if uid, ok := parseLowercaseUUIDv7(event.OriginalAppUserID); ok {
		return uid, true
	}
	for _, alias := range event.Aliases {
		if uid, ok := parseLowercaseUUIDv7(alias); ok {
			return uid, true
		}
	}
	return uuid.Nil(), false
}

func parseLowercaseUUIDv7(raw string) (uuid.UUID, bool) {
	uid, err := uuid.Parse(raw)
	if err != nil || uid == uuid.Nil() {
		return uuid.Nil(), false
	}
	if raw != uid.String() || (uid[6]>>4) != 7 || (uid[8]>>6) != 2 {
		return uuid.Nil(), false
	}
	return uid, true
}

func eventMatchesEntitlement(event *WebhookEvent, entitlementLookupKey, entitlementID string) bool {
	if len(event.EntitlementIDs) == 0 && strings.TrimSpace(event.EntitlementID) == "" {
		return true
	}
	single := strings.TrimSpace(event.EntitlementID)
	if single != "" && (single == entitlementLookupKey || (entitlementID != "" && single == entitlementID)) {
		return true
	}
	if slices.Contains(event.EntitlementIDs, entitlementLookupKey) {
		return true
	}
	return entitlementID != "" && slices.Contains(event.EntitlementIDs, entitlementID)
}

func loadStoredEntitlementTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID) (storedEntitlement, error) {
	var out storedEntitlement
	err := tx.QueryRow(ctx,
		`SELECT status, expires_at, last_event_at
		 FROM entitlements
		 WHERE user_id = $1`,
		userID.String(),
	).Scan(&out.status, &out.expiresAt, &out.lastEventAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return storedEntitlement{}, nil
	}
	if err != nil {
		return storedEntitlement{}, fmt.Errorf("load stored entitlement: %w", err)
	}
	out.expiresAt = utcPtr(out.expiresAt)
	out.lastEventAt = utcPtr(out.lastEventAt)
	return out, nil
}

func resolveWebhookTransition(
	event *WebhookEvent,
	eventType string,
	current storedEntitlement,
	eventTime time.Time,
	now time.Time,
) webhookTransition {
	expirationAt := millisToTimePtr(event.ExpirationAtMs)
	graceExpAt := millisToTimePtr(event.GracePeriodExpirationAtMs)
	origID := strings.TrimSpace(event.OriginalAppUserID)

	switch eventType {
	case "INITIAL_PURCHASE", "RENEWAL", "UNCANCELLATION", "SUBSCRIPTION_EXTENDED", "PRODUCT_CHANGE":
		return webhookTransition{
			apply: true,
			update: entitlementUpdate{
				tier:              "pro",
				status:            "active",
				expiresAt:         expirationAt,
				willRenew:         true,
				originalAppUserID: origID,
				lastEventAt:       eventTime,
			},
		}
	case "NON_RENEWING_PURCHASE", "TEMPORARY_ENTITLEMENT_GRANT":
		return webhookTransition{
			apply: true,
			update: entitlementUpdate{
				tier:              "pro",
				status:            "active",
				expiresAt:         expirationAt,
				willRenew:         false,
				originalAppUserID: origID,
				lastEventAt:       eventTime,
			},
		}
	case "BILLING_ISSUE":
		effectiveExp := cmp.Or(graceExpAt, expirationAt, current.expiresAt)
		return webhookTransition{
			apply: true,
			update: entitlementUpdate{
				tier:              "pro",
				status:            "grace_period",
				expiresAt:         effectiveExp,
				willRenew:         true,
				originalAppUserID: origID,
				lastEventAt:       eventTime,
			},
		}
	case "CANCELLATION":
		if strings.EqualFold(strings.TrimSpace(event.CancelReason), "CUSTOMER_SUPPORT") {
			return webhookTransition{
				apply: true,
				update: entitlementUpdate{
					tier:              "free",
					status:            "revoked",
					expiresAt:         new(eventTime),
					willRenew:         false,
					originalAppUserID: origID,
					lastEventAt:       eventTime,
				},
			}
		}
		if graceExpAt != nil && graceExpAt.After(now) {
			return webhookTransition{
				apply: true,
				update: entitlementUpdate{
					tier:              "pro",
					status:            "grace_period",
					expiresAt:         graceExpAt,
					willRenew:         false,
					originalAppUserID: origID,
					lastEventAt:       eventTime,
				},
			}
		}
		if current.status == "grace_period" && current.expiresAt != nil && current.expiresAt.After(now) {
			return webhookTransition{
				apply: true,
				update: entitlementUpdate{
					tier:              "pro",
					status:            "grace_period",
					expiresAt:         current.expiresAt,
					willRenew:         false,
					originalAppUserID: origID,
					lastEventAt:       eventTime,
				},
			}
		}
		effectiveExp := cmp.Or(expirationAt, current.expiresAt)
		if effectiveExp != nil && !effectiveExp.After(now) {
			return webhookTransition{
				apply: true,
				update: entitlementUpdate{
					tier:              "free",
					status:            "expired",
					expiresAt:         effectiveExp,
					willRenew:         false,
					originalAppUserID: origID,
					lastEventAt:       eventTime,
				},
			}
		}
		return webhookTransition{
			apply: true,
			update: entitlementUpdate{
				tier:              "pro",
				status:            "active",
				expiresAt:         effectiveExp,
				willRenew:         false,
				originalAppUserID: origID,
				lastEventAt:       eventTime,
			},
		}
	case "EXPIRATION":
		status := "expired"
		if strings.EqualFold(strings.TrimSpace(event.ExpirationReason), "CUSTOMER_SUPPORT") {
			status = "revoked"
		}
		effectiveExp := expirationAt
		if effectiveExp == nil {
			effectiveExp = new(eventTime)
		}
		return webhookTransition{
			apply: true,
			update: entitlementUpdate{
				tier:              "free",
				status:            status,
				expiresAt:         effectiveExp,
				willRenew:         false,
				originalAppUserID: origID,
				lastEventAt:       eventTime,
			},
		}
	default:
		return webhookTransition{}
	}
}

func millisToTimePtr(ms *int64) *time.Time {
	if ms == nil || *ms <= 0 {
		return nil
	}
	return new(time.UnixMilli(*ms).UTC())
}
