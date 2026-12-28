package deltas_test

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json/v2"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/ai"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/me"
	"github.com/rustatian/reflection_read/backend/internal/media"
	"github.com/rustatian/reflection_read/backend/internal/server"
	"github.com/rustatian/reflection_read/backend/internal/vault"
)

type syncLogBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncLogBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncLogBuffer) Bytes() []byte {
	b.mu.Lock()
	defer b.mu.Unlock()
	return bytes.Clone(b.buf.Bytes())
}

type storedBlobObject struct {
	data        []byte
	contentType string
}

type opacityMediaStore struct {
	mu        sync.Mutex
	objects   map[string]storedBlobObject
	deleteErr error
}

func newOpacityMediaStore() *opacityMediaStore {
	return &opacityMediaStore{objects: make(map[string]storedBlobObject)}
}

func (s *opacityMediaStore) upload(objectKey, contentType string, data []byte) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.objects[objectKey] = storedBlobObject{
		data:        bytes.Clone(data),
		contentType: contentType,
	}
}

func (s *opacityMediaStore) get(objectKey string) (storedBlobObject, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	obj, ok := s.objects[objectKey]
	return obj, ok
}

func (s *opacityMediaStore) countWithPrefix(prefix string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	count := 0
	for key := range s.objects {
		if strings.HasPrefix(key, prefix) {
			count++
		}
	}
	return count
}

func (s *opacityMediaStore) SignPutURL(_ context.Context, objectKey, contentType string, maxBytes int64, _ time.Time) (string, map[string]string, error) {
	return "https://storage.googleapis.com/reflection-read-user-media/" + objectKey + "?sig=put", map[string]string{
		"Content-Type":                contentType,
		"x-goog-content-length-range": fmt.Sprintf("1,%d", maxBytes),
	}, nil
}

func (s *opacityMediaStore) SignGetURL(_ context.Context, objectKey string, expiresAt time.Time) (string, error) {
	return fmt.Sprintf("https://storage.googleapis.com/reflection-read-user-media/%s?sig=get&exp=%d", objectKey, expiresAt.Unix()), nil
}

func (s *opacityMediaStore) ObjectSize(_ context.Context, objectKey string) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	obj, ok := s.objects[objectKey]
	if !ok {
		return 0, media.ErrObjectNotFound
	}
	return int64(len(obj.data)), nil
}

func (s *opacityMediaStore) DeleteObject(_ context.Context, objectKey string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.objects, objectKey)
	return nil
}

func (s *opacityMediaStore) DeletePrefix(_ context.Context, prefix string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.deleteErr != nil {
		return s.deleteErr
	}
	for key := range s.objects {
		if strings.HasPrefix(key, prefix) {
			delete(s.objects, key)
		}
	}
	return nil
}

type opacityAppleRevoker struct {
	mu      sync.Mutex
	revoked []string
	err     error
}

func (r *opacityAppleRevoker) RevokeRefreshToken(_ context.Context, token string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.err != nil {
		return r.err
	}
	r.revoked = append(r.revoked, token)
	return nil
}

type opacityBillingDeleter struct {
	mu      sync.Mutex
	deleted []string
	err     error
}

func (d *opacityBillingDeleter) DeleteCustomer(_ context.Context, appUserID string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.err != nil {
		return d.err
	}
	d.deleted = append(d.deleted, appUserID)
	return nil
}

type opacityAIProvider struct {
	transcript string
	reflection ai.ReflectResult
}

func (p opacityAIProvider) TranscribeAudio(_ context.Context, _ *ai.TranscribeInput) (*ai.TranscribeResult, error) {
	return &ai.TranscribeResult{
		Transcript: p.transcript,
		Usage:      ai.Usage{Model: ai.DefaultAIModel, InputTokens: 120, OutputTokens: 32, CostMicros: 45},
	}, nil
}

func (p opacityAIProvider) GenerateReflection(_ context.Context, _ *ai.ReflectInput) (*ai.ReflectResult, error) {
	out := p.reflection
	out.Usage = ai.Usage{Model: ai.DefaultAIModel, InputTokens: 300, OutputTokens: 140, CostMicros: 120}
	return &out, nil
}

func (p opacityAIProvider) GenerateInsight(_ context.Context, _ *ai.InsightInput) (*ai.InsightResult, error) {
	return &ai.InsightResult{
		KeyInsight: p.reflection.SummaryShort,
		Usage:      ai.Usage{Model: ai.DefaultAIModel, InputTokens: 90, OutputTokens: 24, CostMicros: 30},
	}, nil
}

func (p opacityAIProvider) SuggestBookSkills(_ context.Context, _ *ai.SkillsInput) (*ai.SkillsResult, error) {
	return &ai.SkillsResult{
		Skills: []string{"Systems"},
		Usage:  ai.Usage{Model: ai.DefaultAIModel, InputTokens: 40, OutputTokens: 10, CostMicros: 12},
	}, nil
}

func (p opacityAIProvider) SummarizeNote(_ context.Context, _ *ai.SummarizeNoteInput) (*ai.SummarizeNoteResult, error) {
	return &ai.SummarizeNoteResult{
		Summary: p.reflection.SummaryShort,
		Usage:   ai.Usage{Model: ai.DefaultAIModel, InputTokens: 50, OutputTokens: 12, CostMicros: 10},
	}, nil
}

func (p opacityAIProvider) AskBookNotes(_ context.Context, _ *ai.AskBookNotesInput) (*ai.AskBookNotesResult, error) {
	return &ai.AskBookNotesResult{
		Answer:         p.reflection.WhatStayed,
		DirectQuotes:   []ai.AskBookNotesQuote{{NoteID: "n1", Quote: p.transcript}},
		RelatedNoteIDs: []string{"n1"},
		Usage:          ai.Usage{Model: ai.DefaultAIModel, InputTokens: 110, OutputTokens: 35, CostMicros: 42},
	}, nil
}

func (p opacityAIProvider) GenerateReflectQuestion(_ context.Context, _ *ai.ReflectQuestionInput) (*ai.ReflectQuestionResult, error) {
	return &ai.ReflectQuestionResult{
		Question:       p.reflection.WhatStayed,
		RelatedNoteIDs: []string{"n1"},
		Usage:          ai.Usage{Model: ai.DefaultAIModel, InputTokens: 95, OutputTokens: 28, CostMicros: 36},
	}, nil
}

func (p opacityAIProvider) SuggestActionOptions(_ context.Context, _ *ai.ActionOptionsInput) (*ai.ActionOptionsResult, error) {
	return &ai.ActionOptionsResult{
		Options: []string{p.reflection.WhatStayed},
		Usage:   ai.Usage{Model: ai.DefaultAIModel, InputTokens: 105, OutputTokens: 30, CostMicros: 40},
	}, nil
}

func TestZeroKnowledgeE2EEOpacityAndFailClosedDeleteMe(t *testing.T) {
	pool := openAppPool(t)
	now := time.Date(2026, 12, 5, 19, 30, 0, 0, time.UTC)

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", time.Hour, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	tokenCipher, err := auth.NewTokenCipher(bytes.Repeat([]byte{0x4D}, 32))
	if err != nil {
		t.Fatalf("NewTokenCipher: %v", err)
	}

	logBuf := new(syncLogBuffer)
	logger := slog.New(slog.NewJSONHandler(logBuf, &slog.HandlerOptions{Level: slog.LevelDebug}))

	const (
		sentinelBookTitle  = "SecretBookTitle_9f2a"
		sentinelAuthor     = "SecretAuthor_7c4b"
		sentinelPolishNote = "Tajna notatka po polsku 8b1d"
		sentinelTranscript = "ConfidentialTranscript_4e9f"
		sentinelProfile    = "ValeryPrivateName_3a6c"
		sentinelReflection = "PrivateAhaMoment_6d0e"
		sentinelAudioText  = "SecretVoiceBytes_5a8e"
	)

	mediaStore := newOpacityMediaStore()
	appleRevoker := new(opacityAppleRevoker)
	billingDeleter := new(opacityBillingDeleter)

	vaultSvc := vault.NewService(&vault.ServiceConfig{
		Pool:   pool,
		Now:    func() time.Time { return now },
		Logger: logger,
	})
	syncSvc := deltas.NewService(&deltas.ServiceConfig{
		Pool:   pool,
		Media:  mediaStore,
		Now:    func() time.Time { return now },
		Logger: logger,
	})
	meSvc := me.NewService(&me.ServiceConfig{
		Pool:           pool,
		Media:          mediaStore,
		AppleRevoker:   appleRevoker,
		BillingDeleter: billingDeleter,
		TokenCipher:    tokenCipher,
		Now:            func() time.Time { return now },
		Logger:         logger,
	})
	aiSvc := ai.NewService(&ai.ServiceConfig{
		Pool: pool,
		Provider: opacityAIProvider{
			transcript: sentinelTranscript,
			reflection: ai.ReflectResult{
				WhatStayed:          sentinelReflection,
				WhereStuck:          "Distractions",
				AhaMoments:          sentinelReflection,
				PersonalConnections: sentinelProfile,
				SuggestedActions:    []string{"Practice quiet focus"},
				SummaryShort:        sentinelReflection,
			},
		},
		Now:    func() time.Time { return now },
		Logger: logger,
	})

	ts := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		vault.RegisterConnectRoutes(mux, vaultSvc, signer)
		deltas.RegisterConnectRoutes(mux, syncSvc, signer)
		me.RegisterConnectRoutes(mux, meSvc, signer)
		ai.RegisterConnectRoutes(mux, aiSvc, signer, meSvc, logger)
	}))
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)

	h2c := newH2CClient()
	vaultCli := reflectionreadv1connect.NewVaultServiceClient(h2c, ts.URL, connect.WithGRPC())
	syncCli := reflectionreadv1connect.NewSyncServiceClient(h2c, ts.URL, connect.WithGRPC())
	meCli := reflectionreadv1connect.NewMeServiceClient(h2c, ts.URL, connect.WithGRPC())
	aiCli := reflectionreadv1connect.NewAiServiceClient(h2c, ts.URL, connect.WithGRPC())

	uid := uuid.NewV7()
	encAppleRefresh, err := tokenCipher.Encrypt("apple-refresh-opacity-test")
	if err != nil {
		t.Fatalf("encrypt apple refresh token: %v", err)
	}
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		stmts := []struct {
			sql  string
			args []any
		}{
			{"INSERT INTO users (id, ai_consent_at, ai_consent_version) VALUES ($1, $2, $3)", []any{uid.String(), now, auth.ActiveAIConsentVersion}},
			{"INSERT INTO user_identities (id, user_id, provider, provider_sub, encrypted_apple_refresh_token) VALUES ($1, $2, 'apple', $3, $4)", []any{uuid.NewV7().String(), uid.String(), "apple-sub-" + uid.String(), encAppleRefresh}},
			{"INSERT INTO user_sessions (id, user_id, family_id, refresh_token_hash, expires_at) VALUES ($1, $2, $3, $4, $5)", []any{uuid.NewV7().String(), uid.String(), uuid.NewV7().String(), []byte("session-hash-" + uid.String()), now.Add(time.Hour)}},
			{"INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'pro', 'active')", []any{uid.String()}},
			{"INSERT INTO iap_events (event_id, user_id, event_type, event_timestamp, payload) VALUES ($1, $2, 'INITIAL_PURCHASE', $3, '{}'::jsonb)", []any{"evt-opacity-" + uid.String(), uid.String(), now}},
			{"INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version) VALUES ($1, $2, 'ai_processing', 'granted', $3)", []any{uuid.NewV7().String(), uid.String(), auth.ActiveAIConsentVersion}},
		}
		for _, stmt := range stmts {
			if _, err := tx.Exec(t.Context(), stmt.sql, stmt.args...); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatalf("seed user state: %v", err)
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
		t.Fatalf("sign token: %v", err)
	}
	withAuth := func(req connect.AnyRequest) {
		req.Header().Set("Authorization", "Bearer "+tok)
	}

	// 1. Client creates 256-bit master key and Recovery Key, wraps master key, and calls CreateVault.
	masterKey := randomTestBytes(t, 32)
	recoveryKey := randomTestBytes(t, 32)
	recoverySalt := randomTestBytes(t, 32)
	wrappedMK := wrapMasterKeyV1(t, recoveryKey, masterKey, recoverySalt, uid.String(), 1)

	createVaultReq := connect.NewRequest(&reflectionreadv1.CreateVaultRequest{
		VaultVersion:     1,
		KdfId:            vault.KDFIDHKDFSHA256V1,
		RecoverySalt:     recoverySalt,
		WrappedMasterKey: wrappedMK,
	})
	withAuth(createVaultReq)
	if _, err := vaultCli.CreateVault(t.Context(), createVaultReq); err != nil {
		t.Fatalf("CreateVault: %v", err)
	}

	// 2. Client encrypts realistic profile, book, Polish text note, and reflection records and pushes them.
	type plaintextRecord struct {
		recordID string
		payload  []byte
	}
	plainRecords := []plaintextRecord{
		{
			recordID: uid.String(),
			payload:  mustMarshalJSON(t, map[string]any{"entity_type": "profile", "display_name": sentinelProfile}),
		},
		{
			recordID: uuid.NewV7().String(),
			payload:  mustMarshalJSON(t, map[string]any{"entity_type": "book", "title": sentinelBookTitle, "author": sentinelAuthor}),
		},
		{
			recordID: uuid.NewV7().String(),
			payload:  mustMarshalJSON(t, map[string]any{"entity_type": "note", "content": sentinelPolishNote, "transcript": sentinelTranscript}),
		},
		{
			recordID: uuid.NewV7().String(),
			payload:  mustMarshalJSON(t, map[string]any{"entity_type": "reflection", "what_stayed": sentinelReflection}),
		},
	}

	pushItems := make([]*reflectionreadv1.PushRecordItem, 0, len(plainRecords))
	for _, rec := range plainRecords {
		ct := encryptRecordV1(t, masterKey, uid.String(), rec.recordID, 1, rec.payload)
		pushItems = append(pushItems, &reflectionreadv1.PushRecordItem{
			RecordId:        rec.recordID,
			ExpectedVersion: 0,
			Version:         1,
			Ciphertext:      ct,
		})
	}
	pushReq := connect.NewRequest(&reflectionreadv1.PushRecordsRequest{Records: pushItems})
	withAuth(pushReq)
	pushResp, err := syncCli.PushRecords(t.Context(), pushReq)
	if err != nil {
		t.Fatalf("PushRecords: %v", err)
	}
	if len(pushResp.Msg.GetCommitted()) != len(plainRecords) {
		t.Fatalf("committed = %d, want %d", len(pushResp.Msg.GetCommitted()), len(plainRecords))
	}

	// 3. Client encrypts a realistic .m4a audio buffer (with ISO BMFF ftypM4A header) into RRE1 format and uploads it.
	rawAudioM4A := append([]byte{0x00, 0x00, 0x00, 0x18, 'f', 't', 'y', 'p', 'M', '4', 'A', ' '}, []byte(sentinelAudioText)...)
	blobID := uuid.NewV7().String()
	encryptedBlob := encryptBlobV1(t, masterKey, uid.String(), blobID, rawAudioM4A)

	initBlobReq := connect.NewRequest(&reflectionreadv1.InitBlobUploadRequest{
		BlobId:    blobID,
		SizeBytes: int64(len(encryptedBlob)),
	})
	withAuth(initBlobReq)
	initBlobResp, err := syncCli.InitBlobUpload(t.Context(), initBlobReq)
	if err != nil {
		t.Fatalf("InitBlobUpload: %v", err)
	}
	objectKey := initBlobResp.Msg.GetUpload().GetObjectKey()
	contentType := initBlobResp.Msg.GetUpload().GetUploadHeaders()["Content-Type"]
	mediaStore.upload(objectKey, contentType, encryptedBlob)

	// 4. Call stateless AiService RPCs with sentinel payloads to verify zero persistence and zero log leakage.
	trReq := connect.NewRequest(&reflectionreadv1.TranscribeAudioRequest{
		AudioData:       rawAudioM4A,
		ContentType:     "audio/mp4",
		DurationSeconds: 12,
		BookTitle:       sentinelBookTitle,
		BookAuthor:      sentinelAuthor,
	})
	withAuth(trReq)
	if _, err := aiCli.TranscribeAudio(t.Context(), trReq); err != nil {
		t.Fatalf("TranscribeAudio: %v", err)
	}

	refReq := connect.NewRequest(&reflectionreadv1.GenerateReflectionRequest{
		Profile:    &reflectionreadv1.StatelessReaderProfile{DisplayName: sentinelProfile},
		BookTitle:  sentinelBookTitle,
		BookAuthor: sentinelAuthor,
		Notes:      []*reflectionreadv1.StatelessBookNote{{Id: "n1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: sentinelPolishNote}},
		ExistingThemes: []*reflectionreadv1.ExistingReflectionTheme{
			{Id: "t1", Title: sentinelBookTitle, Headline: sentinelReflection, Explanation: sentinelTranscript, SourceNoteIds: []string{"n1"}},
		},
		ReflectAnswers: []*reflectionreadv1.StatelessReflectAnswer{
			{Id: "a1", Question: sentinelBookTitle, Answer: sentinelPolishNote},
		},
	})
	withAuth(refReq)
	if _, err := aiCli.GenerateReflection(t.Context(), refReq); err != nil {
		t.Fatalf("GenerateReflection: %v", err)
	}

	insReq := connect.NewRequest(&reflectionreadv1.GenerateInsightRequest{
		Period:       reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR,
		RoleHeadline: sentinelProfile,
		RecentBooks:  []string{sentinelBookTitle},
		Reflections: []*reflectionreadv1.StatelessPriorReflection{
			{BookTitle: sentinelBookTitle, BookAuthor: sentinelAuthor, SummaryShort: sentinelReflection},
		},
	})
	withAuth(insReq)
	if _, err := aiCli.GenerateInsight(t.Context(), insReq); err != nil {
		t.Fatalf("GenerateInsight: %v", err)
	}

	skillsReq := connect.NewRequest(&reflectionreadv1.SuggestBookSkillsRequest{
		Title:  sentinelBookTitle,
		Author: sentinelAuthor,
	})
	withAuth(skillsReq)
	if _, err := aiCli.SuggestBookSkills(t.Context(), skillsReq); err != nil {
		t.Fatalf("SuggestBookSkills: %v", err)
	}

	sumReq := connect.NewRequest(&reflectionreadv1.SummarizeNoteRequest{
		Content:    sentinelPolishNote,
		BookTitle:  sentinelBookTitle,
		BookAuthor: sentinelAuthor,
	})
	withAuth(sumReq)
	if _, err := aiCli.SummarizeNote(t.Context(), sumReq); err != nil {
		t.Fatalf("SummarizeNote: %v", err)
	}

	askReq := connect.NewRequest(&reflectionreadv1.AskBookNotesRequest{
		BookTitle:  sentinelBookTitle,
		BookAuthor: sentinelAuthor,
		Question:   "Co zanotowałem o " + sentinelPolishNote + "?",
		Notes: []*reflectionreadv1.AskBookNote{
			{Id: "n1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: sentinelPolishNote},
			{Id: "n2", Kind: reflectionreadv1.NoteKind_NOTE_KIND_VOICE, Content: sentinelTranscript},
		},
	})
	withAuth(askReq)
	if _, err := aiCli.AskBookNotes(t.Context(), askReq); err != nil {
		t.Fatalf("AskBookNotes: %v", err)
	}

	rqReq := connect.NewRequest(&reflectionreadv1.GenerateReflectQuestionRequest{
		BookTitle:  sentinelBookTitle,
		BookAuthor: sentinelAuthor,
		Notes: []*reflectionreadv1.StatelessBookNote{
			{Id: "n1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: sentinelPolishNote},
		},
		PreviousQuestions: []string{sentinelReflection},
		PriorAnswers: []*reflectionreadv1.StatelessReflectAnswer{
			{Id: "a1", Question: sentinelBookTitle, Answer: sentinelPolishNote},
		},
	})
	withAuth(rqReq)
	if _, err := aiCli.GenerateReflectQuestion(t.Context(), rqReq); err != nil {
		t.Fatalf("GenerateReflectQuestion: %v", err)
	}

	aoReq := connect.NewRequest(&reflectionreadv1.SuggestActionOptionsRequest{
		Profile:    &reflectionreadv1.StatelessReaderProfile{DisplayName: sentinelProfile},
		BookTitle:  sentinelBookTitle,
		BookAuthor: sentinelAuthor,
		Notes: []*reflectionreadv1.StatelessBookNote{
			{Id: "n1", Kind: reflectionreadv1.NoteKind_NOTE_KIND_TEXT, Content: sentinelPolishNote},
		},
		ReflectAnswers: []*reflectionreadv1.StatelessReflectAnswer{
			{Id: "a1", Question: sentinelBookTitle, Answer: sentinelPolishNote},
		},
		ExistingActions: []string{sentinelTranscript},
	})
	withAuth(aoReq)
	if _, err := aiCli.SuggestActionOptions(t.Context(), aoReq); err != nil {
		t.Fatalf("SuggestActionOptions: %v", err)
	}

	// 5. Inspect raw PostgreSQL bytes, GCS object bytes, and server logs for zero plaintext or raw media leakage.
	forbidden := [][]byte{
		[]byte(sentinelBookTitle),
		[]byte(sentinelAuthor),
		[]byte(sentinelPolishNote),
		[]byte(sentinelTranscript),
		[]byte(sentinelProfile),
		[]byte(sentinelReflection),
		[]byte(sentinelAudioText),
		[]byte("ftypM4A"),
		masterKey,
		recoveryKey,
	}

	if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		var (
			kdfID        string
			storedSalt   []byte
			storedWrapMK []byte
		)
		if err := tx.QueryRow(t.Context(),
			"SELECT kdf_id, recovery_salt, wrapped_master_key FROM user_vaults WHERE user_id = $1",
			uid.String(),
		).Scan(&kdfID, &storedSalt, &storedWrapMK); err != nil {
			return fmt.Errorf("select user_vaults: %w", err)
		}
		assertNoForbiddenBytes(t, "user_vaults", bytes.Join([][]byte{[]byte(kdfID), storedSalt, storedWrapMK}, nil), forbidden)

		rows, err := tx.Query(t.Context(), "SELECT ciphertext FROM encrypted_records WHERE user_id = $1", uid.String())
		if err != nil {
			return fmt.Errorf("select encrypted_records: %w", err)
		}
		defer rows.Close()
		var recordCount int
		for rows.Next() {
			var ct []byte
			if err := rows.Scan(&ct); err != nil {
				return err
			}
			recordCount++
			assertNoForbiddenBytes(t, "encrypted_records.ciphertext", ct, forbidden)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		if recordCount != len(plainRecords) {
			t.Fatalf("encrypted_records row count = %d, want %d", recordCount, len(plainRecords))
		}

		blobRows, err := tx.Query(t.Context(), "SELECT object_key FROM encrypted_blobs WHERE user_id = $1", uid.String())
		if err != nil {
			return fmt.Errorf("select encrypted_blobs: %w", err)
		}
		defer blobRows.Close()
		var blobCount int
		for blobRows.Next() {
			var key string
			if err := blobRows.Scan(&key); err != nil {
				return err
			}
			blobCount++
			if !strings.HasSuffix(key, ".enc") {
				t.Fatalf("encrypted_blobs.object_key = %q, must end with .enc", key)
			}
			if strings.Contains(key, ".m4a") || strings.Contains(key, ".jpg") || strings.Contains(key, ".webp") {
				t.Fatalf("encrypted_blobs.object_key = %q must not expose media extensions", key)
			}
		}
		if err := blobRows.Err(); err != nil {
			return err
		}
		if blobCount != 1 {
			t.Fatalf("encrypted_blobs row count = %d, want 1", blobCount)
		}

		usageRows, err := tx.Query(t.Context(), "SELECT operation FROM usage_ledger WHERE user_id = $1 ORDER BY operation", uid.String())
		if err != nil {
			return fmt.Errorf("select usage_ledger operations: %w", err)
		}
		defer usageRows.Close()
		var gotOps []string
		for usageRows.Next() {
			var op string
			if err := usageRows.Scan(&op); err != nil {
				return err
			}
			gotOps = append(gotOps, op)
		}
		if err := usageRows.Err(); err != nil {
			return err
		}
		wantOps := []string{
			"ask_notes",
			"insight",
			"reflect",
			"reflect_question",
			"suggest_actions",
			"suggest_skills",
			"summarize_note",
			"transcribe",
		}
		if !slices.Equal(gotOps, wantOps) {
			t.Fatalf("usage_ledger operations = %v, want %v", gotOps, wantOps)
		}
		return nil
	}); err != nil {
		t.Fatalf("inspect postgres opacity: %v", err)
	}

	uploadedObj, ok := mediaStore.get(objectKey)
	if !ok {
		t.Fatalf("expected encrypted blob object at %q", objectKey)
	}
	if uploadedObj.contentType != "application/octet-stream" {
		t.Fatalf("uploaded blob content-type = %q, want application/octet-stream", uploadedObj.contentType)
	}
	if !bytes.HasPrefix(uploadedObj.data, []byte("RRE1")) {
		t.Fatalf("uploaded blob missing RRE1 magic header: %x", uploadedObj.data[:min(8, len(uploadedObj.data))])
	}
	assertNoForbiddenBytes(t, "gcs.blob", uploadedObj.data, forbidden)
	assertNoForbiddenBytes(t, "server.logs", logBuf.Bytes(), forbidden)

	// 6. Verify Recovery Key restore recovers master key, all records, and the original .m4a header byte-for-byte.
	getVaultReq := connect.NewRequest(&reflectionreadv1.GetVaultRequest{})
	withAuth(getVaultReq)
	gotVault, err := vaultCli.GetVault(t.Context(), getVaultReq)
	if err != nil {
		t.Fatalf("GetVault: %v", err)
	}
	restoredMK := unwrapMasterKeyV1(t, recoveryKey, gotVault.Msg.GetVault().GetRecoverySalt(), gotVault.Msg.GetVault().GetWrappedMasterKey(), uid.String(), gotVault.Msg.GetVault().GetVaultVersion())
	if !bytes.Equal(restoredMK, masterKey) {
		t.Fatal("restored master key mismatch")
	}

	pullReq := connect.NewRequest(&reflectionreadv1.PullRecordsRequest{Cursor: 0, Limit: 50})
	withAuth(pullReq)
	pullResp, err := syncCli.PullRecords(t.Context(), pullReq)
	if err != nil {
		t.Fatalf("PullRecords: %v", err)
	}
	if len(pullResp.Msg.GetRecords()) != len(plainRecords) {
		t.Fatalf("pulled records = %d, want %d", len(pullResp.Msg.GetRecords()), len(plainRecords))
	}
	expectedByID := make(map[string][]byte, len(plainRecords))
	for _, rec := range plainRecords {
		expectedByID[rec.recordID] = rec.payload
	}
	for _, rec := range pullResp.Msg.GetRecords() {
		decrypted := decryptRecordV1(t, restoredMK, uid.String(), rec.GetRecordId(), rec.GetVersion(), rec.GetCiphertext())
		if !bytes.Equal(decrypted, expectedByID[rec.GetRecordId()]) {
			t.Fatalf("decrypted record %s mismatch: got %s want %s", rec.GetRecordId(), decrypted, expectedByID[rec.GetRecordId()])
		}
	}
	dlReq := connect.NewRequest(&reflectionreadv1.GetBlobDownloadURLRequest{BlobId: blobID})
	withAuth(dlReq)
	dlResp, err := syncCli.GetBlobDownloadURL(t.Context(), dlReq)
	if err != nil {
		t.Fatalf("GetBlobDownloadURL: %v", err)
	}
	if !strings.Contains(dlResp.Msg.GetDownloadUrl(), objectKey) {
		t.Fatalf("GetBlobDownloadURL = %q, want object key %q", dlResp.Msg.GetDownloadUrl(), objectKey)
	}
	restoredAudio := decryptBlobV1(t, restoredMK, uid.String(), blobID, uploadedObj.data)
	if !bytes.Equal(restoredAudio, rawAudioM4A) {
		t.Fatal("restored .m4a audio bytes did not match original")
	}

	// 7. Verify fail-closed DeleteMe across Apple revocation, RevenueCat deletion, and GCS prefix purge.
	failCases := []struct {
		name  string
		setup func()
		reset func()
	}{
		{
			name:  "apple revocation error aborts delete",
			setup: func() { appleRevoker.err = errors.New("apple unavailable") },
			reset: func() { appleRevoker.err = nil },
		},
		{
			name:  "revenuecat customer deletion error aborts delete",
			setup: func() { billingDeleter.err = errors.New("revenuecat unavailable") },
			reset: func() { billingDeleter.err = nil },
		},
		{
			name:  "gcs prefix deletion error aborts delete",
			setup: func() { mediaStore.deleteErr = errors.New("gcs unavailable") },
			reset: func() { mediaStore.deleteErr = nil },
		},
	}

	for _, tc := range failCases {
		t.Run(tc.name, func(t *testing.T) {
			tc.setup()
			defer tc.reset()

			delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
			withAuth(delReq)
			if _, err := meCli.DeleteMe(t.Context(), delReq); connect.CodeOf(err) != connect.CodeUnavailable {
				t.Fatalf("DeleteMe code = %v, want CodeUnavailable", connect.CodeOf(err))
			}

			var userCount, activeSessionCount int
			if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
				if err := tx.QueryRow(t.Context(), "SELECT count(*) FROM users WHERE id = $1", uid.String()).Scan(&userCount); err != nil {
					return err
				}
				return tx.QueryRow(t.Context(), "SELECT count(*) FROM user_sessions WHERE user_id = $1 AND revoked_at IS NULL", uid.String()).Scan(&activeSessionCount)
			}); err != nil {
				t.Fatalf("verify fail-closed state: %v", err)
			}
			if userCount != 1 {
				t.Fatalf("users count = %d after failed DeleteMe, want 1", userCount)
			}
			if activeSessionCount != 0 {
				t.Fatalf("active sessions = %d after failed DeleteMe, want 0 (sessions must stay revoked)", activeSessionCount)
			}
		})
	}

	// Retry DeleteMe with all dependencies healthy and verify complete purge across GCS and all 11 tenant tables.
	delFinalReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
	withAuth(delFinalReq)
	if _, err := meCli.DeleteMe(t.Context(), delFinalReq); err != nil {
		t.Fatalf("DeleteMe final retry: %v", err)
	}

	if !slices.Contains(appleRevoker.revoked, "apple-refresh-opacity-test") {
		t.Fatalf("apple revoked tokens = %v, want apple-refresh-opacity-test", appleRevoker.revoked)
	}
	if !slices.Contains(billingDeleter.deleted, uid.String()) {
		t.Fatalf("billing deleted users = %v, want %s", billingDeleter.deleted, uid.String())
	}
	if remaining := mediaStore.countWithPrefix("users/" + uid.String() + "/"); remaining != 0 {
		t.Fatalf("remaining GCS objects under user prefix = %d, want 0", remaining)
	}
	assertNoForbiddenBytes(t, "server.logs.post_delete", logBuf.Bytes(), forbidden)

	tenantTables := []string{
		"users",
		"user_identities",
		"user_sessions",
		"user_vaults",
		"encrypted_records",
		"encrypted_blobs",
		"entitlements",
		"iap_events",
		"usage_ledger",
		"usage_reservations",
		"user_consent_events",
	}
	if err := db.WithTenantSnapshotTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		for _, tbl := range tenantTables {
			var count int
			if err := tx.QueryRow(t.Context(), "SELECT count(*) FROM "+tbl).Scan(&count); err != nil {
				return fmt.Errorf("count %s: %w", tbl, err)
			}
			if count != 0 {
				t.Fatalf("tenant table %s count = %d after DeleteMe, want 0", tbl, count)
			}
		}
		return nil
	}); err != nil {
		t.Fatalf("verify all 11 tenant tables wiped: %v", err)
	}
}

func assertNoForbiddenBytes(t *testing.T, source string, haystack []byte, forbidden [][]byte) {
	t.Helper()
	for _, needle := range forbidden {
		if bytes.Contains(haystack, needle) {
			t.Fatalf("%s leaked forbidden bytes %q", source, needle)
		}
	}
}

func randomTestBytes(t *testing.T, n int) []byte {
	t.Helper()
	out := make([]byte, n)
	if _, err := rand.Read(out); err != nil {
		t.Fatalf("rand.Read: %v", err)
	}
	return out
}

func mustMarshalJSON(t *testing.T, v any) []byte {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("json.Marshal: %v", err)
	}
	return data
}

func wrapMasterKeyV1(t *testing.T, recoveryKey, masterKey, salt []byte, userID string, vaultVersion uint32) []byte {
	t.Helper()
	wrapKey, err := hkdf.Key(sha256.New, recoveryKey, salt, "rr-v1:vault-wrap:"+strings.ToLower(userID), 32)
	if err != nil {
		t.Fatalf("hkdf vault wrap key: %v", err)
	}
	nonce := randomTestBytes(t, 12)
	aad := fmt.Appendf(nil, "rr-v1|vault|%s|%d", strings.ToLower(userID), vaultVersion)
	sealed := sealOpacityGCM(t, wrapKey, nonce, masterKey, aad)
	out := make([]byte, 0, 1+len(nonce)+len(sealed))
	out = append(out, 0x01)
	out = append(out, nonce...)
	return append(out, sealed...)
}

func unwrapMasterKeyV1(t *testing.T, recoveryKey, salt, wrapped []byte, userID string, vaultVersion uint32) []byte {
	t.Helper()
	if len(wrapped) != vault.WrappedMasterKeyV1Bytes || wrapped[0] != 0x01 {
		t.Fatalf("invalid wrapped master key envelope len=%d", len(wrapped))
	}
	wrapKey, err := hkdf.Key(sha256.New, recoveryKey, salt, "rr-v1:vault-wrap:"+strings.ToLower(userID), 32)
	if err != nil {
		t.Fatalf("hkdf vault unwrap key: %v", err)
	}
	aad := fmt.Appendf(nil, "rr-v1|vault|%s|%d", strings.ToLower(userID), vaultVersion)
	return openOpacityGCM(t, wrapKey, wrapped[1:13], wrapped[13:], aad)
}

func encryptRecordV1(t *testing.T, masterKey []byte, userID, recordID string, version uint64, plaintext []byte) []byte {
	t.Helper()
	salt := randomTestBytes(t, 32)
	nonce := randomTestBytes(t, 12)
	recKey, err := hkdf.Key(sha256.New, masterKey, salt, "rr-v1:rec:"+strings.ToLower(recordID), 32)
	if err != nil {
		t.Fatalf("hkdf record key: %v", err)
	}
	aad := fmt.Appendf(nil, "rr-v1|rec|%s|%s|", strings.ToLower(userID), strings.ToLower(recordID))
	aad = binary.BigEndian.AppendUint64(aad, version)
	sealed := sealOpacityGCM(t, recKey, nonce, plaintext, aad)
	out := make([]byte, 0, 1+len(salt)+len(nonce)+len(sealed))
	out = append(out, 0x01)
	out = append(out, salt...)
	out = append(out, nonce...)
	return append(out, sealed...)
}

func decryptRecordV1(t *testing.T, masterKey []byte, userID, recordID string, version uint64, envelope []byte) []byte {
	t.Helper()
	if len(envelope) < deltas.MinRecordCiphertextBytes || envelope[0] != 0x01 {
		t.Fatalf("invalid record envelope len=%d", len(envelope))
	}
	recKey, err := hkdf.Key(sha256.New, masterKey, envelope[1:33], "rr-v1:rec:"+strings.ToLower(recordID), 32)
	if err != nil {
		t.Fatalf("hkdf record decrypt key: %v", err)
	}
	aad := fmt.Appendf(nil, "rr-v1|rec|%s|%s|", strings.ToLower(userID), strings.ToLower(recordID))
	aad = binary.BigEndian.AppendUint64(aad, version)
	return openOpacityGCM(t, recKey, envelope[33:45], envelope[45:], aad)
}

func encryptBlobV1(t *testing.T, masterKey []byte, userID, blobID string, plaintext []byte) []byte {
	t.Helper()
	const chunkSize uint32 = 65536
	salt := randomTestBytes(t, 32)
	blobKey, err := hkdf.Key(sha256.New, masterKey, salt, "rr-v1:blob:"+strings.ToLower(blobID), 32)
	if err != nil {
		t.Fatalf("hkdf blob key: %v", err)
	}
	nonce := randomTestBytes(t, 12)
	aad := fmt.Appendf(nil, "rr-v1|blob|%s|%s|", strings.ToLower(userID), strings.ToLower(blobID))
	aad = binary.BigEndian.AppendUint32(aad, 0)
	aad = append(aad, 1)
	sealed := sealOpacityGCM(t, blobKey, nonce, plaintext, aad)

	var buf bytes.Buffer
	buf.WriteString("RRE1")
	buf.WriteByte(0x01)
	buf.Write(salt)
	buf.Write(binary.BigEndian.AppendUint32(nil, chunkSize))
	buf.Write(binary.BigEndian.AppendUint32(nil, uint32(len(plaintext))))
	buf.Write(nonce)
	buf.Write(sealed)
	return buf.Bytes()
}

func decryptBlobV1(t *testing.T, masterKey []byte, userID, blobID string, encrypted []byte) []byte {
	t.Helper()
	if len(encrypted) < 73 || string(encrypted[:4]) != "RRE1" || encrypted[4] != 0x01 {
		t.Fatalf("invalid RRE1 blob header or truncated blob len=%d", len(encrypted))
	}
	blobKey, err := hkdf.Key(sha256.New, masterKey, encrypted[5:37], "rr-v1:blob:"+strings.ToLower(blobID), 32)
	if err != nil {
		t.Fatalf("hkdf blob decrypt key: %v", err)
	}
	ctLen := binary.BigEndian.Uint32(encrypted[41:45])
	if 57+int(ctLen)+16 != len(encrypted) {
		t.Fatalf("blob chunk length mismatch: ctLen=%d total=%d", ctLen, len(encrypted))
	}
	nonce := encrypted[45:57]
	sealed := encrypted[57 : 57+int(ctLen)+16]
	aad := fmt.Appendf(nil, "rr-v1|blob|%s|%s|", strings.ToLower(userID), strings.ToLower(blobID))
	aad = binary.BigEndian.AppendUint32(aad, 0)
	aad = append(aad, 1)
	return openOpacityGCM(t, blobKey, nonce, sealed, aad)
}

func sealOpacityGCM(t *testing.T, key, nonce, plaintext, aad []byte) []byte {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("aes.NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("cipher.NewGCM: %v", err)
	}
	return gcm.Seal(nil, nonce, plaintext, aad)
}

func openOpacityGCM(t *testing.T, key, nonce, ciphertext, aad []byte) []byte {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("aes.NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("cipher.NewGCM: %v", err)
	}
	plain, err := gcm.Open(nil, nonce, ciphertext, aad)
	if err != nil {
		t.Fatalf("gcm.Open: %v", err)
	}
	return plain
}
