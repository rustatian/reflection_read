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
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/billing"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/library"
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

func TestRevenueCatHTTPClient(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 10, 12, 0, 0, 0, time.UTC)
	future := now.Add(30 * 24 * time.Hour)
	graceFuture := now.Add(5 * 24 * time.Hour)
	past := now.Add(-24 * time.Hour)

	tests := []struct {
		name          string
		statusCode    int
		responseBody  string
		wantErr       bool
		wantTier      string
		wantStatus    string
		wantWillRenew bool
		wantExpiresAt *time.Time
	}{
		{
			name:       "active auto-renewing pro subscription",
			statusCode: http.StatusOK,
			responseBody: fmt.Sprintf(`{
				"request_date": %q,
				"subscriber": {
					"original_app_user_id": "orig-user-1",
					"entitlements": {
						"pro": {
							"expires_date": %q,
							"grace_period_expires_date": null,
							"product_identifier": "com.reflectionread.pro.monthly",
							"purchase_date": %q
						}
					},
					"subscriptions": {
						"com.reflectionread.pro.monthly": {
							"expires_date": %q,
							"purchase_date": %q,
							"unsubscribe_detected_at": null,
							"billing_issues_detected_at": null,
							"refunded_at": null
						}
					}
				}
			}`, now.Format(time.RFC3339), future.Format(time.RFC3339), past.Format(time.RFC3339), future.Format(time.RFC3339), past.Format(time.RFC3339)),
			wantTier:      "pro",
			wantStatus:    "active",
			wantWillRenew: true,
			wantExpiresAt: new(future),
		},
		{
			name:       "canceled subscription still active until period end",
			statusCode: http.StatusOK,
			responseBody: fmt.Sprintf(`{
				"request_date": %q,
				"subscriber": {
					"original_app_user_id": "orig-user-2",
					"entitlements": {
						"pro": {
							"expires_date": %q,
							"product_identifier": "com.reflectionread.pro.yearly"
						}
					},
					"subscriptions": {
						"com.reflectionread.pro.yearly": {
							"expires_date": %q,
							"purchase_date": %q,
							"unsubscribe_detected_at": %q
						}
					}
				}
			}`, now.Format(time.RFC3339), future.Format(time.RFC3339), future.Format(time.RFC3339), past.Format(time.RFC3339), now.Add(-time.Hour).Format(time.RFC3339)),
			wantTier:      "pro",
			wantStatus:    "active",
			wantWillRenew: false,
			wantExpiresAt: new(future),
		},
		{
			name:       "active grace period keeps pro access until grace period expiry",
			statusCode: http.StatusOK,
			responseBody: fmt.Sprintf(`{
				"request_date": %q,
				"subscriber": {
					"original_app_user_id": "orig-user-3",
					"entitlements": {
						"pro": {
							"expires_date": %q,
							"grace_period_expires_date": %q,
							"product_identifier": "com.reflectionread.pro.monthly"
						}
					},
					"subscriptions": {
						"com.reflectionread.pro.monthly": {
							"expires_date": %q,
							"grace_period_expires_date": %q,
							"billing_issues_detected_at": %q
						}
					}
				}
			}`, now.Format(time.RFC3339), past.Format(time.RFC3339), graceFuture.Format(time.RFC3339), past.Format(time.RFC3339), graceFuture.Format(time.RFC3339), now.Add(-2*time.Hour).Format(time.RFC3339)),
			wantTier:      "pro",
			wantStatus:    "grace_period",
			wantWillRenew: true,
			wantExpiresAt: new(graceFuture),
		},
		{
			name:       "refunded subscription revokes access immediately",
			statusCode: http.StatusOK,
			responseBody: fmt.Sprintf(`{
				"request_date": %q,
				"subscriber": {
					"original_app_user_id": "orig-user-4",
					"entitlements": {
						"pro": {
							"expires_date": %q,
							"product_identifier": "com.reflectionread.pro.yearly"
						}
					},
					"subscriptions": {
						"com.reflectionread.pro.yearly": {
							"expires_date": %q,
							"purchase_date": %q,
							"refunded_at": %q
						}
					}
				}
			}`, now.Format(time.RFC3339), future.Format(time.RFC3339), future.Format(time.RFC3339), past.Format(time.RFC3339), now.Add(-time.Minute).Format(time.RFC3339)),
			wantTier:      "free",
			wantStatus:    "revoked",
			wantWillRenew: false,
		},
		{
			name:       "expired subscription drops back to free expired",
			statusCode: http.StatusOK,
			responseBody: fmt.Sprintf(`{
				"request_date": %q,
				"subscriber": {
					"original_app_user_id": "orig-user-5",
					"entitlements": {
						"pro": {
							"expires_date": %q,
							"product_identifier": "com.reflectionread.pro.monthly"
						}
					},
					"subscriptions": {
						"com.reflectionread.pro.monthly": {
							"expires_date": %q,
							"purchase_date": %q
						}
					}
				}
			}`, now.Format(time.RFC3339), past.Format(time.RFC3339), past.Format(time.RFC3339), past.Add(-30*24*time.Hour).Format(time.RFC3339)),
			wantTier:      "free",
			wantStatus:    "expired",
			wantWillRenew: false,
			wantExpiresAt: new(past),
		},
		{
			name:       "no pro entitlement returns free active",
			statusCode: http.StatusOK,
			responseBody: fmt.Sprintf(`{
				"request_date": %q,
				"subscriber": {
					"original_app_user_id": "orig-user-6",
					"entitlements": {},
					"subscriptions": {}
				}
			}`, now.Format(time.RFC3339)),
			wantTier:      "free",
			wantStatus:    "active",
			wantWillRenew: false,
		},
		{
			name:       "404 subscriber returns free active",
			statusCode: http.StatusNotFound,
			wantTier:   "free",
			wantStatus: "active",
		},
		{
			name:       "upstream 500 returns error",
			statusCode: http.StatusInternalServerError,
			wantErr:    true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var gotAuth, gotPath string
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				gotAuth = r.Header.Get("Authorization")
				gotPath = r.URL.Path
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.statusCode)
				_, _ = w.Write([]byte(tc.responseBody))
			}))
			t.Cleanup(srv.Close)

			client, err := billing.NewRevenueCatClient(&billing.RevenueCatConfig{
				APIKey:        "sk_test_rc_key",
				BaseURL:       srv.URL,
				EntitlementID: "pro",
				HTTPClient:    srv.Client(),
			})
			if err != nil {
				t.Fatalf("NewRevenueCatClient: %v", err)
			}

			appUserID := uuid.NewV7().String()
			got, err := client.GetSubscriber(t.Context(), appUserID, now)
			if tc.wantErr {
				if err == nil {
					t.Fatal("expected error, got nil")
				}
				return
			}
			if err != nil {
				t.Fatalf("GetSubscriber: %v", err)
			}
			if gotAuth != "Bearer sk_test_rc_key" {
				t.Fatalf("Authorization = %q, want Bearer sk_test_rc_key", gotAuth)
			}
			if gotPath != "/v1/subscribers/"+appUserID {
				t.Fatalf("path = %q, want /v1/subscribers/%s", gotPath, appUserID)
			}
			if got.Tier != tc.wantTier || got.Status != tc.wantStatus || got.WillRenew != tc.wantWillRenew {
				t.Fatalf("entitlement = (%s, %s, willRenew=%v), want (%s, %s, willRenew=%v)",
					got.Tier, got.Status, got.WillRenew, tc.wantTier, tc.wantStatus, tc.wantWillRenew)
			}
			if tc.wantExpiresAt != nil {
				if got.ExpiresAt == nil || !got.ExpiresAt.Equal(*tc.wantExpiresAt) {
					t.Fatalf("expires_at = %v, want %v", got.ExpiresAt, *tc.wantExpiresAt)
				}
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

type noopReflectEnqueuer struct{}

func (noopReflectEnqueuer) EnqueueReflect(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, string) error {
	return nil
}

type billingTestHarness struct {
	pool          *pgxpool.Pool
	rc            *fakeSubscriberClient
	signer        *auth.TokenSigner
	billingClient reflectionreadv1connect.BillingServiceClient
	meClient      reflectionreadv1connect.MeServiceClient
	syncClient    reflectionreadv1connect.SyncServiceClient
	libClient     reflectionreadv1connect.LibraryServiceClient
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
	libSvc := library.NewService(&library.ServiceConfig{
		Pool:                 pool,
		ReflectEnqueuer:      noopReflectEnqueuer{},
		FreeReflectionsLimit: limits.FreeReflections,
		ProReflectionsLimit:  limits.ProReflections,
		ReflectionCooldown:   time.Second,
		Now:                  h.currentNow,
		Logger:               logger,
	})
	billingSvc := billing.NewService(&billing.ServiceConfig{
		Pool:          pool,
		RevenueCat:    h.rc,
		EntitlementID: "pro",
		WebhookSecret: testWebhookSecret,
		QuotaLimits:   limits,
		Now:           h.currentNow,
		Logger:        logger,
	})

	handler := server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
		deltas.RegisterConnectRoutes(mux, syncSvc, signer)
		library.RegisterConnectRoutes(mux, libSvc, signer, meSvc, logger)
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
	h.libClient = reflectionreadv1connect.NewLibraryServiceClient(h2c, ts.URL, connect.WithGRPC())
	return h
}

func (h *billingTestHarness) createUser(t *testing.T) (uuid.UUID, string) {
	t.Helper()
	uid := uuid.NewV7()
	err := db.WithTenantWriteTx(t.Context(), h.pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(),
			"INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Billing Reader', $2)",
			uid.String(), h.currentNow(),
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

	// Sandbox purchase sync immediately unlocks Pro tier and Pro quotas (300 voice min, 150 reflections).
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
	if syncResp.Msg.GetQuota().GetVoiceMinutesLimit() != 300 || syncResp.Msg.GetQuota().GetReflectionsLimit() != 150 {
		t.Fatalf("pro quota = (%d, %d), want (300, 150)",
			syncResp.Msg.GetQuota().GetVoiceMinutesLimit(), syncResp.Msg.GetQuota().GetReflectionsLimit())
	}

	// GetMe and SyncService.PullDelta both reflect the unlocked Pro entitlement and quota.
	meResp, err := h.meClient.GetMe(ctx, authReq(token, &reflectionreadv1.GetMeRequest{}))
	if err != nil {
		t.Fatalf("GetMe after SyncBilling: %v", err)
	}
	if meResp.Msg.GetProfile().GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO ||
		meResp.Msg.GetProfile().GetQuota().GetReflectionsLimit() != 150 {
		t.Fatalf("GetMe did not reflect Pro: %+v", meResp.Msg.GetProfile())
	}

	deltaResp, err := h.syncClient.PullDelta(ctx, authReq(token, &reflectionreadv1.PullDeltaRequest{Cursor: 0}))
	if err != nil {
		t.Fatalf("PullDelta after SyncBilling: %v", err)
	}
	if deltaResp.Msg.GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO {
		t.Fatalf("PullDelta entitlement = %+v, want PRO", deltaResp.Msg.GetEntitlement())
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
		downgradeResp.Msg.GetQuota().GetVoiceMinutesLimit() != 10 ||
		downgradeResp.Msg.GetQuota().GetReflectionsLimit() != 2 {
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

	// Seed 2 billed reflections in the current month so Free tier (2/mo) is already exhausted while Pro (150/mo) allows more.
	bookID := uuid.NewV7().String()
	if _, err := h.libClient.AddBook(ctx, authReq(token, &reflectionreadv1.AddBookRequest{
		Id:     bookID,
		Title:  "Thinking in Systems",
		Author: "Donella Meadows",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READING,
	})); err != nil {
		t.Fatalf("AddBook: %v", err)
	}
	if _, err := h.libClient.CreateTextNote(ctx, authReq(token, &reflectionreadv1.CreateTextNoteRequest{
		Id:         uuid.NewV7().String(),
		UserBookId: bookID,
		Content:    "Leverage points matter.",
	})); err != nil {
		t.Fatalf("CreateTextNote: %v", err)
	}
	err := db.WithTenantWriteTx(ctx, h.pool, userID, func(tx pgx.Tx) error {
		for i := range 2 {
			if _, err := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, $3, 'reflect', 'gemini-4-hydrogen', 100, $4)`,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantVoiceLimit:     10,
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
			wantReflectLimit: 150,
			wantVoiceLimit:   300,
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
			wantVoiceLimit:     10,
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
				_, genErr := h.libClient.GenerateBookReflection(ctx, authReq(token, &reflectionreadv1.GenerateBookReflectionRequest{
					UserBookId: bookID,
				}))
				if !tc.wantQuotaAllowed && connect.CodeOf(genErr) != connect.CodeResourceExhausted {
					t.Fatalf("GenerateBookReflection under Free cap code = %v (err=%v), want CodeResourceExhausted", connect.CodeOf(genErr), genErr)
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
	if beforeResp.Msg.GetProfile().GetQuota().GetReflectionsLimit() != 150 {
		t.Fatalf("before expiry reflections limit = %d, want 150", beforeResp.Msg.GetProfile().GetQuota().GetReflectionsLimit())
	}

	// Advance clock past expires_at without waiting for webhook -> Free limits apply immediately.
	h.advanceNow(2 * time.Minute)
	afterResp, err := h.meClient.GetMe(ctx, authReq(token, &reflectionreadv1.GetMeRequest{}))
	if err != nil {
		t.Fatalf("GetMe after expiry: %v", err)
	}
	if afterResp.Msg.GetProfile().GetQuota().GetVoiceMinutesLimit() != 10 ||
		afterResp.Msg.GetProfile().GetQuota().GetReflectionsLimit() != 2 {
		t.Fatalf("after expiry quota = (%d, %d), want (10, 2)",
			afterResp.Msg.GetProfile().GetQuota().GetVoiceMinutesLimit(),
			afterResp.Msg.GetProfile().GetQuota().GetReflectionsLimit())
	}
}
