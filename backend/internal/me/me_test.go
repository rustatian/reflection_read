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

	t.Run("revokes Apple token with valid ES256 client_secret, deletes GCS prefix, and cascades all 16 tenant tables", func(t *testing.T) {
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
