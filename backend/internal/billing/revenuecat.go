// Package billing implements RevenueCat REST API entitlement sync and idempotent webhook processing.
package billing

import (
	"cmp"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const (
	// DefaultRevenueCatBaseURL is the production RevenueCat REST API v1 base URL.
	DefaultRevenueCatBaseURL = "https://api.revenuecat.com"
	// DefaultEntitlementID is the RevenueCat entitlement identifier unlocking Pro quotas.
	DefaultEntitlementID = "pro"

	defaultHTTPTimeout    = 10 * time.Second
	maxSubscriberBodySize = 1 << 20
)

// RevenueCatConfig configures the RevenueCat REST API v1 subscriber client.
type RevenueCatConfig struct {
	APIKey        string
	BaseURL       string
	EntitlementID string
	HTTPClient    *http.Client
}

// SubscriberEntitlement holds the resolved authoritative entitlement state from RevenueCat.
type SubscriberEntitlement struct {
	Tier              string
	Status            string
	ExpiresAt         *time.Time
	WillRenew         bool
	OriginalAppUserID string
	SyncedAt          time.Time
}

// SubscriberClient queries RevenueCat for a user's live subscription entitlement state.
type SubscriberClient interface {
	GetSubscriber(ctx context.Context, appUserID string, now time.Time) (*SubscriberEntitlement, error)
}

// RevenueCatClient calls RevenueCat REST API v1 (/v1/subscribers/{app_user_id}).
type RevenueCatClient struct {
	apiKey        string
	baseURL       string
	entitlementID string
	httpClient    *http.Client
}

// NewRevenueCatClient creates a RevenueCat REST API v1 client.
func NewRevenueCatClient(cfg *RevenueCatConfig) (*RevenueCatClient, error) {
	if cfg == nil {
		return nil, errors.New("revenuecat config is required")
	}
	apiKey := strings.TrimSpace(cfg.APIKey)
	if apiKey == "" {
		return nil, errors.New("revenuecat api key is required")
	}
	baseURL := strings.TrimRight(cmp.Or(strings.TrimSpace(cfg.BaseURL), DefaultRevenueCatBaseURL), "/")
	entitlementID := cmp.Or(strings.TrimSpace(cfg.EntitlementID), DefaultEntitlementID)
	httpClient := cfg.HTTPClient
	if httpClient == nil {
		httpClient = &http.Client{Timeout: defaultHTTPTimeout}
	}

	return &RevenueCatClient{
		apiKey:        apiKey,
		baseURL:       baseURL,
		entitlementID: entitlementID,
		httpClient:    httpClient,
	}, nil
}

type rcSubscriberResponse struct {
	RequestDate *time.Time   `json:"request_date"`
	Subscriber  rcSubscriber `json:"subscriber"`
}

type rcSubscriber struct {
	OriginalAppUserID string                    `json:"original_app_user_id"`
	Entitlements      map[string]rcEntitlement  `json:"entitlements"`
	Subscriptions     map[string]rcSubscription `json:"subscriptions"`
}

type rcEntitlement struct {
	ExpiresDate            *time.Time `json:"expires_date"`
	GracePeriodExpiresDate *time.Time `json:"grace_period_expires_date"`
	ProductIdentifier      string     `json:"product_identifier"`
	PurchaseDate           *time.Time `json:"purchase_date"`
}

type rcSubscription struct {
	ExpiresDate             *time.Time `json:"expires_date"`
	GracePeriodExpiresDate  *time.Time `json:"grace_period_expires_date"`
	PurchaseDate            *time.Time `json:"purchase_date"`
	UnsubscribeDetectedAt   *time.Time `json:"unsubscribe_detected_at"`
	BillingIssuesDetectedAt *time.Time `json:"billing_issues_detected_at"`
	RefundedAt              *time.Time `json:"refunded_at"`
}

// GetSubscriber fetches GET /v1/subscribers/{app_user_id} and resolves the Pro entitlement state.
func (c *RevenueCatClient) GetSubscriber(ctx context.Context, appUserID string, now time.Time) (*SubscriberEntitlement, error) {
	trimmedID := strings.TrimSpace(appUserID)
	if trimmedID == "" {
		return nil, errors.New("app_user_id is required")
	}

	endpoint := c.baseURL + "/v1/subscribers/" + url.PathEscape(trimmedID)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, fmt.Errorf("build revenuecat request: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+c.apiKey)
	req.Header.Set("Accept", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("call revenuecat subscriber api: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode == http.StatusNotFound {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return &SubscriberEntitlement{
			Tier:     "free",
			Status:   "active",
			SyncedAt: now.UTC(),
		}, nil
	}
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return nil, fmt.Errorf("revenuecat subscriber api returned status %d", resp.StatusCode)
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxSubscriberBodySize))
	if err != nil {
		return nil, fmt.Errorf("read revenuecat subscriber response: %w", err)
	}

	var parsed rcSubscriberResponse
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return nil, fmt.Errorf("decode revenuecat subscriber response: %w", err)
	}

	return resolveSubscriberEntitlement(&parsed, c.entitlementID, now.UTC()), nil
}

func resolveSubscriberEntitlement(resp *rcSubscriberResponse, entitlementID string, now time.Time) *SubscriberEntitlement {
	syncedAt := now
	if resp.RequestDate != nil && !resp.RequestDate.IsZero() {
		syncedAt = resp.RequestDate.UTC()
	}

	base := &SubscriberEntitlement{
		Tier:              "free",
		Status:            "active",
		OriginalAppUserID: strings.TrimSpace(resp.Subscriber.OriginalAppUserID),
		SyncedAt:          syncedAt,
	}

	ent, ok := resp.Subscriber.Entitlements[entitlementID]
	if !ok {
		return base
	}

	var sub *rcSubscription
	if ent.ProductIdentifier != "" {
		if found, exists := resp.Subscriber.Subscriptions[ent.ProductIdentifier]; exists {
			sub = &found
		}
	}

	if sub != nil && sub.RefundedAt != nil {
		if sub.PurchaseDate == nil || !sub.PurchaseDate.After(*sub.RefundedAt) {
			base.Status = "revoked"
			base.ExpiresAt = utcPtr(sub.RefundedAt)
			return base
		}
	}

	graceExp := utcPtr(ent.GracePeriodExpiresDate)
	if graceExp == nil && sub != nil {
		graceExp = utcPtr(sub.GracePeriodExpiresDate)
	}
	expiresAt := utcPtr(ent.ExpiresDate)
	if expiresAt == nil && sub != nil {
		expiresAt = utcPtr(sub.ExpiresDate)
	}
	willRenew := sub == nil || sub.UnsubscribeDetectedAt == nil

	if graceExp != nil && graceExp.After(now) {
		base.Tier = "pro"
		base.Status = "grace_period"
		base.ExpiresAt = graceExp
		base.WillRenew = willRenew
		return base
	}
	if sub != nil && sub.BillingIssuesDetectedAt != nil && expiresAt != nil && expiresAt.After(now) {
		base.Tier = "pro"
		base.Status = "grace_period"
		base.ExpiresAt = expiresAt
		base.WillRenew = willRenew
		return base
	}
	if expiresAt == nil || expiresAt.After(now) {
		base.Tier = "pro"
		base.Status = "active"
		base.ExpiresAt = expiresAt
		base.WillRenew = expiresAt != nil && willRenew
		return base
	}

	base.Status = "expired"
	base.ExpiresAt = expiresAt
	return base
}

func utcPtr(t *time.Time) *time.Time {
	if t == nil {
		return nil
	}
	return new(t.UTC())
}
