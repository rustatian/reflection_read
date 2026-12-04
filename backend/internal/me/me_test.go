package me_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/json/v2"
	"encoding/pem"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/golang-jwt/jwt/v5"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
	"github.com/rustatian/reflection_read/backend/internal/me"
	"github.com/rustatian/reflection_read/backend/internal/server"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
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

func generateECDSAP256PEM(t *testing.T) (*ecdsa.PrivateKey, []byte) {
	t.Helper()

	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate p256 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal p256 pkcs8: %v", err)
	}
	return priv, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

type fakeMediaStore struct {
	mu              sync.Mutex
	objects         map[string]struct{}
	deletedPrefixes []string
	deleteErr       error
	signGetErr      error
}

func newFakeMediaStore(keys ...string) *fakeMediaStore {
	objs := make(map[string]struct{}, len(keys))
	for _, k := range keys {
		objs[k] = struct{}{}
	}
	return &fakeMediaStore{objects: objs}
}

func (f *fakeMediaStore) SignPutURL(_ context.Context, objectKey, contentType string, maxBytes int64, expiresAt time.Time) (string, map[string]string, error) {
	headers := map[string]string{
		"Content-Type":                contentType,
		"x-goog-content-length-range": fmt.Sprintf("1,%d", maxBytes),
	}
	return fmt.Sprintf("https://storage.googleapis.com/reflection-read-user-media/%s?X-Goog-Algorithm=GOOG4-RSA-SHA256&exp=%d", objectKey, expiresAt.Unix()), headers, nil
}

func (f *fakeMediaStore) SignGetURL(_ context.Context, objectKey string, expiresAt time.Time) (string, error) {
	f.mu.Lock()
	err := f.signGetErr
	f.mu.Unlock()
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("https://storage.googleapis.com/reflection-read-user-media/%s?X-Goog-Algorithm=GOOG4-RSA-SHA256&get_exp=%d", objectKey, expiresAt.Unix()), nil
}

func (f *fakeMediaStore) DeletePrefix(_ context.Context, prefix string) error {
	f.mu.Lock()
	defer f.mu.Unlock()

	f.deletedPrefixes = append(f.deletedPrefixes, prefix)
	if f.deleteErr != nil {
		return f.deleteErr
	}
	for k := range f.objects {
		if strings.HasPrefix(k, prefix) {
			delete(f.objects, k)
		}
	}
	return nil
}

func (f *fakeMediaStore) remainingKeys() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Sorted(maps.Keys(f.objects))
}

func (f *fakeMediaStore) setDeleteErr(err error) {
	f.mu.Lock()
	f.deleteErr = err
	f.mu.Unlock()
}

func (f *fakeMediaStore) setSignGetErr(err error) {
	f.mu.Lock()
	f.signGetErr = err
	f.mu.Unlock()
}

type fakeBillingDeleter struct {
	mu      sync.Mutex
	deleted []string
	err     error
}

func (f *fakeBillingDeleter) DeleteCustomer(_ context.Context, appUserID string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.deleted = append(f.deleted, appUserID)
	return f.err
}

func (f *fakeBillingDeleter) deletedIDs() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.deleted)
}

func (f *fakeBillingDeleter) setErr(err error) {
	f.mu.Lock()
	f.err = err
	f.mu.Unlock()
}

type stubBookHandler struct {
	reflectionreadv1connect.UnimplementedBookServiceHandler
	suggestCalls atomic.Int32
	searchCalls  atomic.Int32
}

func (s *stubBookHandler) SearchBooks(_ context.Context, _ *connect.Request[reflectionreadv1.SearchBooksRequest]) (*connect.Response[reflectionreadv1.SearchBooksResponse], error) {
	s.searchCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.SearchBooksResponse{}), nil
}

func (s *stubBookHandler) SuggestSkills(_ context.Context, _ *connect.Request[reflectionreadv1.SuggestSkillsRequest]) (*connect.Response[reflectionreadv1.SuggestSkillsResponse], error) {
	s.suggestCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.SuggestSkillsResponse{Skills: []string{"Leadership"}}), nil
}

type stubLibraryHandler struct {
	reflectionreadv1connect.UnimplementedLibraryServiceHandler
	initVoiceCalls  atomic.Int32
	transcribeCalls atomic.Int32
	reflectCalls    atomic.Int32
	getReflectCalls atomic.Int32
}

func (s *stubLibraryHandler) InitVoiceNote(_ context.Context, _ *connect.Request[reflectionreadv1.InitVoiceNoteRequest]) (*connect.Response[reflectionreadv1.InitVoiceNoteResponse], error) {
	s.initVoiceCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.InitVoiceNoteResponse{}), nil
}

func (s *stubLibraryHandler) EnqueueNoteTranscription(_ context.Context, _ *connect.Request[reflectionreadv1.EnqueueNoteTranscriptionRequest]) (*connect.Response[reflectionreadv1.EnqueueNoteTranscriptionResponse], error) {
	s.transcribeCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.EnqueueNoteTranscriptionResponse{}), nil
}

func (s *stubLibraryHandler) GenerateBookReflection(_ context.Context, _ *connect.Request[reflectionreadv1.GenerateBookReflectionRequest]) (*connect.Response[reflectionreadv1.GenerateBookReflectionResponse], error) {
	s.reflectCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.GenerateBookReflectionResponse{}), nil
}

func (s *stubLibraryHandler) GetLatestBookReflection(_ context.Context, _ *connect.Request[reflectionreadv1.GetLatestBookReflectionRequest]) (*connect.Response[reflectionreadv1.GetLatestBookReflectionResponse], error) {
	s.getReflectCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.GetLatestBookReflectionResponse{}), nil
}

type stubInsightHandler struct {
	reflectionreadv1connect.UnimplementedInsightServiceHandler
	getCalls     atomic.Int32
	refreshCalls atomic.Int32
}

func (s *stubInsightHandler) GetInsights(_ context.Context, _ *connect.Request[reflectionreadv1.GetInsightsRequest]) (*connect.Response[reflectionreadv1.GetInsightsResponse], error) {
	s.getCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.GetInsightsResponse{}), nil
}

func (s *stubInsightHandler) RefreshInsights(_ context.Context, _ *connect.Request[reflectionreadv1.RefreshInsightsRequest]) (*connect.Response[reflectionreadv1.RefreshInsightsResponse], error) {
	s.refreshCalls.Add(1)
	return connect.NewResponse(&reflectionreadv1.RefreshInsightsResponse{}), nil
}

type errConsentChecker struct {
	err error
}

func (c errConsentChecker) HasAIConsent(context.Context, uuid.UUID) (bool, error) {
	return false, c.err
}

func seedUser(t *testing.T, pool *pgxpool.Pool, displayName string) uuid.UUID {
	t.Helper()

	uid := uuid.NewV7()
	err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(),
			"INSERT INTO users (id, display_name) VALUES ($1, $2)",
			uid.String(), displayName,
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
		t.Fatalf("seedUser: %v", err)
	}
	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanupCtx, pool, uid, func(tx pgx.Tx) error {
			_, err := tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", uid.String())
			return err
		})
	})
	return uid
}

func seedFullTenant(t *testing.T, pool *pgxpool.Pool, label, provider string, encryptedAppleRefresh []byte) uuid.UUID {
	t.Helper()

	userID := uuid.NewV7()
	bookID := uuid.NewV7()
	skillID := uuid.NewV7()
	noteID := uuid.NewV7()
	reflectionID := uuid.NewV7()
	actionID := uuid.NewV7()
	snapshotID := uuid.NewV7()

	err := db.WithTenantTx(t.Context(), pool, userID, func(tx pgx.Tx) error {
		ctx := t.Context()
		stmts := []struct {
			sql  string
			args []any
		}{
			{
				sql:  "INSERT INTO users (id, display_name, role_headline, bio, avatar_gcs_key) VALUES ($1, $2, 'Reader', 'Bio text', $3)",
				args: []any{userID.String(), label, "users/" + userID.String() + "/avatars/a.jpg"},
			},
			{
				sql:  "INSERT INTO user_identities (id, user_id, provider, provider_sub, email, encrypted_apple_refresh_token) VALUES ($1, $2, $3, $4, $5, $6)",
				args: []any{uuid.NewV7().String(), userID.String(), provider, "sub-" + userID.String(), label + "@example.com", encryptedAppleRefresh},
			},
			{
				sql:  "INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, $5)",
				args: []any{uuid.NewV7().String(), userID.String(), uuid.NewV7().String(), []byte("hash-1-" + userID.String()), time.Now().Add(time.Hour)},
			},
			{
				sql:  "INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, $5)",
				args: []any{uuid.NewV7().String(), userID.String(), uuid.NewV7().String(), []byte("hash-2-" + userID.String()), time.Now().Add(time.Hour)},
			},
			{
				sql:  "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, $3, 'Adam Grant', 'reading')",
				args: []any{bookID.String(), userID.String(), "Book " + label},
			},
			{
				sql:  "INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, 'Leadership')",
				args: []any{skillID.String(), userID.String()},
			},
			{
				sql:  "INSERT INTO user_book_skills (user_id, user_book_id, user_skill_id) VALUES ($1, $2, $3)",
				args: []any{userID.String(), bookID.String(), skillID.String()},
			},
			{
				sql:  "INSERT INTO user_focus_skills (user_id, user_skill_id) VALUES ($1, $2)",
				args: []any{userID.String(), skillID.String()},
			},
			{
				sql:  "INSERT INTO notes (id, user_id, user_book_id, kind, content) VALUES ($1, $2, $3, 'text', $4)",
				args: []any{noteID.String(), userID.String(), bookID.String(), "Note " + label},
			},
			{
				sql:  "INSERT INTO reflections (id, user_id, user_book_id, version, status, summary_short) VALUES ($1, $2, $3, 1, 'ready', $4)",
				args: []any{reflectionID.String(), userID.String(), bookID.String(), "Summary " + label},
			},
			{
				sql:  "INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text) VALUES ($1, $2, $3, $4, $5)",
				args: []any{actionID.String(), userID.String(), bookID.String(), reflectionID.String(), "Action " + label},
			},
			{
				sql:  "INSERT INTO insight_snapshots (id, user_id, period, status, key_insight) VALUES ($1, $2, 'year', 'ready', $3)",
				args: []any{snapshotID.String(), userID.String(), "Insight " + label},
			},
			{
				sql:  "INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'pro', 'active')",
				args: []any{userID.String()},
			},
			{
				sql:  "INSERT INTO iap_events (event_id, user_id, event_type, payload) VALUES ($1, $2, 'INITIAL_PURCHASE', '{}'::jsonb)",
				args: []any{"evt-" + uuid.NewV7().String(), userID.String()},
			},
			{
				sql:  "INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model) VALUES ($1, $2, $3, 'reflect', 'gemini-4-hydrogen')",
				args: []any{uuid.NewV7().String(), userID.String(), "ledger-" + userID.String()},
			},
			{
				sql:  "INSERT INTO idempotency_keys (user_id, idempotency_key, procedure, request_hash, response_payload, expires_at) VALUES ($1, $2, '/reflectionread.v1.LibraryService/AddBook', $3, $4, $5)",
				args: []any{userID.String(), "idem-" + userID.String(), []byte("reqhash"), []byte("payload"), time.Now().Add(time.Hour)},
			},
			{
				sql:  "INSERT INTO user_keys (user_id, wrapped_dek, kms_key_version) VALUES ($1, $2, 'v1')",
				args: []any{userID.String(), []byte("wrapped-dek-" + label)},
			},
			{
				sql:  "INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version) VALUES ($1, $2, 'ai_processing', 'granted', '2026-12-v1')",
				args: []any{uuid.NewV7().String(), userID.String()},
			},
		}
		for _, s := range stmts {
			if _, err := tx.Exec(ctx, s.sql, s.args...); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("seedFullTenant(%s): %v", label, err)
	}

	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanupCtx, pool, userID, func(tx pgx.Tx) error {
			_, err := tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", userID.String())
			return err
		})
	})

	return userID
}

func TestAIConsentInterceptor(t *testing.T) {
	pool := openAppPool(t)
	fixedNow := time.Date(2026, 12, 2, 15, 30, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return fixedNow })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	meSvc := me.NewService(&me.ServiceConfig{
		Pool:  pool,
		Media: newFakeMediaStore(),
		Now:   func() time.Time { return fixedNow },
	})

	bookStub := &stubBookHandler{}
	libStub := &stubLibraryHandler{}
	insightStub := &stubInsightHandler{}

	interceptors := connect.WithInterceptors(
		auth.NewAuthInterceptor(signer),
		me.NewAIConsentInterceptor(meSvc, nil),
	)

	srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
		p, h := reflectionreadv1connect.NewBookServiceHandler(bookStub, interceptors)
		mux.Handle(p, h)
		p, h = reflectionreadv1connect.NewLibraryServiceHandler(libStub, interceptors)
		mux.Handle(p, h)
		p, h = reflectionreadv1connect.NewInsightServiceHandler(insightStub, interceptors)
		mux.Handle(p, h)
	}))
	srv.Config.Protocols = server.NewProtocols()
	srv.Start()
	t.Cleanup(srv.Close)

	httpClient := newH2CClient()
	meClient := reflectionreadv1connect.NewMeServiceClient(httpClient, srv.URL, connect.WithGRPC())
	bookClient := reflectionreadv1connect.NewBookServiceClient(httpClient, srv.URL, connect.WithGRPC())
	libClient := reflectionreadv1connect.NewLibraryServiceClient(httpClient, srv.URL, connect.WithGRPC())
	insightClient := reflectionreadv1connect.NewInsightServiceClient(httpClient, srv.URL, connect.WithGRPC())

	userID := seedUser(t, pool, "Consent Tester")
	token, err := signer.Issue(userID)
	if err != nil {
		t.Fatalf("Issue token: %v", err)
	}

	aiCases := []struct {
		name  string
		call  func(context.Context, string) error
		count func() int32
	}{
		{
			name: "BookService.SuggestSkills",
			call: func(ctx context.Context, tok string) error {
				req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{Title: "Deep Work", Author: "Cal Newport"})
				if tok != "" {
					req.Header().Set("Authorization", "Bearer "+tok)
				}
				_, err := bookClient.SuggestSkills(ctx, req)
				return err
			},
			count: func() int32 { return bookStub.suggestCalls.Load() },
		},
		{
			name: "LibraryService.EnqueueNoteTranscription",
			call: func(ctx context.Context, tok string) error {
				req := connect.NewRequest(&reflectionreadv1.EnqueueNoteTranscriptionRequest{NoteId: uuid.NewV7().String()})
				if tok != "" {
					req.Header().Set("Authorization", "Bearer "+tok)
				}
				_, err := libClient.EnqueueNoteTranscription(ctx, req)
				return err
			},
			count: func() int32 { return libStub.transcribeCalls.Load() },
		},
		{
			name: "LibraryService.GenerateBookReflection",
			call: func(ctx context.Context, tok string) error {
				req := connect.NewRequest(&reflectionreadv1.GenerateBookReflectionRequest{UserBookId: uuid.NewV7().String()})
				if tok != "" {
					req.Header().Set("Authorization", "Bearer "+tok)
				}
				_, err := libClient.GenerateBookReflection(ctx, req)
				return err
			},
			count: func() int32 { return libStub.reflectCalls.Load() },
		},
		{
			name: "InsightService.RefreshInsights",
			call: func(ctx context.Context, tok string) error {
				req := connect.NewRequest(&reflectionreadv1.RefreshInsightsRequest{Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR})
				if tok != "" {
					req.Header().Set("Authorization", "Bearer "+tok)
				}
				_, err := insightClient.RefreshInsights(ctx, req)
				return err
			},
			count: func() int32 { return insightStub.refreshCalls.Load() },
		},
	}

	for _, tc := range aiCases {
		t.Run("blocks unconsented "+tc.name, func(t *testing.T) {
			before := tc.count()
			err := tc.call(t.Context(), token)
			if got := connect.CodeOf(err); got != connect.CodeFailedPrecondition {
				t.Fatalf("code = %v (err=%v), want CodeFailedPrecondition", got, err)
			}
			connErr, ok := errors.AsType[*connect.Error](err)
			if !ok || connErr.Message() != "consent_required" {
				t.Fatalf("error message = %q, want %q", err.Error(), "consent_required")
			}
			if tc.count() != before {
				t.Fatalf("handler was invoked despite missing consent")
			}
		})
	}

	nonAICases := []struct {
		name string
		call func(context.Context) error
	}{
		{
			name: "BookService.SearchBooks bypasses consent",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: "Deep Work"})
				req.Header().Set("Authorization", "Bearer "+token)
				_, err := bookClient.SearchBooks(ctx, req)
				return err
			},
		},
		{
			name: "LibraryService.InitVoiceNote bypasses consent",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.InitVoiceNoteRequest{Id: uuid.NewV7().String()})
				req.Header().Set("Authorization", "Bearer "+token)
				_, err := libClient.InitVoiceNote(ctx, req)
				return err
			},
		},
		{
			name: "LibraryService.GetLatestBookReflection bypasses consent",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.GetLatestBookReflectionRequest{UserBookId: uuid.NewV7().String()})
				req.Header().Set("Authorization", "Bearer "+token)
				_, err := libClient.GetLatestBookReflection(ctx, req)
				return err
			},
		},
		{
			name: "InsightService.GetInsights bypasses consent",
			call: func(ctx context.Context) error {
				req := connect.NewRequest(&reflectionreadv1.GetInsightsRequest{Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR})
				req.Header().Set("Authorization", "Bearer "+token)
				_, err := insightClient.GetInsights(ctx, req)
				return err
			},
		},
	}

	for _, tc := range nonAICases {
		t.Run(tc.name, func(t *testing.T) {
			if err := tc.call(t.Context()); err != nil {
				t.Fatalf("%s failed unexpectedly: %v", tc.name, err)
			}
		})
	}

	t.Run("RecordAiConsent unlocks all AI RPCs and persists version", func(t *testing.T) {
		consentReq := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "2026-12-01"})
		consentReq.Header().Set("Authorization", "Bearer "+token)
		resp, err := meClient.RecordAiConsent(t.Context(), consentReq)
		if err != nil {
			t.Fatalf("RecordAiConsent: %v", err)
		}
		if resp.Msg.GetProfile().GetAiConsentAt() == nil || !resp.Msg.GetProfile().GetAiConsentAt().AsTime().Equal(fixedNow) {
			t.Fatalf("ai_consent_at = %v, want %v", resp.Msg.GetProfile().GetAiConsentAt(), fixedNow)
		}

		var storedVersion *string
		err = db.WithTenantTx(t.Context(), pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(), "SELECT ai_consent_version FROM users WHERE id = $1", userID.String()).Scan(&storedVersion)
		})
		if err != nil {
			t.Fatalf("query ai_consent_version: %v", err)
		}
		if storedVersion == nil || *storedVersion != "2026-12-01" {
			t.Fatalf("ai_consent_version = %v, want 2026-12-01", storedVersion)
		}

		for _, tc := range aiCases {
			before := tc.count()
			if err := tc.call(t.Context(), token); err != nil {
				t.Fatalf("%s failed after consent: %v", tc.name, err)
			}
			if tc.count() != before+1 {
				t.Fatalf("%s handler was not called after consent", tc.name)
			}
		}
	})

	t.Run("fails closed when user row is missing", func(t *testing.T) {
		ghostToken, err := signer.Issue(uuid.NewV7())
		if err != nil {
			t.Fatalf("Issue ghost token: %v", err)
		}
		req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{Title: "Ghost"})
		req.Header().Set("Authorization", "Bearer "+ghostToken)
		_, err = bookClient.SuggestSkills(t.Context(), req)
		if got := connect.CodeOf(err); got != connect.CodeUnauthenticated {
			t.Fatalf("code = %v (err=%v), want CodeUnauthenticated", got, err)
		}
	})

	t.Run("fails closed without auth context or on checker error", func(t *testing.T) {
		noAuthMux := http.NewServeMux()
		p, h := reflectionreadv1connect.NewBookServiceHandler(
			&stubBookHandler{},
			connect.WithInterceptors(me.NewAIConsentInterceptor(meSvc, nil)),
		)
		noAuthMux.Handle(p, h)
		noAuthSrv := httptest.NewUnstartedServer(noAuthMux)
		noAuthSrv.Config.Protocols = server.NewProtocols()
		noAuthSrv.Start()
		t.Cleanup(noAuthSrv.Close)

		noAuthClient := reflectionreadv1connect.NewBookServiceClient(httpClient, noAuthSrv.URL, connect.WithGRPC())
		_, err := noAuthClient.SuggestSkills(t.Context(), connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{Title: "No Auth"}))
		if got := connect.CodeOf(err); got != connect.CodeUnauthenticated {
			t.Fatalf("missing auth context code = %v, want CodeUnauthenticated", got)
		}

		errMux := http.NewServeMux()
		p, h = reflectionreadv1connect.NewBookServiceHandler(
			&stubBookHandler{},
			connect.WithInterceptors(
				auth.NewAuthInterceptor(signer),
				me.NewAIConsentInterceptor(errConsentChecker{err: errors.New("db down")}, nil),
			),
		)
		errMux.Handle(p, h)
		errSrv := httptest.NewUnstartedServer(errMux)
		errSrv.Config.Protocols = server.NewProtocols()
		errSrv.Start()
		t.Cleanup(errSrv.Close)

		errClient := reflectionreadv1connect.NewBookServiceClient(httpClient, errSrv.URL, connect.WithGRPC())
		req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{Title: "DB Down"})
		req.Header().Set("Authorization", "Bearer "+token)
		_, err = errClient.SuggestSkills(t.Context(), req)
		if got := connect.CodeOf(err); got != connect.CodeUnavailable {
			t.Fatalf("checker error code = %v, want CodeUnavailable", got)
		}
	})
}

func TestMeProfileAndAvatarUpload(t *testing.T) {
	pool := openAppPool(t)
	fixedNow := time.Date(2026, 12, 2, 16, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return fixedNow })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	mediaStore := newFakeMediaStore()
	meSvc := me.NewService(&me.ServiceConfig{
		Pool:  pool,
		Media: mediaStore,
		Now:   func() time.Time { return fixedNow },
	})

	srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
	}))
	srv.Config.Protocols = server.NewProtocols()
	srv.Start()
	t.Cleanup(srv.Close)

	meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
	userID := seedUser(t, pool, "Initial Reader")
	otherUserID := seedUser(t, pool, "Other Reader")

	token, err := signer.Issue(userID)
	if err != nil {
		t.Fatalf("Issue token: %v", err)
	}

	authReq := func() string { return "Bearer " + token }

	t.Run("GetMe returns initial profile without avatar_url", func(t *testing.T) {
		req := connect.NewRequest(&reflectionreadv1.GetMeRequest{})
		req.Header().Set("Authorization", authReq())
		resp, err := meClient.GetMe(t.Context(), req)
		if err != nil {
			t.Fatalf("GetMe: %v", err)
		}
		p := resp.Msg.GetProfile()
		if p.GetId() != userID.String() || p.GetDisplayName() != "Initial Reader" {
			t.Fatalf("unexpected profile: id=%q name=%q", p.GetId(), p.GetDisplayName())
		}
		if p.AvatarUrl != nil || p.RoleHeadline != nil || p.Bio != nil {
			t.Fatalf("expected nil optional fields initially, got avatar=%v headline=%v bio=%v", p.AvatarUrl, p.RoleHeadline, p.Bio)
		}
		if len(p.GetFocusSkills()) != 0 {
			t.Fatalf("focus_skills len = %d, want 0", len(p.GetFocusSkills()))
		}
	})

	t.Run("InitAvatarUpload validates MIME and size and mints 5-minute signed PUT URL", func(t *testing.T) {
		validCases := []struct {
			name        string
			contentType string
			sizeBytes   int64
			wantExt     string
		}{
			{name: "jpeg avatar", contentType: "image/jpeg", sizeBytes: 1024, wantExt: ".jpg"},
			{name: "png avatar", contentType: "image/png", sizeBytes: 2048, wantExt: ".png"},
			{name: "webp avatar at 5 MiB limit", contentType: "image/webp", sizeBytes: me.MaxAvatarSizeBytes, wantExt: ".webp"},
		}
		for _, tc := range validCases {
			t.Run(tc.name, func(t *testing.T) {
				req := connect.NewRequest(&reflectionreadv1.InitAvatarUploadRequest{
					ContentType: tc.contentType,
					SizeBytes:   tc.sizeBytes,
				})
				req.Header().Set("Authorization", authReq())
				resp, err := meClient.InitAvatarUpload(t.Context(), req)
				if err != nil {
					t.Fatalf("InitAvatarUpload(%s): %v", tc.name, err)
				}
				u := resp.Msg.GetUpload()
				wantPrefix := "users/" + userID.String() + "/avatars/"
				if !strings.HasPrefix(u.GetObjectKey(), wantPrefix) || !strings.HasSuffix(u.GetObjectKey(), tc.wantExt) {
					t.Fatalf("object_key = %q, want prefix %q and suffix %q", u.GetObjectKey(), wantPrefix, tc.wantExt)
				}
				if u.GetMaxBytes() != me.MaxAvatarSizeBytes {
					t.Fatalf("max_bytes = %d, want %d", u.GetMaxBytes(), me.MaxAvatarSizeBytes)
				}
				if !u.GetExpiresAt().AsTime().Equal(fixedNow.Add(5 * time.Minute)) {
					t.Fatalf("expires_at = %v, want %v", u.GetExpiresAt().AsTime(), fixedNow.Add(5*time.Minute))
				}
				if u.GetUploadHeaders()["Content-Type"] != tc.contentType {
					t.Fatalf("Content-Type header = %q, want %q", u.GetUploadHeaders()["Content-Type"], tc.contentType)
				}
				if u.GetUploadHeaders()["x-goog-content-length-range"] != "1,5242880" {
					t.Fatalf("x-goog-content-length-range = %q, want 1,5242880", u.GetUploadHeaders()["x-goog-content-length-range"])
				}
			})
		}

		invalidUploadCases := []struct {
			name        string
			contentType string
			sizeBytes   int64
		}{
			{name: "rejects unsupported gif", contentType: "image/gif", sizeBytes: 1024},
			{name: "rejects audio mime", contentType: "audio/mp4", sizeBytes: 1024},
			{name: "rejects empty content type", contentType: "", sizeBytes: 1024},
			{name: "rejects zero size", contentType: "image/jpeg", sizeBytes: 0},
			{name: "rejects negative size", contentType: "image/jpeg", sizeBytes: -10},
			{name: "rejects size above 5 MiB", contentType: "image/jpeg", sizeBytes: me.MaxAvatarSizeBytes + 1},
		}
		for _, tc := range invalidUploadCases {
			t.Run(tc.name, func(t *testing.T) {
				req := connect.NewRequest(&reflectionreadv1.InitAvatarUploadRequest{
					ContentType: tc.contentType,
					SizeBytes:   tc.sizeBytes,
				})
				req.Header().Set("Authorization", authReq())
				_, err := meClient.InitAvatarUpload(t.Context(), req)
				if got := connect.CodeOf(err); got != connect.CodeInvalidArgument {
					t.Fatalf("code = %v (err=%v), want CodeInvalidArgument", got, err)
				}
			})
		}
	})

	t.Run("UpdateMe applies FieldMask updates, deduplicates focus skills, signs avatar_url, and clears nullable fields", func(t *testing.T) {
		avatarKey := "users/" + userID.String() + "/avatars/" + uuid.NewV7().String() + ".webp"
		updateReq := connect.NewRequest(&reflectionreadv1.UpdateMeRequest{
			DisplayName:  new("  Valery  "),
			RoleHeadline: new("Systems Engineer"),
			Bio:          new("Reading about distributed systems."),
			AvatarGcsKey: new(avatarKey),
			FocusSkills:  []string{"Systems Thinking", "Leadership", "leadership", "  Communication  "},
			UpdateMask:   &fieldmaskpb.FieldMask{Paths: []string{"display_name", "role_headline", "bio", "avatar_gcs_key", "focus_skills"}},
		})
		updateReq.Header().Set("Authorization", authReq())
		resp, err := meClient.UpdateMe(t.Context(), updateReq)
		if err != nil {
			t.Fatalf("UpdateMe full: %v", err)
		}
		p := resp.Msg.GetProfile()
		if p.GetDisplayName() != "Valery" {
			t.Fatalf("display_name = %q, want Valery", p.GetDisplayName())
		}
		if p.GetRoleHeadline() != "Systems Engineer" {
			t.Fatalf("role_headline = %q, want Systems Engineer", p.GetRoleHeadline())
		}
		if p.GetBio() != "Reading about distributed systems." {
			t.Fatalf("bio = %q", p.GetBio())
		}
		if p.AvatarUrl == nil || !strings.Contains(*p.AvatarUrl, avatarKey) {
			t.Fatalf("avatar_url = %v, want signed URL containing %q", p.AvatarUrl, avatarKey)
		}

		// GetMe must still return the profile when avatar URL signing transiently fails.
		mediaStore.setSignGetErr(errors.New("iam signBlob unavailable"))
		degradedReq := connect.NewRequest(&reflectionreadv1.GetMeRequest{})
		degradedReq.Header().Set("Authorization", authReq())
		degradedResp, err := meClient.GetMe(t.Context(), degradedReq)
		mediaStore.setSignGetErr(nil)
		if err != nil {
			t.Fatalf("GetMe with signing error failed: %v", err)
		}
		if degradedResp.Msg.GetProfile().AvatarUrl != nil {
			t.Fatalf("degraded avatar_url = %v, want nil", degradedResp.Msg.GetProfile().AvatarUrl)
		}
		var gotSkillNames []string
		for _, s := range p.GetFocusSkills() {
			gotSkillNames = append(gotSkillNames, s.GetName())
		}
		wantSkillNames := []string{"Systems Thinking", "Leadership", "Communication"}
		if !slices.Equal(gotSkillNames, wantSkillNames) {
			t.Fatalf("focus_skills = %v, want %v", gotSkillNames, wantSkillNames)
		}

		// Partial update touching only display_name must preserve all other fields.
		partialReq := connect.NewRequest(&reflectionreadv1.UpdateMeRequest{
			DisplayName: new("Valery P."),
			Bio:         new("ignored because not in mask"),
			UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"display_name"}},
		})
		partialReq.Header().Set("Authorization", authReq())
		partialResp, err := meClient.UpdateMe(t.Context(), partialReq)
		if err != nil {
			t.Fatalf("UpdateMe partial: %v", err)
		}
		pp := partialResp.Msg.GetProfile()
		if pp.GetDisplayName() != "Valery P." || pp.GetBio() != "Reading about distributed systems." || pp.GetRoleHeadline() != "Systems Engineer" {
			t.Fatalf("partial update did not preserve masked-out fields: %+v", pp)
		}
		if len(pp.GetFocusSkills()) != 3 {
			t.Fatalf("partial update altered focus_skills: %+v", pp.GetFocusSkills())
		}

		// Reusing an existing skill case-insensitively reuses the same user_skills UUID.
		origLeadershipID := pp.GetFocusSkills()[1].GetId()
		reuseReq := connect.NewRequest(&reflectionreadv1.UpdateMeRequest{
			FocusSkills: []string{"LEADERSHIP"},
			UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"focus_skills"}},
		})
		reuseReq.Header().Set("Authorization", authReq())
		reuseResp, err := meClient.UpdateMe(t.Context(), reuseReq)
		if err != nil {
			t.Fatalf("UpdateMe reuse skill: %v", err)
		}
		if len(reuseResp.Msg.GetProfile().GetFocusSkills()) != 1 || reuseResp.Msg.GetProfile().GetFocusSkills()[0].GetId() != origLeadershipID {
			t.Fatalf("expected existing user_skills row %q to be reused, got %+v", origLeadershipID, reuseResp.Msg.GetProfile().GetFocusSkills())
		}

		// Clearing nullable columns and emptying focus_skills via FieldMask with unset fields.
		clearReq := connect.NewRequest(&reflectionreadv1.UpdateMeRequest{
			UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"role_headline", "bio", "avatar_gcs_key", "focus_skills"}},
		})
		clearReq.Header().Set("Authorization", authReq())
		clearResp, err := meClient.UpdateMe(t.Context(), clearReq)
		if err != nil {
			t.Fatalf("UpdateMe clear: %v", err)
		}
		cp := clearResp.Msg.GetProfile()
		if cp.RoleHeadline != nil || cp.Bio != nil || cp.AvatarUrl != nil {
			t.Fatalf("expected cleared nullable fields, got headline=%v bio=%v avatar=%v", cp.RoleHeadline, cp.Bio, cp.AvatarUrl)
		}
		if len(cp.GetFocusSkills()) != 0 {
			t.Fatalf("expected empty focus_skills, got %d", len(cp.GetFocusSkills()))
		}

		// Clearing focus_skills must keep user_skills rows intact for books.
		var skillCount int
		err = db.WithTenantTx(t.Context(), pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(), "SELECT count(*) FROM user_skills WHERE user_id = $1 AND deleted_at IS NULL", userID.String()).Scan(&skillCount)
		})
		if err != nil || skillCount != 3 {
			t.Fatalf("user_skills count = %d (err=%v), want 3 preserved", skillCount, err)
		}
	})

	invalidUpdateCases := []struct {
		name string
		req  *reflectionreadv1.UpdateMeRequest
	}{
		{
			name: "missing update_mask",
			req:  &reflectionreadv1.UpdateMeRequest{DisplayName: new("Name")},
		},
		{
			name: "empty update_mask paths",
			req:  &reflectionreadv1.UpdateMeRequest{DisplayName: new("Name"), UpdateMask: &fieldmaskpb.FieldMask{}},
		},
		{
			name: "unknown field in update_mask",
			req:  &reflectionreadv1.UpdateMeRequest{UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"email"}}},
		},
		{
			name: "camelCase path in update_mask rejected",
			req:  &reflectionreadv1.UpdateMeRequest{DisplayName: new("Name"), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"displayName"}}},
		},
		{
			name: "clearing non-nullable display_name rejected",
			req:  &reflectionreadv1.UpdateMeRequest{UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"display_name"}}},
		},
		{
			name: "whitespace-only display_name rejected",
			req:  &reflectionreadv1.UpdateMeRequest{DisplayName: new("   "), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"display_name"}}},
		},
		{
			name: "display_name over 120 runes rejected",
			req:  &reflectionreadv1.UpdateMeRequest{DisplayName: new(strings.Repeat("a", 121)), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"display_name"}}},
		},
		{
			name: "role_headline over 160 runes rejected",
			req:  &reflectionreadv1.UpdateMeRequest{RoleHeadline: new(strings.Repeat("r", 161)), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"role_headline"}}},
		},
		{
			name: "bio over 1000 runes rejected",
			req:  &reflectionreadv1.UpdateMeRequest{Bio: new(strings.Repeat("b", 1001)), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"bio"}}},
		},
		{
			name: "cross-tenant avatar_gcs_key rejected",
			req:  &reflectionreadv1.UpdateMeRequest{AvatarGcsKey: new("users/" + otherUserID.String() + "/avatars/a.jpg"), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"avatar_gcs_key"}}},
		},
		{
			name: "path traversal in avatar_gcs_key rejected",
			req:  &reflectionreadv1.UpdateMeRequest{AvatarGcsKey: new("users/" + userID.String() + "/avatars/../../" + otherUserID.String() + "/avatars/a.jpg"), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"avatar_gcs_key"}}},
		},
		{
			name: "non-avatar prefix in avatar_gcs_key rejected",
			req:  &reflectionreadv1.UpdateMeRequest{AvatarGcsKey: new("users/" + userID.String() + "/audio/n.m4a"), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"avatar_gcs_key"}}},
		},
		{
			name: "unsupported avatar extension rejected",
			req:  &reflectionreadv1.UpdateMeRequest{AvatarGcsKey: new("users/" + userID.String() + "/avatars/a.gif"), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"avatar_gcs_key"}}},
		},
		{
			name: "dot-only avatar filename rejected",
			req:  &reflectionreadv1.UpdateMeRequest{AvatarGcsKey: new("users/" + userID.String() + "/avatars/.jpg"), UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"avatar_gcs_key"}}},
		},
		{
			name: "more than 20 focus_skills rejected",
			req: &reflectionreadv1.UpdateMeRequest{
				FocusSkills: []string{"s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11", "s12", "s13", "s14", "s15", "s16", "s17", "s18", "s19", "s20", "s21"},
				UpdateMask:  &fieldmaskpb.FieldMask{Paths: []string{"focus_skills"}},
			},
		},
		{
			name: "empty focus_skill item rejected",
			req:  &reflectionreadv1.UpdateMeRequest{FocusSkills: []string{"Leadership", "   "}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"focus_skills"}}},
		},
		{
			name: "focus_skill over 60 runes rejected",
			req:  &reflectionreadv1.UpdateMeRequest{FocusSkills: []string{strings.Repeat("k", 61)}, UpdateMask: &fieldmaskpb.FieldMask{Paths: []string{"focus_skills"}}},
		},
	}

	for _, tc := range invalidUpdateCases {
		t.Run("UpdateMe "+tc.name, func(t *testing.T) {
			req := connect.NewRequest(tc.req)
			req.Header().Set("Authorization", authReq())
			_, err := meClient.UpdateMe(t.Context(), req)
			if got := connect.CodeOf(err); got != connect.CodeInvalidArgument {
				t.Fatalf("code = %v (err=%v), want CodeInvalidArgument", got, err)
			}
		})
	}

	invalidConsentCases := []struct {
		name    string
		version string
	}{
		{name: "empty consent_version", version: ""},
		{name: "whitespace consent_version", version: "   "},
		{name: "consent_version over 32 runes", version: strings.Repeat("v", 33)},
	}
	for _, tc := range invalidConsentCases {
		t.Run("RecordAiConsent "+tc.name, func(t *testing.T) {
			req := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: tc.version})
			req.Header().Set("Authorization", authReq())
			_, err := meClient.RecordAiConsent(t.Context(), req)
			if got := connect.CodeOf(err); got != connect.CodeInvalidArgument {
				t.Fatalf("code = %v (err=%v), want CodeInvalidArgument", got, err)
			}
		})
	}
}

func TestDeleteMe(t *testing.T) {
	pool := openAppPool(t)
	fixedNow := time.Date(2026, 12, 2, 17, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return fixedNow })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	cipher, err := auth.NewTokenCipher(bytes.Repeat([]byte{0x5a}, 32))
	if err != nil {
		t.Fatalf("NewTokenCipher: %v", err)
	}
	p8Key, p8PEM := generateECDSAP256PEM(t)

	allTenantTables := []string{
		"users",
		"user_keys",
		"user_consent_events",
		"user_identities",
		"user_sessions",
		"user_books",
		"user_skills",
		"user_book_skills",
		"user_focus_skills",
		"notes",
		"reflections",
		"reflection_actions",
		"insight_snapshots",
		"entitlements",
		"iap_events",
		"usage_ledger",
		"idempotency_keys",
	}

	countTenantRows := func(t *testing.T, uid uuid.UUID) map[string]int {
		t.Helper()
		counts := make(map[string]int, len(allTenantTables))
		err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
			for _, tbl := range allTenantTables {
				var n int
				if err := tx.QueryRow(t.Context(), "SELECT count(*) FROM "+tbl).Scan(&n); err != nil {
					return err
				}
				counts[tbl] = n
			}
			return nil
		})
		if err != nil {
			t.Fatalf("countTenantRows(%s): %v", uid, err)
		}
		return counts
	}

	t.Run("revokes Apple token with valid ES256 client_secret, deletes GCS prefix, and cascades all 17 tenant tables", func(t *testing.T) {
		var (
			revokeMu      sync.Mutex
			revokedTokens []string
		)
		appleSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodPost {
				http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
				return
			}
			if err := r.ParseForm(); err != nil {
				http.Error(w, "bad form", http.StatusBadRequest)
				return
			}
			if r.FormValue("client_id") != "com.rustatian.reflectionread" || r.FormValue("token_type_hint") != "refresh_token" {
				http.Error(w, `{"error":"invalid_request"}`, http.StatusBadRequest)
				return
			}

			clientSecret := r.FormValue("client_secret")
			parts := strings.Split(clientSecret, ".")
			if len(parts) != 3 {
				http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
				return
			}
			rawPayload, err := base64.RawURLEncoding.DecodeString(parts[1])
			if err != nil {
				http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
				return
			}
			var rawClaims map[string]any
			if err := json.Unmarshal(rawPayload, &rawClaims); err != nil {
				http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
				return
			}
			if audStr, ok := rawClaims["aud"].(string); !ok || audStr != auth.DefaultAppleIssuer {
				http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
				return
			}
			parsed, err := jwt.Parse(clientSecret, func(tok *jwt.Token) (any, error) {
				if tok.Method != jwt.SigningMethodES256 || tok.Header["kid"] != "KEYID12345" {
					return nil, errors.New("unexpected header")
				}
				return &p8Key.PublicKey, nil
			}, jwt.WithIssuer("TEAMID1234"), jwt.WithSubject("com.rustatian.reflectionread"), jwt.WithAudience(auth.DefaultAppleIssuer), jwt.WithTimeFunc(func() time.Time { return fixedNow }))
			if err != nil || !parsed.Valid {
				http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
				return
			}

			revokeMu.Lock()
			revokedTokens = append(revokedTokens, r.FormValue("token"))
			revokeMu.Unlock()
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(appleSrv.Close)

		appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
			ClientID:       "com.rustatian.reflectionread",
			TeamID:         "TEAMID1234",
			KeyID:          "KEYID12345",
			PrivateKeyPEM:  p8PEM,
			RevokeEndpoint: appleSrv.URL,
			HTTPClient:     appleSrv.Client(),
			Now:            func() time.Time { return fixedNow },
		})
		if err != nil {
			t.Fatalf("NewAppleClient: %v", err)
		}

		encRefresh, err := cipher.Encrypt("apple-secret-refresh-token-1")
		if err != nil {
			t.Fatalf("Encrypt: %v", err)
		}

		tenantA := seedFullTenant(t, pool, "delete-apple-a", "apple", encRefresh)
		tenantB := seedFullTenant(t, pool, "delete-apple-b", "apple", encRefresh)

		mediaStore := newFakeMediaStore(
			"users/"+tenantA.String()+"/avatars/a.jpg",
			"users/"+tenantA.String()+"/audio/note1.m4a",
			"users/"+tenantB.String()+"/avatars/b.jpg",
		)
		billingDeleter := new(fakeBillingDeleter)
		meSvc := me.NewService(&me.ServiceConfig{
			Pool:           pool,
			Media:          mediaStore,
			AppleRevoker:   appleClient,
			BillingDeleter: billingDeleter,
			TokenCipher:    cipher,
			Now:            func() time.Time { return fixedNow },
		})

		srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
			me.RegisterConnectRoutes(mux, meSvc, signer)
		}))
		srv.Config.Protocols = server.NewProtocols()
		srv.Start()
		t.Cleanup(srv.Close)

		meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
		tokenA, err := signer.Issue(tenantA)
		if err != nil {
			t.Fatalf("Issue tokenA: %v", err)
		}

		delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		delReq.Header().Set("Authorization", "Bearer "+tokenA)
		if _, err := meClient.DeleteMe(t.Context(), delReq); err != nil {
			t.Fatalf("DeleteMe: %v", err)
		}

		revokeMu.Lock()
		gotRevoked := slices.Clone(revokedTokens)
		revokeMu.Unlock()
		if !slices.Equal(gotRevoked, []string{"apple-secret-refresh-token-1"}) {
			t.Fatalf("revoked Apple tokens = %v, want [apple-secret-refresh-token-1]", gotRevoked)
		}
		if gotDeleted := billingDeleter.deletedIDs(); !slices.Equal(gotDeleted, []string{tenantA.String()}) {
			t.Fatalf("deleted billing customers = %v, want [%s]", gotDeleted, tenantA.String())
		}

		wantRemainingMedia := []string{"users/" + tenantB.String() + "/avatars/b.jpg"}
		if got := mediaStore.remainingKeys(); !slices.Equal(got, wantRemainingMedia) {
			t.Fatalf("remaining GCS keys = %v, want %v", got, wantRemainingMedia)
		}

		countsA := countTenantRows(t, tenantA)
		for _, tbl := range allTenantTables {
			if countsA[tbl] != 0 {
				t.Fatalf("tenantA %s count = %d after DeleteMe, want 0", tbl, countsA[tbl])
			}
		}

		countsB := countTenantRows(t, tenantB)
		for _, tbl := range allTenantTables {
			if countsB[tbl] == 0 {
				t.Fatalf("tenantB %s count = 0 after tenantA DeleteMe, want intact rows", tbl)
			}
		}

		// Subsequent GetMe with the old JWT returns NotFound; retrying DeleteMe is idempotent.
		getReq := connect.NewRequest(&reflectionreadv1.GetMeRequest{})
		getReq.Header().Set("Authorization", "Bearer "+tokenA)
		if _, err := meClient.GetMe(t.Context(), getReq); connect.CodeOf(err) != connect.CodeNotFound {
			t.Fatalf("GetMe after DeleteMe code = %v, want CodeNotFound", connect.CodeOf(err))
		}

		retryDelReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		retryDelReq.Header().Set("Authorization", "Bearer "+tokenA)
		if _, err := meClient.DeleteMe(t.Context(), retryDelReq); err != nil {
			t.Fatalf("idempotent retry DeleteMe failed: %v", err)
		}
	})

	fallbackCases := []struct {
		name     string
		provider string
	}{
		{name: "Google-only user skips Apple revoke and completes deletion", provider: "google"},
		{name: "Apple user without stored refresh token skips Apple revoke and completes deletion", provider: "apple"},
	}

	for _, tc := range fallbackCases {
		t.Run(tc.name, func(t *testing.T) {
			var revokeCalled atomic.Int32
			appleSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				revokeCalled.Add(1)
				w.WriteHeader(http.StatusOK)
			}))
			t.Cleanup(appleSrv.Close)

			appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
				ClientID:       "com.rustatian.reflectionread",
				TeamID:         "TEAMID1234",
				KeyID:          "KEYID12345",
				PrivateKeyPEM:  p8PEM,
				RevokeEndpoint: appleSrv.URL,
				HTTPClient:     appleSrv.Client(),
			})
			if err != nil {
				t.Fatalf("NewAppleClient: %v", err)
			}

			uid := seedFullTenant(t, pool, "fallback-"+tc.provider, tc.provider, nil)
			mediaStore := newFakeMediaStore("users/" + uid.String() + "/avatars/a.jpg")
			meSvc := me.NewService(&me.ServiceConfig{
				Pool:         pool,
				Media:        mediaStore,
				AppleRevoker: appleClient,
				TokenCipher:  cipher,
				Now:          func() time.Time { return fixedNow },
			})

			srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
				me.RegisterConnectRoutes(mux, meSvc, signer)
			}))
			srv.Config.Protocols = server.NewProtocols()
			srv.Start()
			t.Cleanup(srv.Close)

			meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
			tok, err := signer.Issue(uid)
			if err != nil {
				t.Fatalf("Issue token: %v", err)
			}

			delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
			delReq.Header().Set("Authorization", "Bearer "+tok)
			if _, err := meClient.DeleteMe(t.Context(), delReq); err != nil {
				t.Fatalf("DeleteMe(%s): %v", tc.name, err)
			}
			if revokeCalled.Load() != 0 {
				t.Fatalf("Apple revoke called %d times, want 0", revokeCalled.Load())
			}
			if len(mediaStore.remainingKeys()) != 0 {
				t.Fatalf("remaining GCS keys = %v, want empty", mediaStore.remainingKeys())
			}
			counts := countTenantRows(t, uid)
			for _, tbl := range allTenantTables {
				if counts[tbl] != 0 {
					t.Fatalf("%s count = %d after fallback DeleteMe, want 0", tbl, counts[tbl])
				}
			}
		})
	}

	t.Run("Apple revoke failure revokes sessions, preserves user and GCS, and succeeds on retry", func(t *testing.T) {
		var failApple atomic.Bool
		failApple.Store(true)
		appleSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			if failApple.Load() {
				http.Error(w, `{"error":"server_error"}`, http.StatusInternalServerError)
				return
			}
			w.WriteHeader(http.StatusOK)
		}))
		t.Cleanup(appleSrv.Close)

		appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
			ClientID:       "com.rustatian.reflectionread",
			TeamID:         "TEAMID1234",
			KeyID:          "KEYID12345",
			PrivateKeyPEM:  p8PEM,
			RevokeEndpoint: appleSrv.URL,
			HTTPClient:     appleSrv.Client(),
		})
		if err != nil {
			t.Fatalf("NewAppleClient: %v", err)
		}

		encRefresh, err := cipher.Encrypt("apple-retry-token")
		if err != nil {
			t.Fatalf("Encrypt: %v", err)
		}
		uid := seedFullTenant(t, pool, "apple-retry", "apple", encRefresh)
		mediaStore := newFakeMediaStore("users/" + uid.String() + "/audio/n.m4a")
		meSvc := me.NewService(&me.ServiceConfig{
			Pool:         pool,
			Media:        mediaStore,
			AppleRevoker: appleClient,
			TokenCipher:  cipher,
			Now:          func() time.Time { return fixedNow },
		})

		srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
			me.RegisterConnectRoutes(mux, meSvc, signer)
		}))
		srv.Config.Protocols = server.NewProtocols()
		srv.Start()
		t.Cleanup(srv.Close)

		meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
		tok, err := signer.Issue(uid)
		if err != nil {
			t.Fatalf("Issue: %v", err)
		}

		delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		delReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.DeleteMe(t.Context(), delReq); connect.CodeOf(err) != connect.CodeUnavailable {
			t.Fatalf("code = %v, want CodeUnavailable", connect.CodeOf(err))
		}

		// Sessions must already be revoked, while user and GCS objects remain for safe retry.
		var activeSessions int
		err = db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(), "SELECT count(*) FROM user_sessions WHERE user_id = $1 AND revoked_at IS NULL", uid.String()).Scan(&activeSessions)
		})
		if err != nil || activeSessions != 0 {
			t.Fatalf("activeSessions = %d (err=%v), want 0", activeSessions, err)
		}
		if counts := countTenantRows(t, uid); counts["users"] != 1 {
			t.Fatalf("users count = %d, want 1 preserved for retry", counts["users"])
		}
		if len(mediaStore.remainingKeys()) != 1 {
			t.Fatalf("GCS keys should remain untouched when Apple revoke fails")
		}

		failApple.Store(false)
		retryReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		retryReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.DeleteMe(t.Context(), retryReq); err != nil {
			t.Fatalf("retry DeleteMe failed: %v", err)
		}
		if counts := countTenantRows(t, uid); counts["users"] != 0 {
			t.Fatalf("users count = %d after retry, want 0", counts["users"])
		}
		if len(mediaStore.remainingKeys()) != 0 {
			t.Fatalf("remaining GCS keys = %v after retry, want empty", mediaStore.remainingKeys())
		}
	})

	t.Run("Billing customer delete failure revokes sessions, preserves user and GCS, and succeeds on retry", func(t *testing.T) {
		uid := seedFullTenant(t, pool, "billing-retry", "google", nil)
		mediaStore := newFakeMediaStore("users/" + uid.String() + "/avatars/a.jpg")
		billingDeleter := &fakeBillingDeleter{err: errors.New("revenuecat unavailable")}

		meSvc := me.NewService(&me.ServiceConfig{
			Pool:           pool,
			Media:          mediaStore,
			BillingDeleter: billingDeleter,
			Now:            func() time.Time { return fixedNow },
		})

		srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
			me.RegisterConnectRoutes(mux, meSvc, signer)
		}))
		srv.Config.Protocols = server.NewProtocols()
		srv.Start()
		t.Cleanup(srv.Close)

		meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
		tok, err := signer.Issue(uid)
		if err != nil {
			t.Fatalf("Issue: %v", err)
		}

		delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		delReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.DeleteMe(t.Context(), delReq); connect.CodeOf(err) != connect.CodeUnavailable {
			t.Fatalf("code = %v, want CodeUnavailable", connect.CodeOf(err))
		}
		var activeSessions int
		err = db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(), "SELECT count(*) FROM user_sessions WHERE user_id = $1 AND revoked_at IS NULL", uid.String()).Scan(&activeSessions)
		})
		if err != nil || activeSessions != 0 {
			t.Fatalf("activeSessions = %d (err=%v), want 0", activeSessions, err)
		}
		if counts := countTenantRows(t, uid); counts["users"] != 1 {
			t.Fatalf("users count = %d, want 1 preserved for retry", counts["users"])
		}
		if len(mediaStore.remainingKeys()) != 1 {
			t.Fatalf("GCS keys should remain untouched when billing delete fails")
		}

		billingDeleter.setErr(nil)
		retryReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		retryReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.DeleteMe(t.Context(), retryReq); err != nil {
			t.Fatalf("retry DeleteMe failed: %v", err)
		}
		if counts := countTenantRows(t, uid); counts["users"] != 0 {
			t.Fatalf("users count = %d after retry, want 0", counts["users"])
		}
		if len(mediaStore.remainingKeys()) != 0 {
			t.Fatalf("remaining GCS keys = %v after retry, want empty", mediaStore.remainingKeys())
		}
		if gotDeleted := billingDeleter.deletedIDs(); !slices.Equal(gotDeleted, []string{uid.String(), uid.String()}) {
			t.Fatalf("billing delete attempts = %v, want two attempts for %s", gotDeleted, uid.String())
		}
	})

	t.Run("GCS delete failure preserves user for retry and completes after recovery", func(t *testing.T) {
		uid := seedFullTenant(t, pool, "gcs-retry", "google", nil)
		mediaStore := newFakeMediaStore("users/" + uid.String() + "/avatars/a.jpg")
		mediaStore.setDeleteErr(errors.New("gcs unavailable"))

		meSvc := me.NewService(&me.ServiceConfig{
			Pool:  pool,
			Media: mediaStore,
			Now:   func() time.Time { return fixedNow },
		})

		srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
			me.RegisterConnectRoutes(mux, meSvc, signer)
		}))
		srv.Config.Protocols = server.NewProtocols()
		srv.Start()
		t.Cleanup(srv.Close)

		meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
		tok, err := signer.Issue(uid)
		if err != nil {
			t.Fatalf("Issue: %v", err)
		}

		delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		delReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.DeleteMe(t.Context(), delReq); connect.CodeOf(err) != connect.CodeUnavailable {
			t.Fatalf("code = %v, want CodeUnavailable", connect.CodeOf(err))
		}
		if counts := countTenantRows(t, uid); counts["users"] != 1 {
			t.Fatalf("users count = %d, want 1 preserved for retry", counts["users"])
		}

		mediaStore.setDeleteErr(nil)
		retryReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
		retryReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.DeleteMe(t.Context(), retryReq); err != nil {
			t.Fatalf("retry DeleteMe failed: %v", err)
		}
		if counts := countTenantRows(t, uid); counts["users"] != 0 {
			t.Fatalf("users count = %d after retry, want 0", counts["users"])
		}
	})

	failClosedCases := []struct {
		name         string
		hasToken     bool
		media        me.MediaStore
		appleRevoker me.AppleRevoker
		tokenCipher  *auth.TokenCipher
	}{
		{
			name:         "fails closed when MediaStore is nil",
			hasToken:     false,
			media:        nil,
			appleRevoker: nil,
			tokenCipher:  nil,
		},
		{
			name:         "fails closed when Apple refresh token exists but AppleRevoker is nil",
			hasToken:     true,
			media:        newFakeMediaStore(),
			appleRevoker: nil,
			tokenCipher:  cipher,
		},
	}

	for _, tc := range failClosedCases {
		t.Run(tc.name, func(t *testing.T) {
			var enc []byte
			if tc.hasToken {
				var err error
				enc, err = cipher.Encrypt("stored-apple-token")
				if err != nil {
					t.Fatalf("Encrypt: %v", err)
				}
			}
			uid := seedFullTenant(t, pool, "fail-closed", "apple", enc)
			meSvc := me.NewService(&me.ServiceConfig{
				Pool:         pool,
				Media:        tc.media,
				AppleRevoker: tc.appleRevoker,
				TokenCipher:  tc.tokenCipher,
				Now:          func() time.Time { return fixedNow },
			})

			srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
				me.RegisterConnectRoutes(mux, meSvc, signer)
			}))
			srv.Config.Protocols = server.NewProtocols()
			srv.Start()
			t.Cleanup(srv.Close)

			meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
			tok, err := signer.Issue(uid)
			if err != nil {
				t.Fatalf("Issue: %v", err)
			}

			delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
			delReq.Header().Set("Authorization", "Bearer "+tok)
			if _, err := meClient.DeleteMe(t.Context(), delReq); connect.CodeOf(err) != connect.CodeUnavailable {
				t.Fatalf("code = %v, want CodeUnavailable", connect.CodeOf(err))
			}
			if counts := countTenantRows(t, uid); counts["users"] != 1 {
				t.Fatalf("users count = %d, want 1 preserved when misconfigured", counts["users"])
			}
		})
	}
}

func TestRevokeAIConsent(t *testing.T) {
	pool := openAppPool(t)
	nowMu := sync.Mutex{}
	currentNow := time.Date(2026, 12, 4, 14, 0, 0, 0, time.UTC)
	nowFn := func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return currentNow
	}
	setNow := func(ts time.Time) {
		nowMu.Lock()
		currentNow = ts
		nowMu.Unlock()
	}

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, nowFn)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	meSvc := me.NewService(&me.ServiceConfig{
		Pool:  pool,
		Media: newFakeMediaStore(),
		Now:   nowFn,
	})

	bookStub := &stubBookHandler{}
	libStub := &stubLibraryHandler{}
	insightStub := &stubInsightHandler{}
	interceptors := connect.WithInterceptors(
		auth.NewAuthInterceptor(signer),
		me.NewAIConsentInterceptor(meSvc, nil),
	)

	srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
		p, h := reflectionreadv1connect.NewBookServiceHandler(bookStub, interceptors)
		mux.Handle(p, h)
		p, h = reflectionreadv1connect.NewLibraryServiceHandler(libStub, interceptors)
		mux.Handle(p, h)
		p, h = reflectionreadv1connect.NewInsightServiceHandler(insightStub, interceptors)
		mux.Handle(p, h)
	}))
	srv.Config.Protocols = server.NewProtocols()
	srv.Start()
	t.Cleanup(srv.Close)

	httpClient := newH2CClient()
	meClient := reflectionreadv1connect.NewMeServiceClient(httpClient, srv.URL, connect.WithGRPC())
	bookClient := reflectionreadv1connect.NewBookServiceClient(httpClient, srv.URL, connect.WithGRPC())
	libClient := reflectionreadv1connect.NewLibraryServiceClient(httpClient, srv.URL, connect.WithGRPC())
	insightClient := reflectionreadv1connect.NewInsightServiceClient(httpClient, srv.URL, connect.WithGRPC())

	t.Run("revoking consent clears user flags, writes audit trail, fails in-flight AI jobs, blocks AI RPCs, and allows re-grant", func(t *testing.T) {
		uid := seedUser(t, pool, "Consent Revoker")
		tok, err := signer.Issue(uid)
		if err != nil {
			t.Fatalf("Issue token: %v", err)
		}

		// 1. Grant consent (repeating the same version is idempotent and writes only one audit row).
		grantAt := time.Date(2026, 12, 4, 14, 0, 0, 0, time.UTC)
		setNow(grantAt)
		grantReq := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "2026-12-v1"})
		grantReq.Header().Set("Authorization", "Bearer "+tok)
		grantResp, err := meClient.RecordAiConsent(t.Context(), grantReq)
		if err != nil {
			t.Fatalf("RecordAiConsent: %v", err)
		}
		if grantResp.Msg.GetProfile().GetAiConsentAt() == nil {
			t.Fatal("expected non-nil ai_consent_at after grant")
		}
		setNow(grantAt.Add(30 * time.Second))
		repeatGrantReq := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "2026-12-v1"})
		repeatGrantReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.RecordAiConsent(t.Context(), repeatGrantReq); err != nil {
			t.Fatalf("repeat RecordAiConsent: %v", err)
		}

		// Seed in-flight AI jobs to confirm revocation transitions them out of queued/processing.
		bookID := uuid.NewV7()
		voiceNoteID := uuid.NewV7()
		reflectionID := uuid.NewV7()
		snapshotID := uuid.NewV7()
		err = db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
			ctx := t.Context()
			if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Deep Work', 'Cal Newport', 'reading')", bookID.String(), uid.String()); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO notes (id, user_id, user_book_id, kind, content, audio_gcs_key, transcription_status) VALUES ($1, $2, $3, 'voice', '', $4, 'processing')", voiceNoteID.String(), uid.String(), bookID.String(), "users/"+uid.String()+"/audio/n1.m4a"); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO reflections (id, user_id, user_book_id, version, status) VALUES ($1, $2, $3, 1, 'queued')", reflectionID.String(), uid.String(), bookID.String()); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, "INSERT INTO insight_snapshots (id, user_id, period, status) VALUES ($1, $2, 'year', 'processing')", snapshotID.String(), uid.String())
			return err
		})
		if err != nil {
			t.Fatalf("seed in-flight AI jobs: %v", err)
		}

		// 2. Revoke consent.
		revokeAt := grantAt.Add(2 * time.Minute)
		setNow(revokeAt)
		revokeReq := connect.NewRequest(&reflectionreadv1.RevokeAiConsentRequest{})
		revokeReq.Header().Set("Authorization", "Bearer "+tok)
		revokeResp, err := meClient.RevokeAiConsent(t.Context(), revokeReq)
		if err != nil {
			t.Fatalf("RevokeAiConsent: %v", err)
		}
		if revokeResp.Msg.GetProfile().GetAiConsentAt() != nil {
			t.Fatalf("ai_consent_at = %v after revoke, want nil", revokeResp.Msg.GetProfile().GetAiConsentAt())
		}

		// 3. Second revoke is idempotent and does not append a duplicate audit event.
		secondRevokeAt := revokeAt.Add(time.Minute)
		setNow(secondRevokeAt)
		revokeAgainReq := connect.NewRequest(&reflectionreadv1.RevokeAiConsentRequest{})
		revokeAgainReq.Header().Set("Authorization", "Bearer "+tok)
		revokeAgainResp, err := meClient.RevokeAiConsent(t.Context(), revokeAgainReq)
		if err != nil {
			t.Fatalf("second RevokeAiConsent: %v", err)
		}
		if revokeAgainResp.Msg.GetProfile().GetAiConsentAt() != nil {
			t.Fatalf("ai_consent_at = %v after idempotent revoke, want nil", revokeAgainResp.Msg.GetProfile().GetAiConsentAt())
		}

		// Verify DB state: users flags NULL, 2 audit rows (granted then revoked), in-flight jobs marked failed.
		type auditEvent struct {
			action  string
			version *string
			at      time.Time
		}
		var (
			storedAt       *time.Time
			storedVersion  *string
			auditEvents    []auditEvent
			noteStatus     *string
			noteErr        *string
			reflStatus     string
			snapshotStatus string
		)
		err = db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
			ctx := t.Context()
			if err := tx.QueryRow(ctx, "SELECT ai_consent_at, ai_consent_version FROM users WHERE id = $1", uid.String()).Scan(&storedAt, &storedVersion); err != nil {
				return err
			}
			rows, err := tx.Query(ctx, "SELECT action, consent_version, created_at FROM user_consent_events WHERE user_id = $1 ORDER BY created_at ASC", uid.String())
			if err != nil {
				return err
			}
			for rows.Next() {
				var ev auditEvent
				if err := rows.Scan(&ev.action, &ev.version, &ev.at); err != nil {
					rows.Close()
					return err
				}
				auditEvents = append(auditEvents, ev)
			}
			if err := rows.Err(); err != nil {
				rows.Close()
				return err
			}
			rows.Close()

			if err := tx.QueryRow(ctx, "SELECT transcription_status, transcription_error FROM notes WHERE id = $1", voiceNoteID.String()).Scan(&noteStatus, &noteErr); err != nil {
				return err
			}
			if err := tx.QueryRow(ctx, "SELECT status FROM reflections WHERE id = $1", reflectionID.String()).Scan(&reflStatus); err != nil {
				return err
			}
			return tx.QueryRow(ctx, "SELECT status FROM insight_snapshots WHERE id = $1", snapshotID.String()).Scan(&snapshotStatus)
		})
		if err != nil {
			t.Fatalf("verify DB after revoke: %v", err)
		}
		if storedAt != nil || storedVersion != nil {
			t.Fatalf("users consent columns = (%v, %v), want (nil, nil)", storedAt, storedVersion)
		}
		if len(auditEvents) != 2 {
			t.Fatalf("auditEvents len = %d, want 2 (%+v)", len(auditEvents), auditEvents)
		}
		if auditEvents[0].action != "granted" || auditEvents[0].version == nil || *auditEvents[0].version != "2026-12-v1" || !auditEvents[0].at.UTC().Equal(grantAt) {
			t.Fatalf("auditEvents[0] = %+v, want granted 2026-12-v1 at %v", auditEvents[0], grantAt)
		}
		if auditEvents[1].action != "revoked" || auditEvents[1].version == nil || *auditEvents[1].version != "2026-12-v1" || !auditEvents[1].at.UTC().Equal(revokeAt) {
			t.Fatalf("auditEvents[1] = %+v, want revoked 2026-12-v1 at %v", auditEvents[1], revokeAt)
		}
		if noteStatus == nil || *noteStatus != "failed" || noteErr == nil || *noteErr != "AI consent withdrawn" {
			t.Fatalf("voice note status/error = (%v, %v), want (failed, AI consent withdrawn)", noteStatus, noteErr)
		}
		if reflStatus != "failed" || snapshotStatus != "failed" {
			t.Fatalf("in-flight reflection/snapshot status = (%q, %q), want (failed, failed)", reflStatus, snapshotStatus)
		}

		// 4. All 4 AI RPCs are immediately blocked with CodeFailedPrecondition (consent_required), while non-AI RPCs still work.
		blockedCases := []struct {
			name string
			call func(context.Context) error
		}{
			{
				name: "BookService.SuggestSkills",
				call: func(ctx context.Context) error {
					req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{Title: "Deep Work", Author: "Cal Newport"})
					req.Header().Set("Authorization", "Bearer "+tok)
					_, err := bookClient.SuggestSkills(ctx, req)
					return err
				},
			},
			{
				name: "LibraryService.EnqueueNoteTranscription",
				call: func(ctx context.Context) error {
					req := connect.NewRequest(&reflectionreadv1.EnqueueNoteTranscriptionRequest{NoteId: voiceNoteID.String()})
					req.Header().Set("Authorization", "Bearer "+tok)
					_, err := libClient.EnqueueNoteTranscription(ctx, req)
					return err
				},
			},
			{
				name: "LibraryService.GenerateBookReflection",
				call: func(ctx context.Context) error {
					req := connect.NewRequest(&reflectionreadv1.GenerateBookReflectionRequest{UserBookId: bookID.String()})
					req.Header().Set("Authorization", "Bearer "+tok)
					_, err := libClient.GenerateBookReflection(ctx, req)
					return err
				},
			},
			{
				name: "InsightService.RefreshInsights",
				call: func(ctx context.Context) error {
					req := connect.NewRequest(&reflectionreadv1.RefreshInsightsRequest{Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR})
					req.Header().Set("Authorization", "Bearer "+tok)
					_, err := insightClient.RefreshInsights(ctx, req)
					return err
				},
			},
		}
		for _, tc := range blockedCases {
			err := tc.call(t.Context())
			if got := connect.CodeOf(err); got != connect.CodeFailedPrecondition {
				t.Fatalf("%s code after revoke = %v (err=%v), want CodeFailedPrecondition", tc.name, got, err)
			}
			connErr, ok := errors.AsType[*connect.Error](err)
			if !ok || connErr.Message() != "consent_required" {
				t.Fatalf("%s message = %q, want consent_required", tc.name, err.Error())
			}
		}

		// Non-AI RPC still works after consent revocation.
		searchReq := connect.NewRequest(&reflectionreadv1.SearchBooksRequest{Query: "Deep Work"})
		searchReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := bookClient.SearchBooks(t.Context(), searchReq); err != nil {
			t.Fatalf("SearchBooks failed after consent revoke: %v", err)
		}

		// 5. Re-granting restores AI RPCs and appends a third audit event.
		regrantAt := secondRevokeAt.Add(time.Minute)
		setNow(regrantAt)
		regrantReq := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "2026-12-v2"})
		regrantReq.Header().Set("Authorization", "Bearer "+tok)
		if _, err := meClient.RecordAiConsent(t.Context(), regrantReq); err != nil {
			t.Fatalf("re-grant RecordAiConsent: %v", err)
		}
		for _, tc := range blockedCases {
			if err := tc.call(t.Context()); err != nil {
				t.Fatalf("%s failed after re-grant: %v", tc.name, err)
			}
		}
	})

	errorCases := []struct {
		name     string
		token    func(t *testing.T) string
		wantCode connect.Code
	}{
		{
			name:     "unauthenticated request is rejected",
			token:    func(*testing.T) string { return "" },
			wantCode: connect.CodeUnauthenticated,
		},
		{
			name: "missing user returns CodeNotFound",
			token: func(t *testing.T) string {
				tok, err := signer.Issue(uuid.NewV7())
				if err != nil {
					t.Fatalf("Issue ghost token: %v", err)
				}
				return tok
			},
			wantCode: connect.CodeNotFound,
		},
	}

	for _, tc := range errorCases {
		t.Run(tc.name, func(t *testing.T) {
			req := connect.NewRequest(&reflectionreadv1.RevokeAiConsentRequest{})
			if tok := tc.token(t); tok != "" {
				req.Header().Set("Authorization", "Bearer "+tok)
			}
			_, err := meClient.RevokeAiConsent(t.Context(), req)
			if got := connect.CodeOf(err); got != tc.wantCode {
				t.Fatalf("code = %v (err=%v), want %v", got, err, tc.wantCode)
			}
		})
	}
}

func TestExportMyData(t *testing.T) {
	pool := openAppPool(t)
	fixedNow := time.Date(2026, 12, 4, 15, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return fixedNow })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	wrapper, err := envelope.NewLocalKeyWrapper(bytes.Repeat([]byte{0x42}, 32))
	if err != nil {
		t.Fatalf("NewLocalKeyWrapper: %v", err)
	}
	envCipher, err := envelope.NewCipher(&envelope.Config{Wrapper: wrapper})
	if err != nil {
		t.Fatalf("NewCipher: %v", err)
	}

	t.Run("exports complete decrypted user archive with signed media URLs and excludes secrets and other tenants", func(t *testing.T) {
		mediaStore := newFakeMediaStore()
		meSvc := me.NewService(&me.ServiceConfig{
			Pool:           pool,
			Media:          mediaStore,
			EnvelopeCipher: envCipher,
			QuotaLimits: auth.QuotaLimits{
				FreeVoiceMinutes: 30,
				ProVoiceMinutes:  120,
				FreeReflections:  5,
				ProReflections:   50,
			},
			Now: func() time.Time { return fixedNow },
		})

		srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
			me.RegisterConnectRoutes(mux, meSvc, signer)
		}))
		srv.Config.Protocols = server.NewProtocols()
		srv.Start()
		t.Cleanup(srv.Close)
		meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())

		// Seed another tenant to verify tenant isolation.
		_ = seedFullTenant(t, pool, "other-tenant-secret-marker", "google", nil)

		userID := uuid.NewV7()
		bookID := uuid.NewV7()
		deletedBookID := uuid.NewV7()
		skillID := uuid.NewV7()
		textNoteID := uuid.NewV7()
		voiceNoteID := uuid.NewV7()
		reflectionID := uuid.NewV7()
		actionID := uuid.NewV7()
		snapshotID := uuid.NewV7()
		avatarKey := "users/" + userID.String() + "/avatars/me.jpg"
		coverKey := "users/" + userID.String() + "/covers/book1.jpg"
		audioKey := "users/" + userID.String() + "/audio/voice1.m4a"
		consentGrantedAt := fixedNow.Add(-2 * time.Hour)
		consentRevokedAt := fixedNow.Add(-1 * time.Hour)
		deletedAt := fixedNow.Add(-30 * time.Minute)
		expiresAt := fixedNow.Add(30 * 24 * time.Hour)

		err := db.WithTenantTx(t.Context(), pool, userID, func(tx pgx.Tx) error {
			ctx := t.Context()
			if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'placeholder')", userID.String()); err != nil {
				return err
			}
			ukey, err := envCipher.WriteKeyTx(ctx, tx, userID)
			if err != nil {
				return err
			}
			encName, err := ukey.EncryptString(envelope.FieldAAD(userID, "users", userID.String(), "display_name"), "Ada Lovelace")
			if err != nil {
				return err
			}
			encRole, err := ukey.EncryptOptionalString(envelope.FieldAAD(userID, "users", userID.String(), "role_headline"), new("Systems Engineer"))
			if err != nil {
				return err
			}
			encBio, err := ukey.EncryptOptionalString(envelope.FieldAAD(userID, "users", userID.String(), "bio"), new("Reading computing history"))
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`UPDATE users
				 SET display_name = $2, role_headline = $3, bio = $4, avatar_gcs_key = $5,
				     ai_consent_at = $6, ai_consent_version = '2026-12-v1'
				 WHERE id = $1`,
				userID.String(), encName, encRole, encBio, avatarKey, consentGrantedAt,
			); err != nil {
				return err
			}

			encEmail, err := ukey.EncryptOptionalString(envelope.FieldAAD(userID, "user_identities", "apple:sub-ada", "email"), new("ada@example.com"))
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_identities (id, user_id, provider, provider_sub, email, encrypted_apple_refresh_token)
				 VALUES ($1, $2, 'apple', 'sub-ada', $3, $4)`,
				uuid.NewV7().String(), userID.String(), encEmail, []byte("secret-apple-refresh-bytes"),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at)
				 VALUES ($1, $2, $3, $4, $5)`,
				uuid.NewV7().String(), userID.String(), uuid.NewV7().String(), []byte("secret-session-hash"), fixedNow.Add(time.Hour),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version, created_at)
				 VALUES ($1, $2, 'ai_processing', 'granted', '2026-12-v1', $3),
				        ($4, $2, 'ai_processing', 'revoked', '2026-12-v1', $5)`,
				uuid.NewV7().String(), userID.String(), consentGrantedAt, uuid.NewV7().String(), consentRevokedAt,
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, 'Systems Thinking')", skillID.String(), userID.String()); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO user_focus_skills (user_id, user_skill_id) VALUES ($1, $2)", userID.String(), skillID.String()); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_books (id, user_id, title, author, published_year, page_count, current_page, status, custom_cover_gcs_key)
				 VALUES ($1, $2, 'Thinking in Systems', 'Donella Meadows', 2008, 240, 120, 'reading', $3)`,
				bookID.String(), userID.String(), coverKey,
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_books (id, user_id, title, author, status, deleted_at)
				 VALUES ($1, $2, 'Old Deleted Book', 'Author', 'read', $3)`,
				deletedBookID.String(), userID.String(), deletedAt,
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO user_book_skills (user_id, user_book_id, user_skill_id) VALUES ($1, $2, $3)", userID.String(), bookID.String(), skillID.String()); err != nil {
				return err
			}

			encTextNote, err := ukey.EncryptString(envelope.FieldAAD(userID, "notes", textNoteID.String(), "content"), "Feedback loops drive system behavior.")
			if err != nil {
				return err
			}
			encVoiceNote, err := ukey.EncryptString(envelope.FieldAAD(userID, "notes", voiceNoteID.String(), "content"), "Voice transcript about leverage points.")
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO notes (id, user_id, user_book_id, kind, content) VALUES ($1, $2, $3, 'text', $4)`,
				textNoteID.String(), userID.String(), bookID.String(), encTextNote,
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO notes (id, user_id, user_book_id, kind, content, audio_gcs_key, audio_duration_sec, audio_size_bytes, transcription_status)
				 VALUES ($1, $2, $3, 'voice', $4, $5, 90, 240000, 'ready')`,
				voiceNoteID.String(), userID.String(), bookID.String(), encVoiceNote, audioKey,
			); err != nil {
				return err
			}

			sectionsJSON := []byte(`{"what_stayed":"Leverage points","where_stuck":"Delays","aha_moments":"Mental models","personal_connections":"Incident postmortems"}`)
			encSections, err := ukey.EncryptJSONB(envelope.FieldAAD(userID, "reflections", reflectionID.String(), "sections"), sectionsJSON)
			if err != nil {
				return err
			}
			encSummary, err := ukey.EncryptOptionalString(envelope.FieldAAD(userID, "reflections", reflectionID.String(), "summary_short"), new("Core summary of systems thinking"))
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflections (id, user_id, user_book_id, version, status, sections, summary_short, generated_at)
				 VALUES ($1, $2, $3, 1, 'ready', $4::jsonb, $5, $6)`,
				reflectionID.String(), userID.String(), bookID.String(), encSections, encSummary, fixedNow,
			); err != nil {
				return err
			}

			encAction, err := ukey.EncryptString(envelope.FieldAAD(userID, "reflection_actions", actionID.String(), "text"), "Map system delays before tuning alerts.")
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text, is_completed, is_user_edited, sort_order)
				 VALUES ($1, $2, $3, $4, $5, true, true, 1)`,
				actionID.String(), userID.String(), bookID.String(), reflectionID.String(), encAction,
			); err != nil {
				return err
			}

			encInsight, err := ukey.EncryptOptionalString(envelope.FieldAAD(userID, "insight_snapshots", snapshotID.String(), "key_insight"), new("You consistently connect mental models to engineering work."))
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO insight_snapshots (id, user_id, period, status, key_insight, generated_at)
				 VALUES ($1, $2, 'year', 'ready', $3, $4)`,
				snapshotID.String(), userID.String(), encInsight, fixedNow,
			); err != nil {
				return err
			}

			if _, err := tx.Exec(ctx,
				`INSERT INTO entitlements (user_id, tier, status, expires_at, will_renew, revenuecat_original_app_user_id)
				 VALUES ($1, 'pro', 'active', $2, true, 'rc_secret_original_user_id')`,
				userID.String(), expiresAt,
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO iap_events (event_id, user_id, event_type, payload)
				 VALUES ($1, $2, 'INITIAL_PURCHASE', '{"secret_rc_webhook":"do-not-export"}'::jsonb)`,
				"evt-"+uuid.NewV7().String(), userID.String(),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, audio_seconds, cost_micros, created_at)
				 VALUES ($1, $2, 'secret-usage-idem-1', 'transcribe', 'gemini-3.5-flash-lite', 90, 9999, $3),
				        ($4, $2, 'secret-usage-idem-2', 'reflect', 'gemini-4-hydrogen', 0, 8888, $3)`,
				uuid.NewV7().String(), userID.String(), fixedNow, uuid.NewV7().String(),
			); err != nil {
				return err
			}
			_, err = tx.Exec(ctx,
				`INSERT INTO idempotency_keys (user_id, idempotency_key, procedure, request_hash, response_payload, expires_at)
				 VALUES ($1, 'secret-rpc-idem', '/reflectionread.v1.LibraryService/AddBook', $2, $3, $4)`,
				userID.String(), []byte("secret-req-hash"), []byte("secret-cached-response"), fixedNow.Add(time.Hour),
			)
			return err
		})
		if err != nil {
			t.Fatalf("seed encrypted user: %v", err)
		}
		t.Cleanup(func() {
			cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanupCtx, pool, userID, func(tx pgx.Tx) error {
				_, err := tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", userID.String())
				return err
			})
		})

		tok, err := signer.Issue(userID)
		if err != nil {
			t.Fatalf("Issue token: %v", err)
		}
		req := connect.NewRequest(&reflectionreadv1.ExportMyDataRequest{})
		req.Header().Set("Authorization", "Bearer "+tok)
		resp, err := meClient.ExportMyData(t.Context(), req)
		if err != nil {
			t.Fatalf("ExportMyData: %v", err)
		}

		if resp.Msg.GetFilename() != "reflection-read-export-2026-12-04.json" {
			t.Fatalf("filename = %q, want reflection-read-export-2026-12-04.json", resp.Msg.GetFilename())
		}
		if resp.Msg.GetSchemaVersion() != me.ExportSchemaVersion {
			t.Fatalf("schema_version = %q, want %q", resp.Msg.GetSchemaVersion(), me.ExportSchemaVersion)
		}
		if resp.Msg.GetExportedAt() == nil || !resp.Msg.GetExportedAt().AsTime().Equal(fixedNow) {
			t.Fatalf("exported_at = %v, want %v", resp.Msg.GetExportedAt(), fixedNow)
		}

		rawJSON := string(resp.Msg.GetJsonData())
		forbidden := []string{
			"enc:v1:",
			"_enc_v1",
			"wrapped_dek",
			"secret-apple-refresh-bytes",
			"sub-ada",
			"secret-session-hash",
			"rc_secret_original_user_id",
			"secret_rc_webhook",
			"secret-usage-idem-1",
			"cost_micros",
			"secret-rpc-idem",
			"secret-cached-response",
			"other-tenant-secret-marker",
		}
		for _, needle := range forbidden {
			if strings.Contains(rawJSON, needle) {
				t.Fatalf("export JSON leaked forbidden internal/secret marker %q", needle)
			}
		}

		var doc struct {
			SchemaVersion     string     `json:"schema_version"`
			ExportedAt        time.Time  `json:"exported_at"`
			MediaURLsExpireAt *time.Time `json:"media_urls_expire_at"`
			Profile           struct {
				ID               string     `json:"id"`
				DisplayName      string     `json:"display_name"`
				RoleHeadline     *string    `json:"role_headline"`
				Bio              *string    `json:"bio"`
				AvatarURL        *string    `json:"avatar_url"`
				FocusSkills      []string   `json:"focus_skills"`
				AIConsentAt      *time.Time `json:"ai_consent_at"`
				AIConsentVersion *string    `json:"ai_consent_version"`
			} `json:"profile"`
			Identities []struct {
				Provider string  `json:"provider"`
				Email    *string `json:"email"`
			} `json:"identities"`
			ConsentHistory []struct {
				Action         string  `json:"action"`
				ConsentVersion *string `json:"consent_version"`
			} `json:"consent_history"`
			Entitlement struct {
				Tier      string `json:"tier"`
				Status    string `json:"status"`
				WillRenew bool   `json:"will_renew"`
			} `json:"entitlement"`
			Quota struct {
				VoiceMinutesUsed  float64 `json:"voice_minutes_used"`
				VoiceMinutesLimit int     `json:"voice_minutes_limit"`
				ReflectionsUsed   int     `json:"reflections_used"`
				ReflectionsLimit  int     `json:"reflections_limit"`
			} `json:"quota"`
			Skills []struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			} `json:"skills"`
			Books []struct {
				ID             string     `json:"id"`
				Title          string     `json:"title"`
				Author         string     `json:"author"`
				Skills         []string   `json:"skills"`
				CustomCoverURL *string    `json:"custom_cover_url"`
				DeletedAt      *time.Time `json:"deleted_at"`
			} `json:"books"`
			Notes []struct {
				ID       string  `json:"id"`
				Kind     string  `json:"kind"`
				Content  string  `json:"content"`
				AudioURL *string `json:"audio_url"`
			} `json:"notes"`
			Reflections []struct {
				ID                  string  `json:"id"`
				WhatStayed          *string `json:"what_stayed"`
				WhereStuck          *string `json:"where_stuck"`
				AhaMoments          *string `json:"aha_moments"`
				PersonalConnections *string `json:"personal_connections"`
				SummaryShort        *string `json:"summary_short"`
			} `json:"reflections"`
			ReflectionActions []struct {
				ID          string `json:"id"`
				Text        string `json:"text"`
				IsCompleted bool   `json:"is_completed"`
			} `json:"reflection_actions"`
			Insights []struct {
				ID         string  `json:"id"`
				Period     string  `json:"period"`
				KeyInsight *string `json:"key_insight"`
			} `json:"insights"`
		}
		if err := json.Unmarshal(resp.Msg.GetJsonData(), &doc); err != nil {
			t.Fatalf("unmarshal export JSON: %v", err)
		}

		wantMediaExpiry := fixedNow.Add(me.DefaultExportMediaTTL)
		if doc.MediaURLsExpireAt == nil || !doc.MediaURLsExpireAt.Equal(wantMediaExpiry) {
			t.Fatalf("media_urls_expire_at = %v, want %v", doc.MediaURLsExpireAt, wantMediaExpiry)
		}
		if doc.Profile.ID != userID.String() || doc.Profile.DisplayName != "Ada Lovelace" {
			t.Fatalf("profile id/name = (%q, %q), want (%q, Ada Lovelace)", doc.Profile.ID, doc.Profile.DisplayName, userID.String())
		}
		if doc.Profile.RoleHeadline == nil || *doc.Profile.RoleHeadline != "Systems Engineer" {
			t.Fatalf("role_headline = %v, want Systems Engineer", doc.Profile.RoleHeadline)
		}
		if doc.Profile.Bio == nil || *doc.Profile.Bio != "Reading computing history" {
			t.Fatalf("bio = %v, want Reading computing history", doc.Profile.Bio)
		}
		if doc.Profile.AvatarURL == nil || !strings.Contains(*doc.Profile.AvatarURL, avatarKey) || !strings.Contains(*doc.Profile.AvatarURL, fmt.Sprintf("get_exp=%d", wantMediaExpiry.Unix())) {
			t.Fatalf("avatar_url = %v, want signed URL for %s expiring at %d", doc.Profile.AvatarURL, avatarKey, wantMediaExpiry.Unix())
		}
		if !slices.Equal(doc.Profile.FocusSkills, []string{"Systems Thinking"}) {
			t.Fatalf("focus_skills = %v, want [Systems Thinking]", doc.Profile.FocusSkills)
		}
		if len(doc.Identities) != 1 || doc.Identities[0].Provider != "apple" || doc.Identities[0].Email == nil || *doc.Identities[0].Email != "ada@example.com" {
			t.Fatalf("identities = %+v, want apple ada@example.com", doc.Identities)
		}
		if len(doc.ConsentHistory) != 2 || doc.ConsentHistory[0].Action != "granted" || doc.ConsentHistory[1].Action != "revoked" {
			t.Fatalf("consent_history = %+v, want [granted, revoked]", doc.ConsentHistory)
		}
		if doc.Entitlement.Tier != "pro" || doc.Entitlement.Status != "active" || !doc.Entitlement.WillRenew {
			t.Fatalf("entitlement = %+v, want pro active will_renew=true", doc.Entitlement)
		}
		if doc.Quota.VoiceMinutesUsed != 1.5 || doc.Quota.VoiceMinutesLimit != 120 || doc.Quota.ReflectionsUsed != 1 || doc.Quota.ReflectionsLimit != 50 {
			t.Fatalf("quota = %+v, want voice 1.5/120 reflections 1/50", doc.Quota)
		}
		if len(doc.Books) != 2 {
			t.Fatalf("books len = %d, want 2 (active + tombstone)", len(doc.Books))
		}
		var foundActiveBook, foundDeletedBook bool
		for _, b := range doc.Books {
			switch b.ID {
			case bookID.String():
				foundActiveBook = true
				if b.Title != "Thinking in Systems" || !slices.Equal(b.Skills, []string{"Systems Thinking"}) {
					t.Fatalf("active book = %+v, unexpected title or skills", b)
				}
				if b.CustomCoverURL == nil || !strings.Contains(*b.CustomCoverURL, coverKey) {
					t.Fatalf("custom_cover_url = %v, want signed URL for %s", b.CustomCoverURL, coverKey)
				}
			case deletedBookID.String():
				foundDeletedBook = true
				if b.DeletedAt == nil {
					t.Fatalf("deleted book missing deleted_at")
				}
			}
		}
		if !foundActiveBook || !foundDeletedBook {
			t.Fatalf("expected both active and deleted books in export, got %+v", doc.Books)
		}
		if len(doc.Notes) != 2 {
			t.Fatalf("notes len = %d, want 2", len(doc.Notes))
		}
		for _, n := range doc.Notes {
			switch n.ID {
			case textNoteID.String():
				if n.Content != "Feedback loops drive system behavior." || n.AudioURL != nil {
					t.Fatalf("text note = %+v", n)
				}
			case voiceNoteID.String():
				if n.Content != "Voice transcript about leverage points." || n.AudioURL == nil || !strings.Contains(*n.AudioURL, audioKey) {
					t.Fatalf("voice note = %+v", n)
				}
			}
		}
		if len(doc.Reflections) != 1 || doc.Reflections[0].WhatStayed == nil || *doc.Reflections[0].WhatStayed != "Leverage points" || doc.Reflections[0].SummaryShort == nil || *doc.Reflections[0].SummaryShort != "Core summary of systems thinking" {
			t.Fatalf("reflections = %+v", doc.Reflections)
		}
		if len(doc.ReflectionActions) != 1 || doc.ReflectionActions[0].Text != "Map system delays before tuning alerts." || !doc.ReflectionActions[0].IsCompleted {
			t.Fatalf("reflection_actions = %+v", doc.ReflectionActions)
		}
		if len(doc.Insights) != 1 || doc.Insights[0].KeyInsight == nil || *doc.Insights[0].KeyInsight != "You consistently connect mental models to engineering work." {
			t.Fatalf("insights = %+v", doc.Insights)
		}
	})

	t.Run("minimal plaintext user with no media omits media_urls_expire_at and encodes empty slices as arrays", func(t *testing.T) {
		meSvc := me.NewService(&me.ServiceConfig{
			Pool:  pool,
			Media: newFakeMediaStore(),
			Now:   func() time.Time { return fixedNow },
		})
		srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
			me.RegisterConnectRoutes(mux, meSvc, signer)
		}))
		srv.Config.Protocols = server.NewProtocols()
		srv.Start()
		t.Cleanup(srv.Close)
		meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())

		uid := seedUser(t, pool, "Minimal Reader")
		tok, err := signer.Issue(uid)
		if err != nil {
			t.Fatalf("Issue token: %v", err)
		}
		req := connect.NewRequest(&reflectionreadv1.ExportMyDataRequest{})
		req.Header().Set("Authorization", "Bearer "+tok)
		resp, err := meClient.ExportMyData(t.Context(), req)
		if err != nil {
			t.Fatalf("ExportMyData: %v", err)
		}

		var raw map[string]any
		if err := json.Unmarshal(resp.Msg.GetJsonData(), &raw); err != nil {
			t.Fatalf("unmarshal raw export: %v", err)
		}
		if _, exists := raw["media_urls_expire_at"]; exists {
			t.Fatalf("media_urls_expire_at should be omitted when user has no media URLs")
		}
		for _, arrField := range []string{"identities", "consent_history", "skills", "books", "notes", "reflections", "reflection_actions", "insights"} {
			v, ok := raw[arrField].([]any)
			if !ok || len(v) != 0 {
				t.Fatalf("%s = %#v, want empty JSON array []", arrField, raw[arrField])
			}
		}
	})

	errorCases := []struct {
		name     string
		setup    func(t *testing.T) (*me.Service, string)
		wantCode connect.Code
	}{
		{
			name: "unauthenticated request returns CodeUnauthenticated",
			setup: func(*testing.T) (*me.Service, string) {
				return me.NewService(&me.ServiceConfig{Pool: pool, Media: newFakeMediaStore(), Now: func() time.Time { return fixedNow }}), ""
			},
			wantCode: connect.CodeUnauthenticated,
		},
		{
			name: "missing user returns CodeNotFound",
			setup: func(t *testing.T) (*me.Service, string) {
				tok, err := signer.Issue(uuid.NewV7())
				if err != nil {
					t.Fatalf("Issue token: %v", err)
				}
				return me.NewService(&me.ServiceConfig{Pool: pool, Media: newFakeMediaStore(), Now: func() time.Time { return fixedNow }}), tok
			},
			wantCode: connect.CodeNotFound,
		},
		{
			name: "signed media URL failure returns CodeUnavailable",
			setup: func(t *testing.T) (*me.Service, string) {
				uid := seedFullTenant(t, pool, "export-sign-fail", "google", nil)
				mediaStore := newFakeMediaStore()
				mediaStore.setSignGetErr(errors.New("iam sign failed"))
				tok, err := signer.Issue(uid)
				if err != nil {
					t.Fatalf("Issue token: %v", err)
				}
				return me.NewService(&me.ServiceConfig{Pool: pool, Media: mediaStore, Now: func() time.Time { return fixedNow }}), tok
			},
			wantCode: connect.CodeUnavailable,
		},
		{
			name: "crypto-shredded encrypted rows fail closed with CodeUnavailable",
			setup: func(t *testing.T) (*me.Service, string) {
				uid := seedUser(t, pool, "Encrypted Reader")
				err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
					ukey, err := envCipher.WriteKeyTx(t.Context(), tx, uid)
					if err != nil {
						return err
					}
					encName, err := ukey.EncryptString(envelope.FieldAAD(uid, "users", uid.String(), "display_name"), "Secret")
					if err != nil {
						return err
					}
					if _, err := tx.Exec(t.Context(), "UPDATE users SET display_name = $2 WHERE id = $1", uid.String(), encName); err != nil {
						return err
					}
					return envCipher.DeleteUserKeyTx(t.Context(), tx, uid)
				})
				if err != nil {
					t.Fatalf("seed shredded user: %v", err)
				}
				envCipher.Evict(uid)
				tok, err := signer.Issue(uid)
				if err != nil {
					t.Fatalf("Issue token: %v", err)
				}
				return me.NewService(&me.ServiceConfig{Pool: pool, Media: newFakeMediaStore(), EnvelopeCipher: envCipher, Now: func() time.Time { return fixedNow }}), tok
			},
			wantCode: connect.CodeUnavailable,
		},
	}

	for _, tc := range errorCases {
		t.Run(tc.name, func(t *testing.T) {
			meSvc, tok := tc.setup(t)
			srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
				me.RegisterConnectRoutes(mux, meSvc, signer)
			}))
			srv.Config.Protocols = server.NewProtocols()
			srv.Start()
			t.Cleanup(srv.Close)

			meClient := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), srv.URL, connect.WithGRPC())
			req := connect.NewRequest(&reflectionreadv1.ExportMyDataRequest{})
			if tok != "" {
				req.Header().Set("Authorization", "Bearer "+tok)
			}
			_, err := meClient.ExportMyData(t.Context(), req)
			if got := connect.CodeOf(err); got != tc.wantCode {
				t.Fatalf("code = %v (err=%v), want %v", got, err, tc.wantCode)
			}
		})
	}
}
