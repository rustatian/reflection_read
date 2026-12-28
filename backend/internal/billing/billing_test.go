package billing_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/json/v2"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/ai"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/billing"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/me"
	"github.com/rustatian/reflection_read/backend/internal/server"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	testWebhookSecret  = "rc-webhook-super-secret-token-9981"
)

var runMigrations = sync.OnceValue(func() error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	migratorDSN := cmp.Or(os.Getenv("MIGRATOR_DATABASE_URL"), defaultMigratorURL)
	return db.Migrate(ctx, migratorDSN)
})

func openAppPool(t *testing.T) *pgxpool.Pool {
	t.Helper()

	if err := runMigrations(); err != nil {
		t.Fatalf("db.Migrate failed: %v", err)
	}
	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	pool, err := db.Open(t.Context(), appDSN)
	if err != nil {
		t.Fatalf("db.Open failed: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

func newH2CClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetUnencryptedHTTP2(true)
	return &http.Client{
		Transport: &http.Transport{
			Protocols: protocols,
		},
	}
}

func generateEd25519PEM(t *testing.T) []byte {
	t.Helper()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal ed25519 pkcs8: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func TestNewRevenueCatClientValidation(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name    string
		cfg     *billing.RevenueCatConfig
		wantErr string
	}{
		{
			name:    "nil config",
			cfg:     nil,
			wantErr: "config is required",
		},
		{
			name:    "missing api key",
			cfg:     &billing.RevenueCatConfig{ProjectID: "proj48524acb"},
			wantErr: "api key is required",
		},
		{
			name:    "missing project id",
			cfg:     &billing.RevenueCatConfig{APIKey: "sk_test", EntitlementID: "entl89c69535b2"},
			wantErr: "project id is required",
		},
		{
			name:    "missing entitlement id",
			cfg:     &billing.RevenueCatConfig{APIKey: "sk_test", ProjectID: "proj48524acb"},
			wantErr: "entitlement id is required",
		},
		{
			name:    "invalid base url scheme",
			cfg:     &billing.RevenueCatConfig{APIKey: "sk_test", ProjectID: "proj48524acb", EntitlementID: "entl89c69535b2", BaseURL: "ftp://api.revenuecat.com"},
			wantErr: "valid http or https url",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			_, err := billing.NewRevenueCatClient(tc.cfg)
			if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("NewRevenueCatClient() err = %v, want error containing %q", err, tc.wantErr)
			}
		})
	}
}

func TestRevenueCatHTTPClient(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 10, 12, 0, 0, 0, time.UTC)
	future := now.Add(30 * 24 * time.Hour)
	renewedFuture := now.Add(60 * 24 * time.Hour)
	graceFuture := now.Add(5 * 24 * time.Hour)
	past := now.Add(-24 * time.Hour)
	const (
		testProjectID      = "proj48524acb"
		testEntitlementID  = "entl89c69535b2"
		testEntitlementKey = "reflection_read_pro"
	)

	tests := []struct {
		name               string
		customerStatus     int
		customerBody       string
		activeEntPage2Body string
		subsStatus         int
		subsBody           string
		subsPage2Body      string
		wantErr            bool
		wantTier           string
		wantStatus         string
		wantWillRenew      bool
		wantExpiresAt      *time.Time
		wantOriginalUserID string
		wantSubsCalled     bool
	}{
		{
			name:           "active auto-renewing pro subscription",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-1",
				"project_id": %q,
				"active_entitlements": {
					"object": "list",
					"items": [
						{"object": "customer.active_entitlement", "entitlement_id": %q, "expires_at": %d}
					]
				}
			}`, testProjectID, testEntitlementID, future.UnixMilli()),
			subsStatus: http.StatusOK,
			subsBody: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"object": "subscription",
						"id": "sub-1",
						"customer_id": "cust-1",
						"original_customer_id": "orig-user-1",
						"status": "active",
						"auto_renewal_status": "will_renew",
						"gives_access": true,
						"pending_payment": false,
						"starts_at": %d,
						"current_period_starts_at": %d,
						"current_period_ends_at": %d,
						"ends_at": %d,
						"entitlements": {
							"object": "list",
							"items": [{"id": %q, "lookup_key": %q}]
						}
					}
				]
			}`, past.UnixMilli(), past.UnixMilli(), future.UnixMilli(), future.UnixMilli(), testEntitlementID, testEntitlementKey),
			wantTier:           "pro",
			wantStatus:         "active",
			wantWillRenew:      true,
			wantExpiresAt:      new(future),
			wantOriginalUserID: "orig-user-1",
			wantSubsCalled:     true,
		},
		{
			name:           "canceled subscription still active until period end",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-2",
				"project_id": %q,
				"active_entitlements": {
					"object": "list",
					"items": [
						{"object": "customer.active_entitlement", "entitlement_id": %q, "expires_at": %d}
					]
				}
			}`, testProjectID, testEntitlementID, future.UnixMilli()),
			subsStatus: http.StatusOK,
			subsBody: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"object": "subscription",
						"id": "sub-2",
						"customer_id": "cust-2",
						"original_customer_id": "orig-user-2",
						"status": "active",
						"auto_renewal_status": "will_not_renew",
						"gives_access": true,
						"starts_at": %d,
						"current_period_starts_at": %d,
						"current_period_ends_at": %d,
						"entitlements": {
							"object": "list",
							"items": [{"id": %q, "lookup_key": %q}]
						}
					}
				]
			}`, past.UnixMilli(), past.UnixMilli(), future.UnixMilli(), testEntitlementID, testEntitlementKey),
			wantTier:           "pro",
			wantStatus:         "active",
			wantWillRenew:      false,
			wantExpiresAt:      new(future),
			wantOriginalUserID: "orig-user-2",
			wantSubsCalled:     true,
		},
		{
			name:           "active grace period keeps pro access until grace period expiry",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-3",
				"project_id": %q,
				"active_entitlements": {
					"object": "list",
					"items": [
						{"object": "customer.active_entitlement", "entitlement_id": %q, "expires_at": %d}
					]
				}
			}`, testProjectID, testEntitlementID, graceFuture.UnixMilli()),
			subsStatus: http.StatusOK,
			subsBody: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"object": "subscription",
						"id": "sub-3",
						"customer_id": "cust-3",
						"original_customer_id": "orig-user-3",
						"status": "in_grace_period",
						"auto_renewal_status": "will_renew",
						"gives_access": true,
						"pending_payment": true,
						"starts_at": %d,
						"current_period_starts_at": %d,
						"current_period_ends_at": %d,
						"entitlements": {
							"object": "list",
							"items": [{"id": %q, "lookup_key": %q}]
						}
					}
				]
			}`, past.UnixMilli(), past.UnixMilli(), graceFuture.UnixMilli(), testEntitlementID, testEntitlementKey),
			wantTier:           "pro",
			wantStatus:         "grace_period",
			wantWillRenew:      true,
			wantExpiresAt:      new(graceFuture),
			wantOriginalUserID: "orig-user-3",
			wantSubsCalled:     true,
		},
		{
			name:           "promotional active entitlement without subscription grants pro non-renewing",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-promo",
				"project_id": %q,
				"active_entitlements": {
					"object": "list",
					"items": [
						{"object": "customer.active_entitlement", "entitlement_id": %q, "expires_at": %d}
					]
				}
			}`, testProjectID, testEntitlementID, future.UnixMilli()),
			subsStatus:         http.StatusOK,
			subsBody:           `{"object": "list", "items": []}`,
			wantTier:           "pro",
			wantStatus:         "active",
			wantWillRenew:      false,
			wantExpiresAt:      new(future),
			wantOriginalUserID: "cust-promo",
			wantSubsCalled:     true,
		},
		{
			name:           "expired promotional active entitlement without subscription drops back to free expired",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-promo-expired",
				"project_id": %q,
				"active_entitlements": {
					"object": "list",
					"items": [
						{"object": "customer.active_entitlement", "entitlement_id": %q, "expires_at": %d}
					]
				}
			}`, testProjectID, testEntitlementID, past.UnixMilli()),
			subsStatus:         http.StatusOK,
			subsBody:           `{"object": "list", "items": []}`,
			wantTier:           "free",
			wantStatus:         "expired",
			wantWillRenew:      false,
			wantExpiresAt:      new(past),
			wantOriginalUserID: "cust-promo-expired",
			wantSubsCalled:     true,
		},
		{
			name:           "paginated subscriptions list finds active pro subscription on page 2",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-page",
				"project_id": %q,
				"active_entitlements": {"object": "list", "items": []}
			}`, testProjectID),
			subsStatus: http.StatusOK,
			subsBody: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"object": "subscription",
						"id": "sub-other",
						"original_customer_id": "orig-other",
						"status": "expired",
						"gives_access": false,
						"starts_at": %d,
						"current_period_starts_at": %d,
						"ends_at": %d,
						"entitlements": {"object": "list", "items": [{"id": "entl_other", "lookup_key": "other"}]}
					}
				],
				"next_page": "/v2/projects/%s/customers/PAGE2_CUSTOMER/subscriptions?starting_after=sub-other"
			}`, past.UnixMilli(), past.UnixMilli(), past.UnixMilli(), testProjectID),
			subsPage2Body: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"object": "subscription",
						"id": "sub-page2",
						"original_customer_id": "orig-page2",
						"status": "trialing",
						"auto_renewal_status": "will_change_product",
						"gives_access": true,
						"starts_at": %d,
						"current_period_starts_at": %d,
						"current_period_ends_at": %d,
						"entitlements": {"object": "list", "items": [{"id": "entl_mismatch", "lookup_key": %q}]}
					}
				]
			}`, past.UnixMilli(), past.UnixMilli(), future.UnixMilli(), testEntitlementKey),
			wantTier:           "pro",
			wantStatus:         "active",
			wantWillRenew:      true,
			wantExpiresAt:      new(future),
			wantOriginalUserID: "orig-page2",
			wantSubsCalled:     true,
		},
		{
			name:           "expired or refunded subscription with gives_access false drops back to free expired",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-5",
				"project_id": %q,
				"active_entitlements": {"object": "list", "items": []}
			}`, testProjectID),
			subsStatus: http.StatusOK,
			subsBody: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"object": "subscription",
						"id": "sub-5",
						"original_customer_id": "orig-user-5",
						"status": "expired",
						"auto_renewal_status": "will_not_renew",
						"gives_access": false,
						"starts_at": %d,
						"current_period_starts_at": %d,
						"current_period_ends_at": %d,
						"ends_at": %d,
						"entitlements": {
							"object": "list",
							"items": [{"id": %q, "lookup_key": %q}]
						}
					}
				]
			}`, past.Add(-30*24*time.Hour).UnixMilli(), past.Add(-30*24*time.Hour).UnixMilli(), past.UnixMilli(), past.UnixMilli(), testEntitlementID, testEntitlementKey),
			wantTier:           "free",
			wantStatus:         "expired",
			wantWillRenew:      false,
			wantExpiresAt:      new(past),
			wantOriginalUserID: "orig-user-5",
			wantSubsCalled:     true,
		},
		{
			name:           "no pro entitlement returns free active",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-6",
				"project_id": %q,
				"active_entitlements": {"object": "list", "items": []}
			}`, testProjectID),
			subsStatus:         http.StatusOK,
			subsBody:           `{"object": "list", "items": []}`,
			wantTier:           "free",
			wantStatus:         "active",
			wantWillRenew:      false,
			wantOriginalUserID: "cust-6",
			wantSubsCalled:     true,
		},
		{
			name:           "has_already_renewed uses later ends_at over current_period_ends_at",
			customerStatus: http.StatusOK,
			customerBody:   `{"object": "customer", "id": "cust-renewed", "active_entitlements": {"object": "list", "items": []}}`,
			subsStatus:     http.StatusOK,
			subsBody: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"original_customer_id": "orig-renewed",
						"status": "active",
						"auto_renewal_status": "has_already_renewed",
						"gives_access": true,
						"starts_at": %d,
						"current_period_ends_at": %d,
						"ends_at": %d,
						"entitlements": {"object": "list", "items": [{"id": %q, "lookup_key": %q}]}
					}
				]
			}`, past.UnixMilli(), future.UnixMilli(), renewedFuture.UnixMilli(), testEntitlementID, testEntitlementKey),
			wantTier:           "pro",
			wantStatus:         "active",
			wantWillRenew:      true,
			wantExpiresAt:      new(renewedFuture),
			wantOriginalUserID: "orig-renewed",
			wantSubsCalled:     true,
		},
		{
			name:           "paginated active_entitlements finds promotional grant on page 2",
			customerStatus: http.StatusOK,
			customerBody: fmt.Sprintf(`{
				"object": "customer",
				"id": "cust-ent-page",
				"active_entitlements": {
					"object": "list",
					"items": [{"object": "customer.active_entitlement", "entitlement_id": "entl_other", "expires_at": %d}],
					"next_page": "/v2/projects/%s/customers/PAGE2_CUSTOMER/active_entitlements?starting_after=entl_other"
				}
			}`, future.UnixMilli(), testProjectID),
			activeEntPage2Body: fmt.Sprintf(`{
				"object": "list",
				"items": [{"object": "customer.active_entitlement", "entitlement_id": %q, "expires_at": %d}]
			}`, testEntitlementID, future.UnixMilli()),
			subsStatus:         http.StatusOK,
			subsBody:           `{"object": "list", "items": []}`,
			wantTier:           "pro",
			wantStatus:         "active",
			wantWillRenew:      false,
			wantExpiresAt:      new(future),
			wantOriginalUserID: "cust-ent-page",
			wantSubsCalled:     true,
		},
		{
			name:           "gives_access true with past expiry aligns with read-time expiry as free expired",
			customerStatus: http.StatusOK,
			customerBody:   `{"object": "customer", "id": "cust-skew", "active_entitlements": {"object": "list", "items": []}}`,
			subsStatus:     http.StatusOK,
			subsBody: fmt.Sprintf(`{
				"object": "list",
				"items": [
					{
						"original_customer_id": "orig-skew",
						"status": "in_billing_retry",
						"auto_renewal_status": "will_renew",
						"gives_access": true,
						"starts_at": %d,
						"current_period_ends_at": %d,
						"entitlements": {"object": "list", "items": [{"id": %q, "lookup_key": %q}]}
					}
				]
			}`, past.Add(-30*24*time.Hour).UnixMilli(), past.UnixMilli(), testEntitlementID, testEntitlementKey),
			wantTier:           "free",
			wantStatus:         "expired",
			wantWillRenew:      false,
			wantExpiresAt:      new(past),
			wantOriginalUserID: "orig-skew",
			wantSubsCalled:     true,
		},
		{
			name:           "404 unknown customer returns free active without querying subscriptions",
			customerStatus: http.StatusNotFound,
			customerBody:   `{"object": "error", "type": "resource_not_found", "message": "Customer not found"}`,
			wantTier:       "free",
			wantStatus:     "active",
			wantSubsCalled: false,
		},
		{
			name:           "404 live resource_missing customer message mentioning project returns free active",
			customerStatus: http.StatusNotFound,
			customerBody:   `{"doc_url":"https://errors.rev.cat/resource-missing","message":"Could not find customer ID associated with this project","object":"error","retryable":false,"type":"resource_missing"}`,
			wantTier:       "free",
			wantStatus:     "active",
			wantSubsCalled: false,
		},
		{
			name:           "404 unknown project fails closed with error",
			customerStatus: http.StatusNotFound,
			customerBody:   `{"object": "error", "type": "resource_not_found", "message": "Project not found"}`,
			wantErr:        true,
		},
		{
			name:           "404 non-JSON proxy page fails closed with error",
			customerStatus: http.StatusNotFound,
			customerBody:   `<html>404 Not Found</html>`,
			wantErr:        true,
		},
		{
			name:           "404 on subscriptions after 200 customer fails closed with error",
			customerStatus: http.StatusOK,
			customerBody:   `{"object": "customer", "id": "cust-sub-404"}`,
			subsStatus:     http.StatusNotFound,
			subsBody:       `{"object": "error", "type": "resource_not_found", "message": "Not found"}`,
			wantErr:        true,
			wantSubsCalled: true,
		},
		{
			name:           "upstream 500 on customer endpoint returns error",
			customerStatus: http.StatusInternalServerError,
			wantErr:        true,
		},
		{
			name:           "upstream 500 on subscriptions endpoint returns error",
			customerStatus: http.StatusOK,
			customerBody:   `{"object": "customer", "id": "cust-err"}`,
			subsStatus:     http.StatusInternalServerError,
			wantErr:        true,
			wantSubsCalled: true,
		},
		{
			name:           "cross-origin next_page is rejected without leaking Bearer header",
			customerStatus: http.StatusOK,
			customerBody:   `{"object": "customer", "id": "cust-ssrf"}`,
			subsStatus:     http.StatusOK,
			subsBody:       `{"object": "list", "items": [], "next_page": "EVIL_HOST_URL/v2/projects/proj48524acb/customers/PAGE2_CUSTOMER/subscriptions"}`,
			wantErr:        true,
			wantSubsCalled: true,
		},
		{
			name:           "same-origin next_page outside customer path is rejected",
			customerStatus: http.StatusOK,
			customerBody:   `{"object": "customer", "id": "cust-walk"}`,
			subsStatus:     http.StatusOK,
			subsBody:       `{"object": "list", "items": [], "next_page": "/v2/projects/other/customers/other/subscriptions"}`,
			wantErr:        true,
			wantSubsCalled: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			appUserID := uuid.NewV7().String()
			customerPath := "/v2/projects/" + testProjectID + "/customers/" + appUserID
			activeEntPath := customerPath + "/active_entitlements"
			subsPath := customerPath + "/subscriptions"

			var evilCalled bool
			evilSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				evilCalled = true
				w.WriteHeader(http.StatusOK)
			}))
			t.Cleanup(evilSrv.Close)

			var gotAuth string
			var customerCalled, subsCalled bool
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				gotAuth = r.Header.Get("Authorization")
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case customerPath:
					customerCalled = true
					w.WriteHeader(tc.customerStatus)
					body := strings.ReplaceAll(tc.customerBody, "PAGE2_CUSTOMER", appUserID)
					_, _ = w.Write([]byte(body))
				case activeEntPath:
					w.WriteHeader(http.StatusOK)
					_, _ = w.Write([]byte(tc.activeEntPage2Body))
				case subsPath:
					subsCalled = true
					if r.URL.Query().Get("starting_after") == "sub-other" {
						w.WriteHeader(http.StatusOK)
						_, _ = w.Write([]byte(tc.subsPage2Body))
						return
					}
					w.WriteHeader(tc.subsStatus)
					body := strings.ReplaceAll(tc.subsBody, "PAGE2_CUSTOMER", appUserID)
					body = strings.ReplaceAll(body, "EVIL_HOST_URL", evilSrv.URL)
					_, _ = w.Write([]byte(body))
				default:
					w.WriteHeader(http.StatusNotFound)
					_, _ = fmt.Fprintf(w, `{"error":"unexpected path %s"}`, r.URL.Path)
				}
			}))
			t.Cleanup(srv.Close)

			client, err := billing.NewRevenueCatClient(&billing.RevenueCatConfig{
				APIKey:               "sk_test_rc_v2_key",
				ProjectID:            testProjectID,
				BaseURL:              srv.URL,
				EntitlementID:        testEntitlementID,
				EntitlementLookupKey: testEntitlementKey,
				HTTPClient:           srv.Client(),
			})
			if err != nil {
				t.Fatalf("NewRevenueCatClient: %v", err)
			}

			got, err := client.GetSubscriber(t.Context(), appUserID, now)
			if evilCalled {
				t.Fatal("cross-origin next_page target received a request")
			}
			if tc.wantErr {
				if err == nil {
					t.Fatal("expected error, got nil")
				}
				return
			}
			if err != nil {
				t.Fatalf("GetSubscriber: %v", err)
			}
			if gotAuth != "Bearer sk_test_rc_v2_key" {
				t.Fatalf("Authorization = %q, want Bearer sk_test_rc_v2_key", gotAuth)
			}
			if !customerCalled {
				t.Fatal("expected customer endpoint to be called")
			}
			if subsCalled != tc.wantSubsCalled {
				t.Fatalf("subsCalled = %v, want %v", subsCalled, tc.wantSubsCalled)
			}
			if got.Tier != tc.wantTier || got.Status != tc.wantStatus || got.WillRenew != tc.wantWillRenew {
				t.Fatalf("entitlement = (%s, %s, willRenew=%v), want (%s, %s, willRenew=%v)",
					got.Tier, got.Status, got.WillRenew, tc.wantTier, tc.wantStatus, tc.wantWillRenew)
			}
			if tc.wantOriginalUserID != "" && got.OriginalAppUserID != tc.wantOriginalUserID {
				t.Fatalf("original_app_user_id = %q, want %q", got.OriginalAppUserID, tc.wantOriginalUserID)
			}
			if tc.wantExpiresAt != nil {
				if got.ExpiresAt == nil || !got.ExpiresAt.Equal(*tc.wantExpiresAt) {
					t.Fatalf("expires_at = %v, want %v", got.ExpiresAt, *tc.wantExpiresAt)
				}
			}
		})
	}
}

func TestRevenueCatDeleteCustomer(t *testing.T) {
	t.Parallel()

	const (
		testProjectID      = "proj48524acb"
		testEntitlementID  = "entl12345678"
		testEntitlementKey = "reflection_read_pro"
	)

	tests := []struct {
		name       string
		appUserID  string
		statusCode int
		body       string
		wantCalled bool
		wantErr    bool
	}{
		{
			name:       "200 customer deletion requested succeeds",
			appUserID:  "01950000-0000-7000-8000-000000000901",
			statusCode: http.StatusOK,
			body:       `{"object":"customer","id":"01950000-0000-7000-8000-000000000901","deleted_at":1796401831000}`,
			wantCalled: true,
			wantErr:    false,
		},
		{
			name:       "204 no content succeeds",
			appUserID:  "01950000-0000-7000-8000-000000000902",
			statusCode: http.StatusNoContent,
			wantCalled: true,
			wantErr:    false,
		},
		{
			name:       "404 live resource_missing customer succeeds idempotently",
			appUserID:  "01950000-0000-7000-8000-000000000903",
			statusCode: http.StatusNotFound,
			body:       `{"doc_url":"https://errors.rev.cat/resource-missing","message":"Could not find customer ID associated with this project","object":"error","retryable":false,"type":"resource_missing"}`,
			wantCalled: true,
			wantErr:    false,
		},
		{
			name:       "404 resource_not_found customer succeeds idempotently",
			appUserID:  "01950000-0000-7000-8000-000000000904",
			statusCode: http.StatusNotFound,
			body:       `{"object":"error","type":"resource_not_found","message":"Customer not found"}`,
			wantCalled: true,
			wantErr:    false,
		},
		{
			name:       "404 unknown project fails closed",
			appUserID:  "01950000-0000-7000-8000-000000000905",
			statusCode: http.StatusNotFound,
			body:       `{"object":"error","type":"resource_missing","message":"Could not find project"}`,
			wantCalled: true,
			wantErr:    true,
		},
		{
			name:       "404 non-JSON proxy page fails closed",
			appUserID:  "01950000-0000-7000-8000-000000000906",
			statusCode: http.StatusNotFound,
			body:       `<html>404 Not Found</html>`,
			wantCalled: true,
			wantErr:    true,
		},
		{
			name:       "403 missing write scope fails closed",
			appUserID:  "01950000-0000-7000-8000-000000000907",
			statusCode: http.StatusForbidden,
			body:       `{"object":"error","type":"authorization_error","message":"The API key needs at least the customer_information:customers:read_write permission defined"}`,
			wantCalled: true,
			wantErr:    true,
		},
		{
			name:       "500 upstream error fails closed",
			appUserID:  "01950000-0000-7000-8000-000000000908",
			statusCode: http.StatusInternalServerError,
			body:       `{"object":"error","type":"server_error"}`,
			wantCalled: true,
			wantErr:    true,
		},
		{
			name:       "empty app_user_id fails without calling RevenueCat",
			appUserID:  "   ",
			wantCalled: false,
			wantErr:    true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var (
				called    bool
				gotMethod string
				gotPath   string
				gotAuth   string
			)
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				called = true
				gotMethod = r.Method
				gotPath = r.URL.Path
				gotAuth = r.Header.Get("Authorization")
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.statusCode)
				if tc.body != "" {
					_, _ = w.Write([]byte(tc.body))
				}
			}))
			t.Cleanup(srv.Close)

			client, err := billing.NewRevenueCatClient(&billing.RevenueCatConfig{
				APIKey:               "sk_test_rc_v2_key",
				ProjectID:            testProjectID,
				BaseURL:              srv.URL,
				EntitlementID:        testEntitlementID,
				EntitlementLookupKey: testEntitlementKey,
				HTTPClient:           srv.Client(),
			})
			if err != nil {
				t.Fatalf("NewRevenueCatClient: %v", err)
			}

			err = client.DeleteCustomer(t.Context(), tc.appUserID)
			if called != tc.wantCalled {
				t.Fatalf("called = %v, want %v", called, tc.wantCalled)
			}
			if tc.wantCalled {
				wantPath := "/v2/projects/" + testProjectID + "/customers/" + strings.TrimSpace(tc.appUserID)
				if gotMethod != http.MethodDelete || gotPath != wantPath || gotAuth != "Bearer sk_test_rc_v2_key" {
					t.Fatalf("request = (%s %s, auth=%q), want (DELETE %s, Bearer sk_test_rc_v2_key)", gotMethod, gotPath, gotAuth, wantPath)
				}
			}
			if tc.wantErr && err == nil {
				t.Fatal("expected error, got nil")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("DeleteCustomer: %v", err)
			}
		})
	}
}

type fakeSubscriberClient struct {
	mu    sync.Mutex
	state *billing.SubscriberEntitlement
	err   error
	calls int
}

func (f *fakeSubscriberClient) GetSubscriber(_ context.Context, _ string, _ time.Time) (*billing.SubscriberEntitlement, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	if f.err != nil {
		return nil, f.err
	}
	cp := *f.state
	return &cp, nil
}

type stubAIProvider struct{}

func (stubAIProvider) TranscribeAudio(context.Context, *ai.TranscribeInput) (*ai.TranscribeResult, error) {
	return &ai.TranscribeResult{Transcript: "Transcript", Usage: ai.Usage{Model: ai.DefaultAIModel}}, nil
}

func (stubAIProvider) GenerateReflection(context.Context, *ai.ReflectInput) (*ai.ReflectResult, error) {
	return &ai.ReflectResult{
		WhatStayed:          "Key system insight.",
		WhereStuck:          "Friction point.",
		AhaMoments:          "Leverage point.",
		PersonalConnections: "Direct application.",
		SuggestedActions:    []string{"Apply leverage point."},
		SummaryShort:        "Summary.",
		Usage:               ai.Usage{Model: ai.DefaultAIModel},
	}, nil
}

func (stubAIProvider) GenerateInsight(context.Context, *ai.InsightInput) (*ai.InsightResult, error) {
	return &ai.InsightResult{KeyInsight: "Insight", Usage: ai.Usage{Model: ai.DefaultAIModel}}, nil
}

func (stubAIProvider) SuggestBookSkills(context.Context, *ai.SkillsInput) (*ai.SkillsResult, error) {
	return &ai.SkillsResult{Skills: []string{"Systems"}, Usage: ai.Usage{Model: ai.DefaultAIModel}}, nil
}

func (stubAIProvider) SummarizeNote(context.Context, *ai.SummarizeNoteInput) (*ai.SummarizeNoteResult, error) {
	return &ai.SummarizeNoteResult{Summary: "Summary", Usage: ai.Usage{Model: ai.DefaultAIModel}}, nil
}

func (stubAIProvider) AskBookNotes(context.Context, *ai.AskBookNotesInput) (*ai.AskBookNotesResult, error) {
	return &ai.AskBookNotesResult{Answer: "Grounded answer", Usage: ai.Usage{Model: ai.DefaultAIModel}}, nil
}

func (stubAIProvider) GenerateReflectQuestion(context.Context, *ai.ReflectQuestionInput) (*ai.ReflectQuestionResult, error) {
	return &ai.ReflectQuestionResult{Question: "Reflect question?", Usage: ai.Usage{Model: ai.DefaultAIModel}}, nil
}

func (stubAIProvider) SuggestActionOptions(context.Context, *ai.ActionOptionsInput) (*ai.ActionOptionsResult, error) {
	return &ai.ActionOptionsResult{Options: []string{"Action option."}, Usage: ai.Usage{Model: ai.DefaultAIModel}}, nil
}

type billingTestHarness struct {
	pool          *pgxpool.Pool
	rc            *fakeSubscriberClient
	signer        *auth.TokenSigner
	billingClient reflectionreadv1connect.BillingServiceClient
	meClient      reflectionreadv1connect.MeServiceClient
	syncClient    reflectionreadv1connect.SyncServiceClient
	aiClient      reflectionreadv1connect.AiServiceClient
	httpClient    *http.Client
	baseURL       string
	logBuf        *bytes.Buffer
	nowMu         sync.RWMutex
	now           time.Time
}

func (h *billingTestHarness) currentNow() time.Time {
	h.nowMu.RLock()
	defer h.nowMu.RUnlock()
	return h.now
}

func (h *billingTestHarness) advanceNow(d time.Duration) {
	h.nowMu.Lock()
	defer h.nowMu.Unlock()
	h.now = h.now.Add(d)
}

func newBillingHarness(t *testing.T, initialNow time.Time) *billingTestHarness {
	t.Helper()

	pool := openAppPool(t)
	h := &billingTestHarness{
		pool:   pool,
		rc:     new(fakeSubscriberClient),
		logBuf: new(bytes.Buffer),
		now:    initialNow,
	}

	logger := slog.New(slog.NewJSONHandler(h.logBuf, nil))
	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 24*time.Hour, h.currentNow)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	h.signer = signer

	limits := auth.DefaultQuotaLimits()
	meSvc := me.NewService(&me.ServiceConfig{
		Pool:        pool,
		QuotaLimits: limits,
		Now:         h.currentNow,
		Logger:      logger,
	})
	syncSvc := deltas.NewService(&deltas.ServiceConfig{
		Pool:        pool,
		QuotaLimits: limits,
		Now:         h.currentNow,
		Logger:      logger,
	})
	aiSvc := ai.NewService(&ai.ServiceConfig{
		Pool:        pool,
		Provider:    stubAIProvider{},
		QuotaLimits: limits,
		Now:         h.currentNow,
		Logger:      logger,
	})
	billingSvc := billing.NewService(&billing.ServiceConfig{
		Pool:                 pool,
		RevenueCat:           h.rc,
		EntitlementID:        "entl89c69535b2",
		EntitlementLookupKey: "pro",
		WebhookSecret:        testWebhookSecret,
		QuotaLimits:          limits,
		Now:                  h.currentNow,
		Logger:               logger,
	})

	handler := server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
		deltas.RegisterConnectRoutes(mux, syncSvc, signer)
		ai.RegisterConnectRoutes(mux, aiSvc, signer, meSvc, logger)
		billing.RegisterConnectRoutes(mux, billingSvc, signer)
		billing.RegisterWebhookRoute(mux, billingSvc, logger)
	})
	ts := httptest.NewUnstartedServer(handler)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	h2c := newH2CClient()
	h.baseURL = ts.URL
	h.httpClient = ts.Client()
	h.billingClient = reflectionreadv1connect.NewBillingServiceClient(h2c, ts.URL, connect.WithGRPC())
	h.meClient = reflectionreadv1connect.NewMeServiceClient(h2c, ts.URL, connect.WithGRPC())
	h.syncClient = reflectionreadv1connect.NewSyncServiceClient(h2c, ts.URL, connect.WithGRPC())
	h.aiClient = reflectionreadv1connect.NewAiServiceClient(h2c, ts.URL, connect.WithGRPC())
	return h
}

func (h *billingTestHarness) createUser(t *testing.T) (uuid.UUID, string) {
	t.Helper()
	uid := uuid.NewV7()
	err := db.WithTenantWriteTx(t.Context(), h.pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(),
			"INSERT INTO users (id, ai_consent_at, ai_consent_version) VALUES ($1, $2, $3)",
			uid.String(), h.currentNow(), auth.ActiveAIConsentVersion,
		); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(),
			"INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'free', 'active')",
			uid.String(),
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed user: %v", err)
	}
	t.Cleanup(func() {
		cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanCtx, h.pool, uid, func(tx pgx.Tx) error {
			_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", uid.String())
			return nil
		})
	})

	tok, err := h.signer.Issue(uid)
	if err != nil {
		t.Fatalf("issue token: %v", err)
	}
	return uid, tok
}

func authReq[T any](token string, msg *T) *connect.Request[T] {
	req := connect.NewRequest(msg)
	req.Header().Set("Authorization", "Bearer "+token)
	return req
}

func (h *billingTestHarness) postWebhook(t *testing.T, method, authHeader, body string) (int, []byte) {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), method, h.baseURL+"/v1/webhooks/revenuecat", strings.NewReader(body))
	if err != nil {
		t.Fatalf("new webhook request: %v", err)
	}
	if authHeader != "" {
		req.Header.Set("Authorization", authHeader)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := h.httpClient.Do(req)
	if err != nil {
		t.Fatalf("do webhook request: %v", err)
	}
	raw, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	return resp.StatusCode, raw
}

func TestSyncBillingUnlocksProAndDowngradesQuotas(t *testing.T) {
	startNow := time.Date(2098, time.June, 10, 12, 0, 0, 0, time.UTC)
	h := newBillingHarness(t, startNow)
	ctx := t.Context()
	userID, token := h.createUser(t)

	// Unauthenticated SyncBilling must fail with CodeUnauthenticated.
	if _, err := h.billingClient.SyncBilling(ctx, connect.NewRequest(&reflectionreadv1.SyncBillingRequest{})); connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("unauthenticated SyncBilling code = %v, want CodeUnauthenticated", connect.CodeOf(err))
	}

	// Upstream RevenueCat error maps to CodeUnavailable.
	h.rc.err = errors.New("revenuecat 503")
	if _, err := h.billingClient.SyncBilling(ctx, authReq(token, &reflectionreadv1.SyncBillingRequest{})); connect.CodeOf(err) != connect.CodeUnavailable {
		t.Fatalf("upstream error SyncBilling code = %v, want CodeUnavailable", connect.CodeOf(err))
	}
	h.rc.err = nil

	// Sandbox purchase sync immediately unlocks Pro tier and Pro quotas (120 voice min, 30 reflections, 30 insights).
	proExpiry := startNow.Add(30 * 24 * time.Hour)
	h.rc.state = &billing.SubscriberEntitlement{
		Tier:              "pro",
		Status:            "active",
		ExpiresAt:         new(proExpiry),
		WillRenew:         true,
		OriginalAppUserID: userID.String(),
		SyncedAt:          startNow,
	}

	syncResp, err := h.billingClient.SyncBilling(ctx, authReq(token, &reflectionreadv1.SyncBillingRequest{}))
	if err != nil {
		t.Fatalf("SyncBilling pro unlock: %v", err)
	}
	if syncResp.Msg.GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO ||
		syncResp.Msg.GetEntitlement().GetStatus() != reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE ||
		!syncResp.Msg.GetEntitlement().GetWillRenew() {
		t.Fatalf("unexpected pro entitlement: %+v", syncResp.Msg.GetEntitlement())
	}
	if syncResp.Msg.GetQuota().GetVoiceMinutesLimit() != 120 ||
		syncResp.Msg.GetQuota().GetReflectionsLimit() != 30 ||
		syncResp.Msg.GetQuota().GetInsightsLimit() != 30 {
		t.Fatalf("pro quota = (%d, %d, %d), want (120, 30, 30)",
			syncResp.Msg.GetQuota().GetVoiceMinutesLimit(),
			syncResp.Msg.GetQuota().GetReflectionsLimit(),
			syncResp.Msg.GetQuota().GetInsightsLimit())
	}

	// GetMe and SyncService.PullRecords both reflect the unlocked Pro entitlement and quota.
	meResp, err := h.meClient.GetMe(ctx, authReq(token, &reflectionreadv1.GetMeRequest{}))
	if err != nil {
		t.Fatalf("GetMe after SyncBilling: %v", err)
	}
	if meResp.Msg.GetProfile().GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO ||
		meResp.Msg.GetProfile().GetQuota().GetReflectionsLimit() != 30 ||
		meResp.Msg.GetProfile().GetQuota().GetInsightsLimit() != 30 {
		t.Fatalf("GetMe did not reflect Pro: %+v", meResp.Msg.GetProfile())
	}

	pullResp, err := h.syncClient.PullRecords(ctx, authReq(token, &reflectionreadv1.PullRecordsRequest{Cursor: 0}))
	if err != nil {
		t.Fatalf("PullRecords after SyncBilling: %v", err)
	}
	if pullResp.Msg.GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO {
		t.Fatalf("PullRecords entitlement = %+v, want PRO", pullResp.Msg.GetEntitlement())
	}

	// Stale SyncBilling snapshot older than last_event_at must not overwrite newer entitlement state.
	h.rc.state = &billing.SubscriberEntitlement{
		Tier:              "free",
		Status:            "active",
		WillRenew:         false,
		OriginalAppUserID: userID.String(),
		SyncedAt:          startNow.Add(-time.Minute),
	}
	staleResp, err := h.billingClient.SyncBilling(ctx, authReq(token, &reflectionreadv1.SyncBillingRequest{}))
	if err != nil {
		t.Fatalf("SyncBilling stale snapshot: %v", err)
	}
	if staleResp.Msg.GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO {
		t.Fatalf("stale SyncBilling clobbered newer Pro entitlement: %+v", staleResp.Msg.GetEntitlement())
	}

	// SyncBilling with revoked state drops user immediately back to Free limits.
	h.rc.state = &billing.SubscriberEntitlement{
		Tier:              "free",
		Status:            "revoked",
		WillRenew:         false,
		OriginalAppUserID: userID.String(),
		SyncedAt:          startNow.Add(time.Minute),
	}
	downgradeResp, err := h.billingClient.SyncBilling(ctx, authReq(token, &reflectionreadv1.SyncBillingRequest{}))
	if err != nil {
		t.Fatalf("SyncBilling revoke: %v", err)
	}
	if downgradeResp.Msg.GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_FREE ||
		downgradeResp.Msg.GetEntitlement().GetStatus() != reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_REVOKED ||
		downgradeResp.Msg.GetQuota().GetVoiceMinutesLimit() != 5 ||
		downgradeResp.Msg.GetQuota().GetReflectionsLimit() != 2 ||
		downgradeResp.Msg.GetQuota().GetInsightsLimit() != 2 {
		t.Fatalf("unexpected downgrade response: %+v", downgradeResp.Msg)
	}
}

func TestRevenueCatWebhookAuthAndValidation(t *testing.T) {
	h := newBillingHarness(t, time.Date(2098, time.June, 11, 12, 0, 0, 0, time.UTC))
	uid, _ := h.createUser(t)

	validEvent := fmt.Sprintf(`{"api_version":"1.0","event":{"id":"evt-auth-1","type":"TEST","app_user_id":%q,"extra_rc_field":"ignored"}}`, uid.String())

	tests := []struct {
		name       string
		method     string
		authHeader string
		body       string
		wantStatus int
		wantCode   string
	}{
		{
			name:       "rejects GET with 405 method_not_allowed",
			method:     http.MethodGet,
			authHeader: testWebhookSecret,
			wantStatus: http.StatusMethodNotAllowed,
			wantCode:   "method_not_allowed",
		},
		{
			name:       "rejects missing Authorization header with 401",
			method:     http.MethodPost,
			body:       validEvent,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:       "rejects invalid Authorization secret with 401",
			method:     http.MethodPost,
			authHeader: "wrong-secret",
			body:       validEvent,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:       "accepts exact shared Authorization secret",
			method:     http.MethodPost,
			authHeader: testWebhookSecret,
			body:       validEvent,
			wantStatus: http.StatusOK,
		},
		{
			name:       "accepts Bearer-prefixed Authorization secret",
			method:     http.MethodPost,
			authHeader: "Bearer " + testWebhookSecret,
			body:       `{"api_version":"1.0","event":{"id":"evt-auth-2","type":"TEST","app_user_id":"1234567890"}}`,
			wantStatus: http.StatusOK,
		},
		{
			name:       "rejects malformed JSON with 400",
			method:     http.MethodPost,
			authHeader: testWebhookSecret,
			body:       `{"api_version":`,
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "rejects missing api_version with 400",
			method:     http.MethodPost,
			authHeader: testWebhookSecret,
			body:       fmt.Sprintf(`{"event":{"id":"evt-1","type":"INITIAL_PURCHASE","app_user_id":%q}}`, uid.String()),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "rejects missing event.id with 400",
			method:     http.MethodPost,
			authHeader: testWebhookSecret,
			body:       fmt.Sprintf(`{"api_version":"1.0","event":{"type":"INITIAL_PURCHASE","app_user_id":%q}}`, uid.String()),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "acknowledges anonymous non-UUID app_user_id without failing",
			method:     http.MethodPost,
			authHeader: testWebhookSecret,
			body:       `{"api_version":"1.0","event":{"id":"evt-anon-1","type":"INITIAL_PURCHASE","app_user_id":"$RCAnonymousID:abc123"}}`,
			wantStatus: http.StatusOK,
		},
		{
			name:       "acknowledges deleted unknown user UUID without failing",
			method:     http.MethodPost,
			authHeader: testWebhookSecret,
			body:       fmt.Sprintf(`{"api_version":"1.0","event":{"id":"evt-deleted-1","type":"EXPIRATION","app_user_id":%q}}`, uuid.NewV7().String()),
			wantStatus: http.StatusOK,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			status, raw := h.postWebhook(t, tc.method, tc.authHeader, tc.body)
			if status != tc.wantStatus {
				t.Fatalf("status = %d, want %d (body: %s)", status, tc.wantStatus, raw)
			}
			if tc.wantCode != "" {
				var env struct {
					Error struct {
						Code string `json:"code"`
					} `json:"error"`
				}
				if err := json.Unmarshal(raw, &env); err != nil {
					t.Fatalf("decode error envelope: %v", err)
				}
				if env.Error.Code != tc.wantCode {
					t.Fatalf("error code = %q, want %q", env.Error.Code, tc.wantCode)
				}
				return
			}
			var ack struct {
				Status    string `json:"status"`
				Duplicate bool   `json:"duplicate"`
			}
			if err := json.Unmarshal(raw, &ack); err != nil {
				t.Fatalf("decode webhook ack: %v (body: %s)", err, raw)
			}
			if ack.Status != "ok" {
				t.Fatalf("ack status = %q, want ok", ack.Status)
			}
		})
	}

	if strings.Contains(h.logBuf.String(), testWebhookSecret) {
		t.Fatalf("webhook log leaked secret: %s", h.logBuf.String())
	}
}

func TestRevenueCatWebhookLifecycleIdempotencyOutOfOrderAndQuotas(t *testing.T) {
	baseNow := time.Date(2098, time.June, 12, 12, 0, 0, 0, time.UTC)
	h := newBillingHarness(t, baseNow)
	ctx := t.Context()
	userID, token := h.createUser(t)

	// Seed 2 billed reflections in the current month so Free tier (2/mo) is already exhausted while Pro (30/mo) allows more.
	err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		for i := range 2 {
			if _, err := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, $3, 'reflect', 'gemini-helium', 100, $4)`,
				uuid.NewV7().String(), userID.String(), fmt.Sprintf("pre-reflect-%d", i), baseNow,
			); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("seed monthly reflections: %v", err)
	}

	exp1 := baseNow.Add(30 * 24 * time.Hour)
	exp2 := baseNow.Add(60 * 24 * time.Hour)
	graceExp := baseNow.Add(35 * 24 * time.Hour)

	steps := []struct {
		name               string
		payload            string
		wantDuplicate      bool
		wantTier           reflectionreadv1.SubscriptionTier
		wantStatus         reflectionreadv1.EntitlementStatus
		wantWillRenew      bool
		wantReflectLimit   int32
		wantVoiceLimit     int32
		wantExpiresAt      *time.Time
		checkQuotaEnforced bool
		wantQuotaAllowed   bool
	}{
		{
			name: "INITIAL_PURCHASE unlocks pro active",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-001",
					"type": "INITIAL_PURCHASE",
					"app_user_id": %q,
					"original_app_user_id": "rc-orig-1",
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.UnixMilli(), exp1.UnixMilli()),
			wantDuplicate:    false,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE,
			wantWillRenew:    true,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(exp1),
		},
		{
			name: "duplicate INITIAL_PURCHASE replay returns duplicate=true with no side effects",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-001",
					"type": "INITIAL_PURCHASE",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.UnixMilli(), exp1.UnixMilli()),
			wantDuplicate:    true,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE,
			wantWillRenew:    true,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(exp1),
		},
		{
			name: "RENEWAL extends expiration",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-002",
					"type": "RENEWAL",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.Add(10*time.Second).UnixMilli(), exp2.UnixMilli()),
			wantDuplicate:    false,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE,
			wantWillRenew:    true,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(exp2),
		},
		{
			name: "out-of-order delayed EXPIRATION does not overwrite newer RENEWAL",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-003-stale",
					"type": "EXPIRATION",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d,
					"expiration_reason": "UNSUBSCRIBE"
				}
			}`, userID.String(), baseNow.Add(5*time.Second).UnixMilli(), baseNow.UnixMilli()),
			wantDuplicate:    false,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE,
			wantWillRenew:    true,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(exp2),
		},
		{
			name: "BILLING_ISSUE transitions to grace_period and preserves Pro limits",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-004",
					"type": "BILLING_ISSUE",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d,
					"grace_period_expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.Add(20*time.Second).UnixMilli(), exp1.UnixMilli(), graceExp.UnixMilli()),
			wantDuplicate:    false,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_GRACE_PERIOD,
			wantWillRenew:    true,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(graceExp),
		},
		{
			name: "CANCELLATION UNSUBSCRIBE during grace_period preserves grace_period with will_renew=false",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-005",
					"type": "CANCELLATION",
					"cancel_reason": "UNSUBSCRIBE",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d,
					"grace_period_expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.Add(30*time.Second).UnixMilli(), baseNow.Add(-time.Hour).UnixMilli(), graceExp.UnixMilli()),
			wantDuplicate:    false,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_GRACE_PERIOD,
			wantWillRenew:    false,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(graceExp),
		},
		{
			name: "unrelated entitlement_ids event does not modify Pro entitlement",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-006-other",
					"type": "EXPIRATION",
					"app_user_id": %q,
					"entitlement_ids": ["other_feature"],
					"event_timestamp_ms": %d
				}
			}`, userID.String(), baseNow.Add(35*time.Second).UnixMilli()),
			wantDuplicate:    false,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_GRACE_PERIOD,
			wantWillRenew:    false,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(graceExp),
		},
		{
			name: "CANCELLATION CUSTOMER_SUPPORT refund revokes immediately and enforces Free cap",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-007-refund",
					"type": "CANCELLATION",
					"cancel_reason": "CUSTOMER_SUPPORT",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.Add(40*time.Second).UnixMilli(), exp2.UnixMilli()),
			wantDuplicate:      false,
			wantTier:           reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_FREE,
			wantStatus:         reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_REVOKED,
			wantWillRenew:      false,
			wantReflectLimit:   2,
			wantVoiceLimit:     5,
			checkQuotaEnforced: true,
			wantQuotaAllowed:   false,
		},
		{
			name: "re-purchase restores Pro active",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-008-repurchase",
					"type": "INITIAL_PURCHASE",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.Add(45*time.Second).UnixMilli(), exp2.UnixMilli()),
			wantDuplicate:    false,
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE,
			wantWillRenew:    true,
			wantReflectLimit: 30,
			wantVoiceLimit:   120,
			wantExpiresAt:    new(exp2),
		},
		{
			name: "EXPIRATION drops re-purchased subscription to free expired and enforces Free cap",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-009-expire",
					"type": "EXPIRATION",
					"expiration_reason": "UNSUBSCRIBE",
					"app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d
				}
			}`, userID.String(), baseNow.Add(50*time.Second).UnixMilli(), baseNow.Add(48*time.Second).UnixMilli()),
			wantDuplicate:      false,
			wantTier:           reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_FREE,
			wantStatus:         reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_EXPIRED,
			wantWillRenew:      false,
			wantReflectLimit:   2,
			wantVoiceLimit:     5,
			checkQuotaEnforced: true,
			wantQuotaAllowed:   false,
		},
	}

	for _, tc := range steps {
		t.Run(tc.name, func(t *testing.T) {
			status, raw := h.postWebhook(t, http.MethodPost, testWebhookSecret, tc.payload)
			if status != http.StatusOK {
				t.Fatalf("status = %d, want 200 (body: %s)", status, raw)
			}
			var ack struct {
				Status    string `json:"status"`
				Duplicate bool   `json:"duplicate"`
			}
			if err := json.Unmarshal(raw, &ack); err != nil {
				t.Fatalf("decode ack: %v", err)
			}
			if ack.Status != "ok" || ack.Duplicate != tc.wantDuplicate {
				t.Fatalf("ack = %+v, want status=ok duplicate=%v", ack, tc.wantDuplicate)
			}

			meResp, err := h.meClient.GetMe(ctx, authReq(token, &reflectionreadv1.GetMeRequest{}))
			if err != nil {
				t.Fatalf("GetMe: %v", err)
			}
			ent := meResp.Msg.GetProfile().GetEntitlement()
			quota := meResp.Msg.GetProfile().GetQuota()
			if ent.GetTier() != tc.wantTier || ent.GetStatus() != tc.wantStatus || ent.GetWillRenew() != tc.wantWillRenew {
				t.Fatalf("entitlement = (%v, %v, renew=%v), want (%v, %v, renew=%v)",
					ent.GetTier(), ent.GetStatus(), ent.GetWillRenew(), tc.wantTier, tc.wantStatus, tc.wantWillRenew)
			}
			if quota.GetReflectionsLimit() != tc.wantReflectLimit || quota.GetVoiceMinutesLimit() != tc.wantVoiceLimit {
				t.Fatalf("quota limits = (%d, %d), want (%d, %d)",
					quota.GetVoiceMinutesLimit(), quota.GetReflectionsLimit(), tc.wantVoiceLimit, tc.wantReflectLimit)
			}
			if tc.wantExpiresAt != nil {
				if ent.GetExpiresAt() == nil || !ent.GetExpiresAt().AsTime().Equal(*tc.wantExpiresAt) {
					t.Fatalf("expires_at = %v, want %v", ent.GetExpiresAt().AsTime(), *tc.wantExpiresAt)
				}
			}

			if tc.checkQuotaEnforced {
				_, genErr := h.aiClient.GenerateReflection(ctx, authReq(token, &reflectionreadv1.GenerateReflectionRequest{
					BookTitle:  "Thinking in Systems",
					BookAuthor: "Donella Meadows",
					Notes: []*reflectionreadv1.StatelessBookNote{
						{Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Leverage points matter."},
					},
				}))
				if !tc.wantQuotaAllowed && connect.CodeOf(genErr) != connect.CodeResourceExhausted {
					t.Fatalf("GenerateReflection under Free cap code = %v (err=%v), want CodeResourceExhausted", connect.CodeOf(genErr), genErr)
				}
				if tc.wantQuotaAllowed && genErr != nil {
					t.Fatalf("GenerateReflection under Pro cap failed: %v", genErr)
				}
			}
		})
	}

	// Verify iap_events recorded exactly 9 unique event_ids (evt-001 was not duplicated).
	var eventCount int
	err = db.WithTenantSnapshotTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, "SELECT count(*) FROM iap_events").Scan(&eventCount)
	})
	if err != nil {
		t.Fatalf("count iap_events: %v", err)
	}
	if eventCount != 9 {
		t.Fatalf("iap_events count = %d, want 9", eventCount)
	}
}

func TestReadTimeExpirationDropsUserToFreeLimits(t *testing.T) {
	now := time.Date(2098, time.June, 15, 12, 0, 0, 0, time.UTC)
	h := newBillingHarness(t, now)
	ctx := t.Context()
	userID, token := h.createUser(t)

	// Simulate an active Pro row whose expires_at is 1 minute in the future, then advance clock past expiry.
	expAt := now.Add(time.Minute)
	err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(ctx,
			"UPDATE entitlements SET tier = 'pro', status = 'active', expires_at = $2, will_renew = false WHERE user_id = $1",
			userID.String(), expAt,
		)
		return execErr
	})
	if err != nil {
		t.Fatalf("seed expiring pro entitlement: %v", err)
	}

	// Before expiry: Pro limits apply.
	beforeResp, err := h.meClient.GetMe(ctx, authReq(token, &reflectionreadv1.GetMeRequest{}))
	if err != nil {
		t.Fatalf("GetMe before expiry: %v", err)
	}
	if beforeResp.Msg.GetProfile().GetQuota().GetReflectionsLimit() != 30 {
		t.Fatalf("before expiry reflections limit = %d, want 30", beforeResp.Msg.GetProfile().GetQuota().GetReflectionsLimit())
	}

	// Advance clock past expires_at without waiting for webhook -> Free limits apply immediately.
	h.advanceNow(2 * time.Minute)
	afterResp, err := h.meClient.GetMe(ctx, authReq(token, &reflectionreadv1.GetMeRequest{}))
	if err != nil {
		t.Fatalf("GetMe after expiry: %v", err)
	}
	if afterResp.Msg.GetProfile().GetQuota().GetVoiceMinutesLimit() != 5 ||
		afterResp.Msg.GetProfile().GetQuota().GetReflectionsLimit() != 2 ||
		afterResp.Msg.GetProfile().GetQuota().GetInsightsLimit() != 2 {
		t.Fatalf("after expiry quota = (%d, %d, %d), want (5, 2, 2)",
			afterResp.Msg.GetProfile().GetQuota().GetVoiceMinutesLimit(),
			afterResp.Msg.GetProfile().GetQuota().GetReflectionsLimit(),
			afterResp.Msg.GetProfile().GetQuota().GetInsightsLimit())
	}
}

func TestPromotionalGrantWebhookUnlocksOneMonthProAndExpiresToFree(t *testing.T) {
	baseNow := time.Date(2098, time.July, 1, 12, 0, 0, 0, time.UTC)
	h := newBillingHarness(t, baseNow)
	ctx := t.Context()
	userID, token := h.createUser(t)
	promoExpiry := baseNow.Add(30 * 24 * time.Hour)

	cases := []struct {
		name             string
		payload          string
		wantTier         reflectionreadv1.SubscriptionTier
		wantStatus       reflectionreadv1.EntitlementStatus
		wantWillRenew    bool
		wantVoiceLimit   int32
		wantReflectLimit int32
	}{
		{
			name: "1-month RevenueCat promotional grant unlocks pro non-renewing",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-promo-grant-1",
					"type": "NON_RENEWING_PURCHASE",
					"store": "PROMOTIONAL",
					"period_type": "PROMOTIONAL",
					"app_user_id": %q,
					"original_app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d
				}
			}`, userID.String(), userID.String(), baseNow.UnixMilli(), promoExpiry.UnixMilli()),
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE,
			wantWillRenew:    false,
			wantVoiceLimit:   120,
			wantReflectLimit: 30,
		},
		{
			name: "promotional grant expiration returns user to free limits",
			payload: fmt.Sprintf(`{
				"api_version": "1.0",
				"event": {
					"id": "evt-promo-exp-1",
					"type": "EXPIRATION",
					"store": "PROMOTIONAL",
					"period_type": "PROMOTIONAL",
					"app_user_id": %q,
					"original_app_user_id": %q,
					"entitlement_ids": ["pro"],
					"event_timestamp_ms": %d,
					"expiration_at_ms": %d,
					"expiration_reason": "UNSUBSCRIBE"
				}
			}`, userID.String(), userID.String(), promoExpiry.Add(time.Minute).UnixMilli(), promoExpiry.UnixMilli()),
			wantTier:         reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_FREE,
			wantStatus:       reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_EXPIRED,
			wantWillRenew:    false,
			wantVoiceLimit:   5,
			wantReflectLimit: 2,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			status, raw := h.postWebhook(t, http.MethodPost, "Bearer "+testWebhookSecret, tc.payload)
			if status != http.StatusOK {
				t.Fatalf("webhook status = %d, want 200 (body: %s)", status, raw)
			}

			meResp, err := h.meClient.GetMe(ctx, authReq(token, &reflectionreadv1.GetMeRequest{}))
			if err != nil {
				t.Fatalf("GetMe: %v", err)
			}
			ent := meResp.Msg.GetProfile().GetEntitlement()
			quota := meResp.Msg.GetProfile().GetQuota()
			if ent.GetTier() != tc.wantTier || ent.GetStatus() != tc.wantStatus || ent.GetWillRenew() != tc.wantWillRenew {
				t.Fatalf("entitlement = (%v, %v, willRenew=%v), want (%v, %v, willRenew=%v)",
					ent.GetTier(), ent.GetStatus(), ent.GetWillRenew(), tc.wantTier, tc.wantStatus, tc.wantWillRenew)
			}
			if quota.GetVoiceMinutesLimit() != tc.wantVoiceLimit || quota.GetReflectionsLimit() != tc.wantReflectLimit {
				t.Fatalf("quota = (%d, %d), want (%d, %d)",
					quota.GetVoiceMinutesLimit(), quota.GetReflectionsLimit(), tc.wantVoiceLimit, tc.wantReflectLimit)
			}
		})
	}
}
