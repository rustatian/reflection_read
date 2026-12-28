package me_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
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
		Transport: &http.Transport{Protocols: protocols},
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

type fakeMediaStore struct {
	mu              sync.Mutex
	deletedPrefixes []string
	deleteErr       error
}

func (f *fakeMediaStore) DeletePrefix(_ context.Context, prefix string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.deleteErr != nil {
		return f.deleteErr
	}
	f.deletedPrefixes = append(f.deletedPrefixes, prefix)
	return nil
}

type fakeAppleRevoker struct {
	mu      sync.Mutex
	revoked []string
	err     error
}

func (f *fakeAppleRevoker) RevokeRefreshToken(_ context.Context, refreshToken string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	f.revoked = append(f.revoked, refreshToken)
	return nil
}

type fakeBillingDeleter struct {
	mu      sync.Mutex
	deleted []string
	err     error
}

func (f *fakeBillingDeleter) DeleteCustomer(_ context.Context, appUserID string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	f.deleted = append(f.deleted, appUserID)
	return nil
}

type stubAIProvider struct{}

func (stubAIProvider) TranscribeAudio(context.Context, *ai.TranscribeInput) (*ai.TranscribeResult, error) {
	return &ai.TranscribeResult{Transcript: "Transcript"}, nil
}

func (stubAIProvider) GenerateReflection(context.Context, *ai.ReflectInput) (*ai.ReflectResult, error) {
	return &ai.ReflectResult{SummaryShort: "Summary"}, nil
}

func (stubAIProvider) GenerateInsight(context.Context, *ai.InsightInput) (*ai.InsightResult, error) {
	return &ai.InsightResult{KeyInsight: "Insight"}, nil
}

func (stubAIProvider) SuggestBookSkills(context.Context, *ai.SkillsInput) (*ai.SkillsResult, error) {
	return &ai.SkillsResult{Skills: []string{"Systems"}}, nil
}

func (stubAIProvider) SummarizeNote(context.Context, *ai.SummarizeNoteInput) (*ai.SummarizeNoteResult, error) {
	return &ai.SummarizeNoteResult{Summary: "Summary"}, nil
}

func (stubAIProvider) AskBookNotes(context.Context, *ai.AskBookNotesInput) (*ai.AskBookNotesResult, error) {
	return &ai.AskBookNotesResult{Answer: "Grounded answer"}, nil
}

func (stubAIProvider) GenerateReflectQuestion(context.Context, *ai.ReflectQuestionInput) (*ai.ReflectQuestionResult, error) {
	return &ai.ReflectQuestionResult{Question: "What stood out to you?"}, nil
}

func (stubAIProvider) SuggestActionOptions(context.Context, *ai.ActionOptionsInput) (*ai.ActionOptionsResult, error) {
	return &ai.ActionOptionsResult{Options: []string{"Try one small experiment."}}, nil
}

func TestMeGetConsentLifecycleAndAIGating(t *testing.T) {
	pool := openAppPool(t)
	now := time.Date(2026, 12, 5, 14, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", time.Hour, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	meSvc := me.NewService(&me.ServiceConfig{
		Pool:  pool,
		Media: new(fakeMediaStore),
		Now:   func() time.Time { return now },
	})
	aiSvc := ai.NewService(&ai.ServiceConfig{
		Pool:     pool,
		Provider: stubAIProvider{},
		Now:      func() time.Time { return now },
	})

	ts := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
		ai.RegisterConnectRoutes(mux, aiSvc, signer, meSvc, nil)
	}))
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	h2c := newH2CClient()
	meCli := reflectionreadv1connect.NewMeServiceClient(h2c, ts.URL, connect.WithGRPC())
	aiCli := reflectionreadv1connect.NewAiServiceClient(h2c, ts.URL, connect.WithGRPC())

	uid := uuid.NewV7()
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(), "INSERT INTO users (id) VALUES ($1)", uid.String()); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(), "INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'free', 'active')", uid.String())
		return err
	}); err != nil {
		t.Fatalf("seed user: %v", err)
	}
	t.Cleanup(func() {
		cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanCtx, pool, uid, func(tx pgx.Tx) error {
			_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", uid.String())
			return nil
		})
	})

	tok, err := signer.Issue(uid)
	if err != nil {
		t.Fatalf("Issue token: %v", err)
	}
	withAuth := func(req connect.AnyRequest) {
		req.Header().Set("Authorization", "Bearer "+tok)
	}

	// 1. GetMe returns non-content account metadata without AI consent initially.
	getReq := connect.NewRequest(&reflectionreadv1.GetMeRequest{})
	withAuth(getReq)
	getResp, err := meCli.GetMe(t.Context(), getReq)
	if err != nil {
		t.Fatalf("GetMe: %v", err)
	}
	if getResp.Msg.GetProfile().GetId() != uid.String() || getResp.Msg.GetProfile().GetAiConsentAt() != nil {
		t.Fatalf("unexpected initial profile: %+v", getResp.Msg.GetProfile())
	}

	if !slices.Contains(me.AIProcedures(), reflectionreadv1connect.AiServiceSummarizeNoteProcedure) {
		t.Fatalf("AIProcedures() missing %s", reflectionreadv1connect.AiServiceSummarizeNoteProcedure)
	}
	if !slices.Contains(me.AIProcedures(), reflectionreadv1connect.AiServiceAskBookNotesProcedure) {
		t.Fatalf("AIProcedures() missing %s", reflectionreadv1connect.AiServiceAskBookNotesProcedure)
	}
	if !slices.Contains(me.AIProcedures(), reflectionreadv1connect.AiServiceGenerateReflectQuestionProcedure) {
		t.Fatalf("AIProcedures() missing %s", reflectionreadv1connect.AiServiceGenerateReflectQuestionProcedure)
	}
	if !slices.Contains(me.AIProcedures(), reflectionreadv1connect.AiServiceSuggestActionOptionsProcedure) {
		t.Fatalf("AIProcedures() missing %s", reflectionreadv1connect.AiServiceSuggestActionOptionsProcedure)
	}

	// 2. Without AI consent, AiService RPC fails with CodeFailedPrecondition.
	sReq := connect.NewRequest(&reflectionreadv1.SuggestBookSkillsRequest{Title: "DDIA", Author: "Martin Kleppmann"})
	withAuth(sReq)
	if _, err := aiCli.SuggestBookSkills(t.Context(), sReq); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("unconsented SuggestBookSkills code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}
	sumReq := connect.NewRequest(&reflectionreadv1.SummarizeNoteRequest{Content: "Boundaries protect energy."})
	withAuth(sumReq)
	if _, err := aiCli.SummarizeNote(t.Context(), sumReq); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("unconsented SummarizeNote code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}
	askReq := connect.NewRequest(&reflectionreadv1.AskBookNotesRequest{
		BookTitle: "Give and Take",
		Question:  "What did I note about boundaries?",
		Notes:     []*reflectionreadv1.AskBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Boundaries protect energy."}},
	})
	withAuth(askReq)
	if _, err := aiCli.AskBookNotes(t.Context(), askReq); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("unconsented AskBookNotes code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}
	reflectQReq := connect.NewRequest(&reflectionreadv1.GenerateReflectQuestionRequest{
		BookTitle: "Give and Take",
		Notes:     []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Boundaries protect energy."}},
	})
	withAuth(reflectQReq)
	if _, err := aiCli.GenerateReflectQuestion(t.Context(), reflectQReq); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("unconsented GenerateReflectQuestion code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}
	actionOptReq := connect.NewRequest(&reflectionreadv1.SuggestActionOptionsRequest{
		BookTitle: "Give and Take",
		Notes:     []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Boundaries protect energy."}},
	})
	withAuth(actionOptReq)
	if _, err := aiCli.SuggestActionOptions(t.Context(), actionOptReq); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("unconsented SuggestActionOptions code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}

	// 3. RecordAiConsent rejects blank and outdated consent versions and succeeds with the active version (idempotent on retry).
	badConsent := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "   "})
	withAuth(badConsent)
	if _, err := meCli.RecordAiConsent(t.Context(), badConsent); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("blank consent_version code = %v, want CodeInvalidArgument", connect.CodeOf(err))
	}

	outdatedConsent := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "2026-12-v1"})
	withAuth(outdatedConsent)
	if _, err := meCli.RecordAiConsent(t.Context(), outdatedConsent); connect.CodeOf(err) != connect.CodeInvalidArgument {
		t.Fatalf("outdated consent_version code = %v, want CodeInvalidArgument", connect.CodeOf(err))
	}

	// Simulate an existing user who previously granted the superseded EU-only 2026-12-v1 consent.
	if err := db.WithTenantWriteTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(t.Context(),
			"UPDATE users SET ai_consent_at = now(), ai_consent_version = '2026-12-v1' WHERE id = $1",
			uid.String(),
		)
		return execErr
	}); err != nil {
		t.Fatalf("seed outdated consent row: %v", err)
	}
	staleMeReq := connect.NewRequest(&reflectionreadv1.GetMeRequest{})
	withAuth(staleMeReq)
	staleMeResp, err := meCli.GetMe(t.Context(), staleMeReq)
	if err != nil || staleMeResp.Msg.GetProfile().GetAiConsentAt() != nil {
		t.Fatalf("GetMe with outdated consent = (resp=%+v, err=%v), want nil ai_consent_at", staleMeResp, err)
	}
	staleAIReq := connect.NewRequest(&reflectionreadv1.SuggestBookSkillsRequest{Title: "DDIA", Author: "Martin Kleppmann"})
	withAuth(staleAIReq)
	if _, err := aiCli.SuggestBookSkills(t.Context(), staleAIReq); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("outdated consent SuggestBookSkills code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}

	grantReq := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: auth.ActiveAIConsentVersion})
	withAuth(grantReq)
	grantResp, err := meCli.RecordAiConsent(t.Context(), grantReq)
	if err != nil || grantResp.Msg.GetProfile().GetAiConsentAt() == nil {
		t.Fatalf("RecordAiConsent failed: resp=%+v err=%v", grantResp, err)
	}
	// Idempotent retry must not duplicate user_consent_events row.
	grantRetry := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: auth.ActiveAIConsentVersion})
	withAuth(grantRetry)
	if _, err := meCli.RecordAiConsent(t.Context(), grantRetry); err != nil {
		t.Fatalf("RecordAiConsent retry: %v", err)
	}

	// 4. With AI consent recorded, AiService succeeds cleanly.
	sReq2 := connect.NewRequest(&reflectionreadv1.SuggestBookSkillsRequest{Title: "DDIA", Author: "Martin Kleppmann"})
	withAuth(sReq2)
	if _, err := aiCli.SuggestBookSkills(t.Context(), sReq2); err != nil {
		t.Fatalf("consented SuggestBookSkills: %v", err)
	}

	// 5. RevokeAiConsent clears ai_consent_at, logs audit event, and immediately blocks AiService again.
	revReq := connect.NewRequest(&reflectionreadv1.RevokeAiConsentRequest{})
	withAuth(revReq)
	revResp, err := meCli.RevokeAiConsent(t.Context(), revReq)
	if err != nil || revResp.Msg.GetProfile().GetAiConsentAt() != nil {
		t.Fatalf("RevokeAiConsent failed: resp=%+v err=%v", revResp, err)
	}
	sReq3 := connect.NewRequest(&reflectionreadv1.SuggestBookSkillsRequest{Title: "DDIA", Author: "Martin Kleppmann"})
	withAuth(sReq3)
	if _, err := aiCli.SuggestBookSkills(t.Context(), sReq3); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("post-revoke SuggestBookSkills code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}
	sumReq2 := connect.NewRequest(&reflectionreadv1.SummarizeNoteRequest{Content: "Boundaries protect energy."})
	withAuth(sumReq2)
	if _, err := aiCli.SummarizeNote(t.Context(), sumReq2); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("post-revoke SummarizeNote code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}
	reflectQReq2 := connect.NewRequest(&reflectionreadv1.GenerateReflectQuestionRequest{
		BookTitle: "Give and Take",
		Notes:     []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Boundaries protect energy."}},
	})
	withAuth(reflectQReq2)
	if _, err := aiCli.GenerateReflectQuestion(t.Context(), reflectQReq2); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("post-revoke GenerateReflectQuestion code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}
	actionOptReq2 := connect.NewRequest(&reflectionreadv1.SuggestActionOptionsRequest{
		BookTitle: "Give and Take",
		Notes:     []*reflectionreadv1.StatelessBookNote{{Id: "note-1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: "Boundaries protect energy."}},
	})
	withAuth(actionOptReq2)
	if _, err := aiCli.SuggestActionOptions(t.Context(), actionOptReq2); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("post-revoke SuggestActionOptions code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}

	var actions []string
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		rows, err := tx.Query(t.Context(), "SELECT action FROM user_consent_events ORDER BY created_at ASC, id ASC")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var action string
			if err := rows.Scan(&action); err != nil {
				return err
			}
			actions = append(actions, action)
		}
		return rows.Err()
	}); err != nil {
		t.Fatalf("query user_consent_events: %v", err)
	}
	if !slices.Equal(actions, []string{"granted", "revoked"}) {
		t.Fatalf("consent audit actions = %v, want [granted revoked]", actions)
	}
}

func TestDeleteMeRevokesTokensPurgesGCSAndCascadesE2EETables(t *testing.T) {
	pool := openAppPool(t)
	now := time.Date(2026, 12, 5, 15, 0, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", time.Hour, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	tokCipher, err := auth.NewTokenCipher(bytes.Repeat([]byte{0x5A}, 32))
	if err != nil {
		t.Fatalf("NewTokenCipher: %v", err)
	}

	mediaStore := new(fakeMediaStore)
	appleRevoker := new(fakeAppleRevoker)
	billingDeleter := new(fakeBillingDeleter)
	meSvc := me.NewService(&me.ServiceConfig{
		Pool:           pool,
		Media:          mediaStore,
		AppleRevoker:   appleRevoker,
		BillingDeleter: billingDeleter,
		TokenCipher:    tokCipher,
		Now:            func() time.Time { return now },
	})

	ts := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		me.RegisterConnectRoutes(mux, meSvc, signer)
	}))
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	meCli := reflectionreadv1connect.NewMeServiceClient(newH2CClient(), ts.URL, connect.WithGRPC())

	uid := uuid.NewV7()
	encAppleTok, err := tokCipher.Encrypt("apple-refresh-secret-123")
	if err != nil {
		t.Fatalf("encrypt apple refresh token: %v", err)
	}
	blobID := uuid.NewV7()
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		stmts := []struct {
			sql  string
			args []any
		}{
			{"INSERT INTO users (id, ai_consent_at, ai_consent_version) VALUES ($1, $2, $3)", []any{uid.String(), now, auth.ActiveAIConsentVersion}},
			{"INSERT INTO user_identities (id, user_id, provider, provider_sub, encrypted_apple_refresh_token) VALUES ($1, $2, 'apple', $3, $4)", []any{uuid.NewV7().String(), uid.String(), "sub-" + uid.String(), encAppleTok}},
			{"INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, $5)", []any{uuid.NewV7().String(), uid.String(), uuid.NewV7().String(), []byte("hash-" + uid.String()), now.Add(time.Hour)}},
			{"INSERT INTO user_vaults (user_id, vault_version, kdf_id, recovery_salt, wrapped_master_key, recovery_key_version) VALUES ($1, 1, 'hkdf-sha256-v1', $2, $3, 1)", []any{uid.String(), bytes.Repeat([]byte{0x11}, 32), bytes.Repeat([]byte{0x22}, 61)}},
			{"INSERT INTO encrypted_records (user_id, record_id, version, ciphertext) VALUES ($1, $2, 1, $3)", []any{uid.String(), uuid.NewV7().String(), bytes.Repeat([]byte{0x33}, 80)}},
			{"INSERT INTO encrypted_blobs (user_id, blob_id, object_key, size_bytes, status) VALUES ($1, $2, $3, 256, 'ready')", []any{uid.String(), blobID.String(), "users/" + uid.String() + "/blobs/" + blobID.String() + ".enc"}},
			{"INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'pro', 'active')", []any{uid.String()}},
			{"INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model) VALUES ($1, $2, $3, 'reflect', 'gemini-helium')", []any{uuid.NewV7().String(), uid.String(), "k-" + uid.String()}},
			{"INSERT INTO usage_reservations (id, user_id, operation, expires_at) VALUES ($1, $2, 'reflect', $3)", []any{uuid.NewV7().String(), uid.String(), now.Add(time.Minute)}},
			{"INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version) VALUES ($1, $2, 'ai_processing', 'granted', $3)", []any{uuid.NewV7().String(), uid.String(), auth.ActiveAIConsentVersion}},
		}
		for _, s := range stmts {
			if _, err := tx.Exec(t.Context(), s.sql, s.args...); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatalf("seed full user state: %v", err)
	}

	tok, err := signer.Issue(uid)
	if err != nil {
		t.Fatalf("Issue token: %v", err)
	}

	// Failure in GCS prefix deletion aborts hard delete cleanly (user still exists, sessions already revoked).
	mediaStore.deleteErr = errors.New("gcs unavailable")
	delReqFail := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
	delReqFail.Header().Set("Authorization", "Bearer "+tok)
	if _, err := meCli.DeleteMe(t.Context(), delReqFail); connect.CodeOf(err) != connect.CodeUnavailable {
		t.Fatalf("DeleteMe on GCS error code = %v, want CodeUnavailable", connect.CodeOf(err))
	}
	mediaStore.deleteErr = nil

	// Retry DeleteMe succeeds completely.
	delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
	delReq.Header().Set("Authorization", "Bearer "+tok)
	if _, err := meCli.DeleteMe(t.Context(), delReq); err != nil {
		t.Fatalf("DeleteMe retry: %v", err)
	}

	if !slices.Contains(appleRevoker.revoked, "apple-refresh-secret-123") {
		t.Fatalf("apple revoked tokens = %v, want apple-refresh-secret-123", appleRevoker.revoked)
	}
	if !slices.Contains(billingDeleter.deleted, uid.String()) {
		t.Fatalf("billing deleted users = %v, want %s", billingDeleter.deleted, uid.String())
	}
	wantPrefix := "users/" + uid.String() + "/"
	if !slices.Contains(mediaStore.deletedPrefixes, wantPrefix) {
		t.Fatalf("deleted media prefixes = %v, want %q", mediaStore.deletedPrefixes, wantPrefix)
	}

	// Verify all tenant tables are empty for uid.
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		for _, tbl := range []string{
			"users",
			"user_identities",
			"user_sessions",
			"user_vaults",
			"encrypted_records",
			"encrypted_blobs",
			"entitlements",
			"usage_ledger",
			"usage_reservations",
			"user_consent_events",
		} {
			var n int
			if err := tx.QueryRow(t.Context(), "SELECT count(*) FROM "+tbl).Scan(&n); err != nil {
				return err
			}
			if n != 0 {
				t.Fatalf("%s count = %d after DeleteMe, want 0", tbl, n)
			}
		}
		return nil
	}); err != nil {
		t.Fatalf("verify post-delete tables: %v", err)
	}

	// Idempotent repeat call after deletion succeeds without error.
	delAgain := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
	delAgain.Header().Set("Authorization", "Bearer "+tok)
	if _, err := meCli.DeleteMe(t.Context(), delAgain); err != nil {
		t.Fatalf("idempotent DeleteMe repeat failed: %v", err)
	}
}
