// Package billing implements RevenueCat REST API v2 entitlement sync and idempotent webhook processing.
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
	"path"
	"strings"
	"time"
)

const (
	// DefaultRevenueCatBaseURL is the production RevenueCat REST API v2 base URL.
	DefaultRevenueCatBaseURL = "https://api.revenuecat.com"
	// DefaultEntitlementLookupKey is the default RevenueCat entitlement lookup key unlocking Pro quotas.
	DefaultEntitlementLookupKey = "reflection_read_pro"

	defaultHTTPTimeout    = 10 * time.Second
	maxSubscriberBodySize = 1 << 20
	maxPaginationPages    = 10
)

// RevenueCatConfig configures the RevenueCat REST API v2 customer and subscription client.
type RevenueCatConfig struct {
	APIKey               string
	ProjectID            string
	BaseURL              string
	EntitlementID        string
	EntitlementLookupKey string
	HTTPClient           *http.Client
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

// RevenueCatClient calls RevenueCat REST API v2 customer and subscription endpoints.
type RevenueCatClient struct {
	apiKey               string
	projectID            string
	baseURL              *url.URL
	entitlementID        string
	entitlementLookupKey string
	httpClient           *http.Client
}

// NewRevenueCatClient creates a RevenueCat REST API v2 client.
func NewRevenueCatClient(cfg *RevenueCatConfig) (*RevenueCatClient, error) {
	if cfg == nil {
		return nil, errors.New("revenuecat config is required")
	}
	apiKey := strings.TrimSpace(cfg.APIKey)
	if apiKey == "" {
		return nil, errors.New("revenuecat api key is required")
	}
	projectID := strings.TrimSpace(cfg.ProjectID)
	if projectID == "" {
		return nil, errors.New("revenuecat project id is required")
	}
	entitlementID := strings.TrimSpace(cfg.EntitlementID)
	if entitlementID == "" {
		return nil, errors.New("revenuecat entitlement id is required")
	}
	rawBaseURL := strings.TrimRight(cmp.Or(strings.TrimSpace(cfg.BaseURL), DefaultRevenueCatBaseURL), "/")
	parsedBase, err := url.Parse(rawBaseURL)
	if err != nil || (parsedBase.Scheme != "http" && parsedBase.Scheme != "https") || parsedBase.Host == "" {
		return nil, errors.New("revenuecat base url must be a valid http or https url")
	}

	httpClient := cfg.HTTPClient
	if httpClient == nil {
		httpClient = &http.Client{Timeout: defaultHTTPTimeout}
	}

	return &RevenueCatClient{
		apiKey:               apiKey,
		projectID:            projectID,
		baseURL:              parsedBase,
		entitlementID:        entitlementID,
		entitlementLookupKey: cmp.Or(strings.TrimSpace(cfg.EntitlementLookupKey), DefaultEntitlementLookupKey),
		httpClient:           httpClient,
	}, nil
}

type rcV2Error struct {
	Type    string `json:"type"`
	Message string `json:"message"`
}

type rcV2Customer struct {
	ID                 string                     `json:"id"`
	ActiveEntitlements *rcV2ActiveEntitlementList `json:"active_entitlements"`
}

type rcV2ActiveEntitlementList struct {
	Items    []rcV2ActiveEntitlement `json:"items"`
	NextPage *string                 `json:"next_page"`
}

type rcV2ActiveEntitlement struct {
	EntitlementID string `json:"entitlement_id"`
	ExpiresAt     *int64 `json:"expires_at"`
}

type rcV2SubscriptionList struct {
	Items    []rcV2Subscription `json:"items"`
	NextPage *string            `json:"next_page"`
}

type rcV2Subscription struct {
	OriginalCustomerID  string                  `json:"original_customer_id"`
	Status              string                  `json:"status"`
	AutoRenewalStatus   string                  `json:"auto_renewal_status"`
	GivesAccess         bool                    `json:"gives_access"`
	StartsAt            int64                   `json:"starts_at"`
	CurrentPeriodEndsAt *int64                  `json:"current_period_ends_at"`
	EndsAt              *int64                  `json:"ends_at"`
	Entitlements        *rcV2SubEntitlementList `json:"entitlements"`
}

type rcV2SubEntitlementList struct {
	Items []rcV2EntitlementRef `json:"items"`
}

type rcV2EntitlementRef struct {
	ID        string `json:"id"`
	LookupKey string `json:"lookup_key"`
}

// GetSubscriber fetches the customer profile and subscriptions from RevenueCat REST API v2
// and resolves the authoritative Pro entitlement state.
func (c *RevenueCatClient) GetSubscriber(ctx context.Context, appUserID string, now time.Time) (*SubscriberEntitlement, error) {
	trimmedID := strings.TrimSpace(appUserID)
	if trimmedID == "" {
		return nil, errors.New("app_user_id is required")
	}

	nowUTC := now.UTC()
	customerPath := c.customerPath(trimmedID)

	customer, notFound, err := c.fetchCustomer(ctx, c.baseURL.String()+customerPath)
	if err != nil {
		return nil, err
	}
	if notFound {
		return &SubscriberEntitlement{
			Tier:     "free",
			Status:   "active",
			SyncedAt: nowUTC,
		}, nil
	}

	activeEnt, err := c.findActiveEntitlement(ctx, customer.ActiveEntitlements, customerPath+"/")
	if err != nil {
		return nil, err
	}

	subs, err := c.fetchSubscriptions(ctx, c.baseURL.String()+customerPath+"/subscriptions", customerPath+"/")
	if err != nil {
		return nil, err
	}

	return resolveV2SubscriberEntitlement(customer, activeEnt, subs, c.entitlementID, c.entitlementLookupKey, nowUTC), nil
}

// DeleteCustomer requests asynchronous erasure of the customer profile and purchase history in RevenueCat REST API v2.
// Treat a missing-customer 404 as idempotent success. Fail closed on unexpected 404, 403, and 5xx responses.
// https://www.revenuecat.com/docs/api-v2
func (c *RevenueCatClient) DeleteCustomer(ctx context.Context, appUserID string) error {
	trimmedID := strings.TrimSpace(appUserID)
	if trimmedID == "" {
		return errors.New("app_user_id is required")
	}

	status, raw, err := c.doRequest(ctx, http.MethodDelete, c.baseURL.String()+c.customerPath(trimmedID))
	if err != nil {
		return fmt.Errorf("call revenuecat customer delete api: %w", err)
	}
	if status == http.StatusOK || status == http.StatusNoContent {
		return nil
	}
	if status == http.StatusNotFound {
		if isCustomerNotFoundResponse(raw) {
			return nil
		}
		return errors.New("revenuecat customer delete returned unexpected 404")
	}
	return fmt.Errorf("revenuecat customer delete returned status %d", status)
}

func (c *RevenueCatClient) customerPath(appUserID string) string {
	return "/v2/projects/" + url.PathEscape(c.projectID) + "/customers/" + url.PathEscape(appUserID)
}

func (c *RevenueCatClient) fetchCustomer(ctx context.Context, endpoint string) (*rcV2Customer, bool, error) {
	status, raw, err := c.doRequest(ctx, http.MethodGet, endpoint)
	if err != nil {
		return nil, false, fmt.Errorf("call revenuecat customer api: %w", err)
	}
	if status == http.StatusNotFound {
		if isCustomerNotFoundResponse(raw) {
			return nil, true, nil
		}
		return nil, false, errors.New("revenuecat customer api returned unexpected 404")
	}
	if status != http.StatusOK {
		return nil, false, fmt.Errorf("revenuecat customer api returned status %d", status)
	}

	var parsed rcV2Customer
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return nil, false, fmt.Errorf("decode revenuecat customer response: %w", err)
	}
	return &parsed, false, nil
}

func isCustomerNotFoundResponse(raw []byte) bool {
	var apiErr rcV2Error
	if json.Unmarshal(raw, &apiErr) != nil {
		return false
	}
	errType := strings.ToLower(strings.TrimSpace(apiErr.Type))
	lowerMsg := strings.ToLower(apiErr.Message)
	return (errType == "resource_missing" || errType == "resource_not_found" || errType == "not_found") &&
		strings.Contains(lowerMsg, "customer")
}

func (c *RevenueCatClient) findActiveEntitlement(ctx context.Context, initial *rcV2ActiveEntitlementList, allowedPathPrefix string) (*rcV2ActiveEntitlement, error) {
	if initial == nil {
		return nil, nil
	}

	page := initial
	for pageNum := range maxPaginationPages {
		for i := range page.Items {
			if page.Items[i].EntitlementID == c.entitlementID {
				return &page.Items[i], nil
			}
		}
		if page.NextPage == nil || strings.TrimSpace(*page.NextPage) == "" {
			return nil, nil
		}
		if pageNum == maxPaginationPages-1 {
			return nil, errors.New("revenuecat active entitlements pagination exceeded limit")
		}

		nextURL, err := c.resolveNextPageURL(*page.NextPage, allowedPathPrefix)
		if err != nil {
			return nil, err
		}
		status, raw, err := c.doRequest(ctx, http.MethodGet, nextURL)
		if err != nil {
			return nil, fmt.Errorf("call revenuecat active entitlements page: %w", err)
		}
		if status != http.StatusOK {
			return nil, fmt.Errorf("revenuecat active entitlements api returned status %d", status)
		}
		var next rcV2ActiveEntitlementList
		if err := json.Unmarshal(raw, &next); err != nil {
			return nil, fmt.Errorf("decode revenuecat active entitlements page: %w", err)
		}
		page = &next
	}
	return nil, nil
}

func (c *RevenueCatClient) fetchSubscriptions(ctx context.Context, firstURL, allowedPathPrefix string) ([]rcV2Subscription, error) {
	var all []rcV2Subscription
	nextURL := firstURL

	for pageNum := range maxPaginationPages {
		status, raw, err := c.doRequest(ctx, http.MethodGet, nextURL)
		if err != nil {
			return nil, fmt.Errorf("call revenuecat subscriptions api: %w", err)
		}
		if status != http.StatusOK {
			return nil, fmt.Errorf("revenuecat subscriptions api returned status %d", status)
		}

		var page rcV2SubscriptionList
		if err := json.Unmarshal(raw, &page); err != nil {
			return nil, fmt.Errorf("decode revenuecat subscriptions response: %w", err)
		}
		all = append(all, page.Items...)

		if page.NextPage == nil || strings.TrimSpace(*page.NextPage) == "" {
			return all, nil
		}
		if pageNum == maxPaginationPages-1 {
			return nil, errors.New("revenuecat subscriptions pagination exceeded limit")
		}
		resolved, err := c.resolveNextPageURL(*page.NextPage, allowedPathPrefix)
		if err != nil {
			return nil, err
		}
		nextURL = resolved
	}
	return all, nil
}

func (c *RevenueCatClient) doRequest(ctx context.Context, method, endpoint string) (int, []byte, error) {
	req, err := http.NewRequestWithContext(ctx, method, endpoint, nil)
	if err != nil {
		return 0, nil, fmt.Errorf("build revenuecat request: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+c.apiKey)
	req.Header.Set("Accept", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer func() { _ = resp.Body.Close() }()

	limit := int64(maxSubscriberBodySize)
	if resp.StatusCode != http.StatusOK {
		limit = 4096
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, limit))
	if err != nil {
		return 0, nil, fmt.Errorf("read revenuecat response: %w", err)
	}
	return resp.StatusCode, raw, nil
}

// resolveNextPageURL enforces same-origin and customer-path-scoped pagination so Bearer credentials
// are never sent to another host or unrelated API resource.
func (c *RevenueCatClient) resolveNextPageURL(rawNext, allowedPathPrefix string) (string, error) {
	trimmed := strings.TrimSpace(rawNext)
	if trimmed == "" || strings.HasPrefix(trimmed, "//") {
		return "", errors.New("invalid revenuecat next_page url")
	}
	parsed, err := url.Parse(trimmed)
	if err != nil {
		return "", fmt.Errorf("parse revenuecat next_page url: %w", err)
	}
	var resolved *url.URL
	if parsed.IsAbs() {
		resolved = parsed
	} else {
		if !strings.HasPrefix(parsed.Path, "/") {
			return "", errors.New("relative revenuecat next_page url must start with slash")
		}
		resolved = c.baseURL.ResolveReference(parsed)
	}
	if resolved.Scheme != c.baseURL.Scheme || !strings.EqualFold(resolved.Host, c.baseURL.Host) || resolved.User != nil {
		return "", errors.New("revenuecat next_page url origin mismatch")
	}
	expectedPrefix := strings.TrimRight(c.baseURL.EscapedPath(), "/") + allowedPathPrefix
	if !strings.HasPrefix(path.Clean(resolved.EscapedPath()), expectedPrefix) {
		return "", errors.New("revenuecat next_page url path mismatch")
	}
	return resolved.String(), nil
}

func resolveV2SubscriberEntitlement(
	customer *rcV2Customer,
	activeEnt *rcV2ActiveEntitlement,
	subs []rcV2Subscription,
	entitlementID string,
	entitlementLookupKey string,
	now time.Time,
) *SubscriberEntitlement {
	fallbackOrigID := strings.TrimSpace(customer.ID)
	for i := range subs {
		if orig := strings.TrimSpace(subs[i].OriginalCustomerID); orig != "" {
			fallbackOrigID = orig
			break
		}
	}

	var bestActive *rcV2Subscription
	var latestInactive *rcV2Subscription
	for i := range subs {
		sub := &subs[i]
		if !subscriptionMatchesEntitlement(sub, entitlementID, entitlementLookupKey) {
			continue
		}
		if sub.GivesAccess {
			if bestActive == nil || isBetterActiveSub(sub, bestActive) {
				bestActive = sub
			}
			continue
		}
		if latestInactive == nil || isLaterInactiveSub(sub, latestInactive) {
			latestInactive = sub
		}
	}

	var bestActivePastExp *time.Time
	if bestActive != nil {
		exp := laterTimePtr(subscriptionEffectiveExpiry(bestActive), activeEntExpiresAt(activeEnt))
		if exp == nil || exp.After(now) {
			status := "active"
			if isGraceStatus(bestActive.Status) {
				status = "grace_period"
			}
			return &SubscriberEntitlement{
				Tier:              "pro",
				Status:            status,
				ExpiresAt:         exp,
				WillRenew:         subscriptionWillRenew(bestActive.AutoRenewalStatus),
				OriginalAppUserID: cmp.Or(strings.TrimSpace(bestActive.OriginalCustomerID), fallbackOrigID),
				SyncedAt:          now,
			}
		}
		bestActivePastExp = exp
	}

	var activeEntPastExp *time.Time
	if activeEnt != nil {
		activeExp := millisToTimePtr(activeEnt.ExpiresAt)
		if activeExp == nil || activeExp.After(now) {
			return &SubscriberEntitlement{
				Tier:              "pro",
				Status:            "active",
				ExpiresAt:         activeExp,
				WillRenew:         false,
				OriginalAppUserID: fallbackOrigID,
				SyncedAt:          now,
			}
		}
		activeEntPastExp = activeExp
	}

	if bestActivePastExp != nil {
		return &SubscriberEntitlement{
			Tier:              "free",
			Status:            "expired",
			ExpiresAt:         bestActivePastExp,
			WillRenew:         false,
			OriginalAppUserID: cmp.Or(strings.TrimSpace(bestActive.OriginalCustomerID), fallbackOrigID),
			SyncedAt:          now,
		}
	}

	if latestInactive != nil {
		inactiveExp := subscriptionEffectiveExpiry(latestInactive)
		if activeEntPastExp == nil || (inactiveExp != nil && inactiveExp.After(*activeEntPastExp)) {
			return &SubscriberEntitlement{
				Tier:              "free",
				Status:            "expired",
				ExpiresAt:         inactiveExp,
				WillRenew:         false,
				OriginalAppUserID: cmp.Or(strings.TrimSpace(latestInactive.OriginalCustomerID), fallbackOrigID),
				SyncedAt:          now,
			}
		}
	}

	if activeEntPastExp != nil {
		return &SubscriberEntitlement{
			Tier:              "free",
			Status:            "expired",
			ExpiresAt:         activeEntPastExp,
			WillRenew:         false,
			OriginalAppUserID: fallbackOrigID,
			SyncedAt:          now,
		}
	}

	return &SubscriberEntitlement{
		Tier:              "free",
		Status:            "active",
		OriginalAppUserID: fallbackOrigID,
		SyncedAt:          now,
	}
}

func activeEntExpiresAt(ent *rcV2ActiveEntitlement) *time.Time {
	if ent == nil {
		return nil
	}
	return millisToTimePtr(ent.ExpiresAt)
}

func subscriptionEffectiveExpiry(sub *rcV2Subscription) *time.Time {
	return laterTimePtr(millisToTimePtr(sub.CurrentPeriodEndsAt), millisToTimePtr(sub.EndsAt))
}

func laterTimePtr(a, b *time.Time) *time.Time {
	if a == nil {
		return b
	}
	if b == nil || !b.After(*a) {
		return a
	}
	return b
}

func subscriptionMatchesEntitlement(sub *rcV2Subscription, entitlementID, entitlementLookupKey string) bool {
	if sub.Entitlements == nil {
		return false
	}
	for _, ent := range sub.Entitlements.Items {
		if entitlementID != "" && ent.ID == entitlementID {
			return true
		}
		if entitlementLookupKey != "" && ent.LookupKey == entitlementLookupKey {
			return true
		}
	}
	return false
}

func isGraceStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "in_grace_period", "in_billing_retry":
		return true
	default:
		return false
	}
}

func subscriptionWillRenew(autoRenewalStatus string) bool {
	switch strings.ToLower(strings.TrimSpace(autoRenewalStatus)) {
	case "will_renew", "will_change_product", "has_already_renewed":
		return true
	default:
		return false
	}
}

func isBetterActiveSub(candidate, current *rcV2Subscription) bool {
	candGrace := isGraceStatus(candidate.Status)
	currGrace := isGraceStatus(current.Status)
	if candGrace != currGrace {
		return !candGrace
	}

	candExp := subscriptionEffectiveExpiry(candidate)
	currExp := subscriptionEffectiveExpiry(current)
	if candExp == nil && currExp != nil {
		return true
	}
	if candExp != nil && currExp == nil {
		return false
	}
	if candExp != nil && currExp != nil && !candExp.Equal(*currExp) {
		return candExp.After(*currExp)
	}
	return subscriptionWillRenew(candidate.AutoRenewalStatus) && !subscriptionWillRenew(current.AutoRenewalStatus)
}

func isLaterInactiveSub(candidate, current *rcV2Subscription) bool {
	return inactiveSortMillis(candidate) > inactiveSortMillis(current)
}

func inactiveSortMillis(sub *rcV2Subscription) int64 {
	if exp := subscriptionEffectiveExpiry(sub); exp != nil {
		return exp.UnixMilli()
	}
	return sub.StartsAt
}

func utcPtr(t *time.Time) *time.Time {
	if t == nil {
		return nil
	}
	return new(t.UTC())
}
