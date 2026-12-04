package envelope_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json/v2"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/billing"
	"github.com/rustatian/reflection_read/backend/internal/books"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
	"github.com/rustatian/reflection_read/backend/internal/insights"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/me"
	"github.com/rustatian/reflection_read/backend/internal/server"
	"github.com/rustatian/reflection_read/backend/internal/tasks"
)

type stubOIDCVerifier struct {
	claims auth.OIDCClaims
}

func (v stubOIDCVerifier) Verify(context.Context, string, string) (auth.OIDCClaims, error) {
	return v.claims, nil
}

type noopMediaStore struct{}

func (noopMediaStore) SignPutURL(_ context.Context, key, _ string, _ int64, _ time.Time) (string, map[string]string, error) {
	return "https://storage.example/" + key, map[string]string{"Content-Type": "audio/mp4"}, nil
}

func (noopMediaStore) SignGetURL(_ context.Context, key string, _ time.Time) (string, error) {
	return "https://storage.example/" + key, nil
}

func (noopMediaStore) DeletePrefix(context.Context, string) error {
	return nil
}

func (noopMediaStore) Bucket() string { return "reflection-read-user-media" }

func (noopMediaStore) ObjectSize(context.Context, string) (int64, error) { return 4096, nil }

type noopTaskEnqueuer struct{}

func (noopTaskEnqueuer) EnqueueTranscribe(context.Context, uuid.UUID, uuid.UUID, string) error {
	return nil
}

func (noopTaskEnqueuer) EnqueueReflect(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, string) error {
	return nil
}

func (noopTaskEnqueuer) EnqueueInsight(context.Context, uuid.UUID, uuid.UUID, string, string) error {
	return nil
}

type recordingTranscriber struct {
	transcript string
}

func (r recordingTranscriber) Transcribe(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
	return &tasks.TranscribeResult{
		Transcript:   r.transcript,
		Model:        "gemini-2.5-flash",
		InputTokens:  100,
		OutputTokens: 50,
		CostMicros:   10,
	}, nil
}

type recordingReflector struct {
	seenInputs []*tasks.ReflectInput
	result     tasks.ReflectResult
}

func (r *recordingReflector) GenerateReflection(_ context.Context, in *tasks.ReflectInput) (*tasks.ReflectResult, error) {
	cp := *in
	r.seenInputs = append(r.seenInputs, &cp)
	out := r.result
	return &out, nil
}

type recordingInsightGenerator struct {
	seenInput *tasks.InsightInput
	result    tasks.InsightResult
}

func (r *recordingInsightGenerator) GenerateInsight(_ context.Context, in *tasks.InsightInput) (*tasks.InsightResult, error) {
	cp := *in
	r.seenInput = &cp
	out := r.result
	return &out, nil
}

type stubRevenueCatClient struct{}

func (stubRevenueCatClient) GetSubscriber(_ context.Context, _ string, now time.Time) (*billing.SubscriberEntitlement, error) {
	return &billing.SubscriberEntitlement{
		Tier:      "pro",
		Status:    "active",
		WillRenew: true,
		SyncedAt:  now,
	}, nil
}

func mustEd25519PEM(t *testing.T) []byte {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("MarshalPKCS8PrivateKey: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func TestEndToEndEnvelopeEncryptionAndCryptoShredding(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()
	now := time.Date(2026, 12, 4, 15, 0, 0, 0, time.UTC)
	clock := func() time.Time { return now }

	localWrapper, err := envelope.NewLocalKeyWrapper(bytes.Repeat([]byte{0xab}, 32))
	if err != nil {
		t.Fatalf("NewLocalKeyWrapper: %v", err)
	}
	cipher, err := envelope.NewCipher(&envelope.Config{Wrapper: localWrapper, Now: clock})
	if err != nil {
		t.Fatalf("NewCipher: %v", err)
	}

	signer, err := auth.NewTokenSigner(mustEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, clock)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	const (
		secretName     = "Ada Lovelace Secret"
		secretEmail    = "ada.secret@example.com"
		secretRole     = "Principal Systems Architect"
		secretBio      = "Reads history of computing and engineering leadership."
		secretTextNote = "My private handwritten margin note on book one."
		secretVoiceTxt = "Spoken insight transcribed from my private voice recording."
		secretSumBook1 = "Book one summary connecting systems thinking to daily habits."
		secretSumBook2 = "Book two summary tying prior reflections to delegation."
		secretInsight  = "Your reading shifted toward calm execution and long-horizon craft."
		secretAIAction = "Schedule a weekly architecture review with the team."
	)
	longActionText := strings.Repeat("ż", 500)
	if utf8.RuneCountInString(longActionText) != 500 {
		t.Fatalf("longActionText rune count = %d, want 500", utf8.RuneCountInString(longActionText))
	}

	providerSub := "google-sub-" + uuid.NewV7().String()
	authSvc := auth.NewService(auth.ServiceConfig{
		Pool: pool,
		GoogleVerifier: stubOIDCVerifier{
			claims: auth.OIDCClaims{
				Subject: providerSub,
				Email:   secretEmail,
				Name:    secretName,
			},
		},
		TokenSigner:    signer,
		EnvelopeCipher: cipher,
		Now:            clock,
	})
	meSvc := me.NewService(&me.ServiceConfig{
		Pool:           pool,
		Media:          noopMediaStore{},
		EnvelopeCipher: cipher,
		Now:            clock,
	})
	libSvc := library.NewService(&library.ServiceConfig{
		Pool:               pool,
		Media:              noopMediaStore{},
		AudioObjects:       noopMediaStore{},
		TranscribeEnqueuer: noopTaskEnqueuer{},
		ReflectEnqueuer:    noopTaskEnqueuer{},
		EnvelopeCipher:     cipher,
		ReflectionCooldown: time.Second,
		Now:                clock,
	})
	insightSvc := insights.NewService(&insights.ServiceConfig{
		Pool:            pool,
		Media:           noopMediaStore{},
		InsightEnqueuer: noopTaskEnqueuer{},
		EnvelopeCipher:  cipher,
		RefreshCooldown: time.Second,
		Now:             clock,
	})
	syncSvc := deltas.NewService(&deltas.ServiceConfig{
		Pool:           pool,
		Media:          noopMediaStore{},
		EnvelopeCipher: cipher,
		Now:            clock,
	})
	billingSvc := billing.NewService(&billing.ServiceConfig{
		Pool:           pool,
		RevenueCat:     stubRevenueCatClient{},
		EnvelopeCipher: cipher,
		Now:            clock,
	})

	// 1. Sign up via AuthService -> creates user_keys and encrypts users.display_name + user_identities.email.
	authResp, err := authSvc.SignInWithGoogle(ctx, "id-token", "nonce")
	if err != nil {
		t.Fatalf("SignInWithGoogle: %v", err)
	}
	userID, err := uuid.Parse(authResp.User.ID)
	if err != nil {
		t.Fatalf("parse userID: %v", err)
	}
	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanupCtx, pool, userID, func(tx pgx.Tx) error {
			_, _ = tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", userID.String())
			return nil
		})
	})
	if authResp.User.DisplayName != secretName {
		t.Fatalf("auth DisplayName = %q, want %q", authResp.User.DisplayName, secretName)
	}

	// 2. UpdateMe & RecordAIConsent -> encrypts display_name, role_headline, bio.
	updatedProfile, err := meSvc.UpdateMe(ctx, userID, &me.UpdateProfileInput{
		SetDisplayName:  true,
		DisplayName:     new(secretName),
		SetRoleHeadline: true,
		RoleHeadline:    new(secretRole),
		SetBio:          true,
		Bio:             new(secretBio),
	})
	if err != nil {
		t.Fatalf("UpdateMe: %v", err)
	}
	if updatedProfile.RoleHeadline == nil || *updatedProfile.RoleHeadline != secretRole {
		t.Fatalf("UpdateMe RoleHeadline = %v, want %q", updatedProfile.RoleHeadline, secretRole)
	}
	if updatedProfile.Bio == nil || *updatedProfile.Bio != secretBio {
		t.Fatalf("UpdateMe Bio = %v, want %q", updatedProfile.Bio, secretBio)
	}
	if _, err := meSvc.RecordAIConsent(ctx, userID, "2026-12-04"); err != nil {
		t.Fatalf("RecordAIConsent: %v", err)
	}

	// 3. Billing Sync works with encrypted user profile.
	if _, err := billingSvc.SyncBilling(ctx, userID); err != nil {
		t.Fatalf("SyncBilling on encrypted user: %v", err)
	}

	// 4. Add two books, encrypted text note (with idempotent replay), encrypted voice transcript, and 500-rune UTF-8 action.
	book1ID := uuid.NewV7()
	book2ID := uuid.NewV7()
	if _, err := libSvc.AddBook(ctx, userID, &library.AddBookInput{ID: book1ID.String(), Title: "Systems One", Author: "Author A", Status: "read"}, nil); err != nil {
		t.Fatalf("AddBook 1: %v", err)
	}
	if _, err := libSvc.AddBook(ctx, userID, &library.AddBookInput{ID: book2ID.String(), Title: "Systems Two", Author: "Author B", Status: "reading"}, nil); err != nil {
		t.Fatalf("AddBook 2: %v", err)
	}

	note1ID := uuid.NewV7()
	noteIdem := &library.IdempotencyMeta{
		Key:         "note-idem-" + note1ID.String(),
		Procedure:   "/reflectionread.v1.LibraryService/CreateTextNote",
		RequestHash: []byte("hash-note-1"),
	}
	createdNote, err := libSvc.CreateTextNote(ctx, userID, &library.CreateTextNoteInput{
		ID:         note1ID.String(),
		UserBookID: book1ID.String(),
		Content:    secretTextNote,
	}, noteIdem)
	if err != nil {
		t.Fatalf("CreateTextNote: %v", err)
	}
	if createdNote.Content != secretTextNote {
		t.Fatalf("CreateTextNote content = %q, want %q", createdNote.Content, secretTextNote)
	}
	// Replay idempotent CreateTextNote to verify encrypted idempotency_keys.response_payload decrypts cleanly.
	replayedNote, err := libSvc.CreateTextNote(ctx, userID, &library.CreateTextNoteInput{
		ID:         note1ID.String(),
		UserBookID: book1ID.String(),
		Content:    secretTextNote,
	}, noteIdem)
	if err != nil {
		t.Fatalf("CreateTextNote idempotent replay: %v", err)
	}
	if replayedNote.Content != secretTextNote {
		t.Fatalf("replayed note content = %q, want %q", replayedNote.Content, secretTextNote)
	}

	voiceNoteID := uuid.NewV7()
	if _, err := libSvc.InitVoiceNote(ctx, userID, &library.InitVoiceNoteInput{
		ID:               voiceNoteID.String(),
		UserBookID:       book2ID.String(),
		AudioDurationSec: 30,
		AudioSizeBytes:   4096,
		WaveformPeaks:    []float32{0.2, 0.8},
	}, nil); err != nil {
		t.Fatalf("InitVoiceNote: %v", err)
	}
	transcribeWorker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
		Pool:           pool,
		Objects:        noopMediaStore{},
		Transcriber:    recordingTranscriber{transcript: secretVoiceTxt},
		EnvelopeCipher: cipher,
		Now:            clock,
	})
	if err := transcribeWorker.Handle(ctx, &tasks.TranscribeTaskPayload{
		UserID:         userID.String(),
		NoteID:         voiceNoteID.String(),
		IdempotencyKey: "transcribe:" + voiceNoteID.String() + ":1",
	}, 0); err != nil {
		t.Fatalf("TranscribeWorker.Handle: %v", err)
	}

	// Create 500-rune UTF-8 action (ciphertext > 500 chars) and toggle completion without setting text.
	longActionID := uuid.NewV7()
	createdAction, err := libSvc.CreateBookAction(ctx, userID, &library.CreateActionInput{
		ID:         longActionID.String(),
		UserBookID: book2ID.String(),
		Text:       longActionText,
	}, nil)
	if err != nil {
		t.Fatalf("CreateBookAction(500 runes): %v", err)
	}
	if createdAction.Text != longActionText {
		t.Fatalf("created 500-rune action text mismatch")
	}
	completedAction, err := libSvc.UpdateAction(ctx, userID, &library.UpdateActionInput{
		ID:             longActionID.String(),
		SetIsCompleted: true,
		IsCompleted:    new(true),
	}, nil)
	if err != nil {
		t.Fatalf("UpdateAction(is_completed): %v", err)
	}
	if completedAction.Text != longActionText {
		t.Fatalf("UpdateAction(is_completed) did not decrypt action text")
	}

	// 5. Generate & run ReflectWorker on Book 1, then on Book 2 (proving cross-book decrypted memory + encrypted writes).
	refOut1, err := libSvc.GenerateBookReflection(ctx, userID, book1ID.String(), nil)
	if err != nil {
		t.Fatalf("GenerateBookReflection book 1: %v", err)
	}
	reflector1 := &recordingReflector{
		result: tasks.ReflectResult{
			WhatStayed:          "Book 1 what stayed secret",
			WhereStuck:          "Book 1 where stuck secret",
			AhaMoments:          "Book 1 aha secret",
			PersonalConnections: "Book 1 personal secret",
			SuggestedActions:    []string{secretAIAction},
			SummaryShort:        secretSumBook1,
		},
	}
	reflectWorker1 := tasks.NewReflectWorker(&tasks.ReflectWorkerConfig{
		Pool:           pool,
		Reflector:      reflector1,
		EnvelopeCipher: cipher,
		Now:            clock,
	})
	if err := reflectWorker1.Handle(ctx, &tasks.ReflectTaskPayload{
		UserID:         userID.String(),
		UserBookID:     book1ID.String(),
		ReflectionID:   refOut1.Reflection.ID,
		IdempotencyKey: "reflect:" + refOut1.Reflection.ID,
	}, 0); err != nil {
		t.Fatalf("ReflectWorker book 1: %v", err)
	}

	now = now.Add(2 * time.Minute)
	refOut2, err := libSvc.GenerateBookReflection(ctx, userID, book2ID.String(), nil)
	if err != nil {
		t.Fatalf("GenerateBookReflection book 2: %v", err)
	}
	reflector2 := &recordingReflector{
		result: tasks.ReflectResult{
			WhatStayed:          "Book 2 what stayed secret",
			WhereStuck:          "Book 2 where stuck secret",
			AhaMoments:          "Book 2 aha secret",
			PersonalConnections: "Book 2 personal secret",
			SuggestedActions:    []string{"Delegate design docs early."},
			SummaryShort:        secretSumBook2,
		},
	}
	reflectWorker2 := tasks.NewReflectWorker(&tasks.ReflectWorkerConfig{
		Pool:           pool,
		Reflector:      reflector2,
		EnvelopeCipher: cipher,
		Now:            clock,
	})
	if err := reflectWorker2.Handle(ctx, &tasks.ReflectTaskPayload{
		UserID:         userID.String(),
		UserBookID:     book2ID.String(),
		ReflectionID:   refOut2.Reflection.ID,
		IdempotencyKey: "reflect:" + refOut2.Reflection.ID,
	}, 0); err != nil {
		t.Fatalf("ReflectWorker book 2: %v", err)
	}

	if len(reflector2.seenInputs) != 1 {
		t.Fatalf("reflector2 seenInputs = %d, want 1", len(reflector2.seenInputs))
	}
	seen2 := reflector2.seenInputs[0]
	if seen2.Profile.DisplayName != secretName || seen2.Profile.RoleHeadline != secretRole || seen2.Profile.Bio != secretBio {
		t.Fatalf("ReflectWorker received encrypted/wrong profile: %+v", seen2.Profile)
	}
	if len(seen2.Notes) != 1 || seen2.Notes[0].Content != secretVoiceTxt {
		t.Fatalf("ReflectWorker notes = %+v, want decrypted voice transcript", seen2.Notes)
	}
	if len(seen2.PriorReflections) != 1 || seen2.PriorReflections[0].SummaryShort != secretSumBook1 {
		t.Fatalf("ReflectWorker prior reflections = %+v, want decrypted book 1 summary", seen2.PriorReflections)
	}
	if len(seen2.ExistingActions) != 1 || seen2.ExistingActions[0] != longActionText {
		t.Fatalf("ReflectWorker existing actions did not receive decrypted 500-rune action")
	}

	// 6. Refresh & run InsightWorker -> verifies decrypted reflection summaries in prompt + encrypted key_insight write.
	insOut, err := insightSvc.RefreshInsights(ctx, userID, "year")
	if err != nil {
		t.Fatalf("RefreshInsights: %v", err)
	}
	insightGen := &recordingInsightGenerator{
		result: tasks.InsightResult{
			KeyInsight: secretInsight,
		},
	}
	insightWorker := tasks.NewInsightWorker(&tasks.InsightWorkerConfig{
		Pool:           pool,
		Generator:      insightGen,
		EnvelopeCipher: cipher,
		Now:            clock,
	})
	if err := insightWorker.Handle(ctx, &tasks.InsightTaskPayload{
		UserID:         userID.String(),
		SnapshotID:     insOut.Snapshot.ID,
		Period:         "year",
		IdempotencyKey: "insight:" + insOut.Snapshot.ID + ":1",
	}, 0); err != nil {
		t.Fatalf("InsightWorker.Handle: %v", err)
	}
	if insightGen.seenInput == nil || insightGen.seenInput.Profile.RoleHeadline != secretRole || len(insightGen.seenInput.Reflections) == 0 {
		t.Fatalf("InsightWorker received wrong decrypted prompt context: %+v", insightGen.seenInput)
	}
	if insightGen.seenInput.Reflections[0].SummaryShort != secretSumBook2 && insightGen.seenInput.Reflections[0].SummaryShort != secretSumBook1 {
		t.Fatalf("InsightWorker reflection summary = %q, want decrypted summary", insightGen.seenInput.Reflections[0].SummaryShort)
	}

	// 7. Verify all read RPCs (GetMe, ListBookNotes, GetLatestBookReflection, GetInsights, PullDelta) return plaintext.
	gotMe, err := meSvc.GetMe(ctx, userID)
	if err != nil || gotMe.DisplayName != secretName || *gotMe.Bio != secretBio {
		t.Fatalf("GetMe = (%+v, %v), want decrypted profile", gotMe, err)
	}
	gotNotes, err := libSvc.ListBookNotes(ctx, userID, &library.ListBookNotesInput{UserBookID: book1ID.String()})
	if err != nil || len(gotNotes.Items) != 1 || gotNotes.Items[0].Content != secretTextNote {
		t.Fatalf("ListBookNotes = (%+v, %v), want decrypted note", gotNotes, err)
	}
	gotRef, err := libSvc.GetLatestBookReflection(ctx, userID, book1ID.String())
	if err != nil || gotRef.Reflection == nil || *gotRef.Reflection.WhatStayed != "Book 1 what stayed secret" || *gotRef.Reflection.SummaryShort != secretSumBook1 {
		t.Fatalf("GetLatestBookReflection = (%+v, %v), want decrypted reflection", gotRef, err)
	}
	if len(gotRef.Actions) != 1 || gotRef.Actions[0].Text != secretAIAction {
		t.Fatalf("GetLatestBookReflection actions = %+v, want decrypted action", gotRef.Actions)
	}
	gotIns, err := insightSvc.GetInsights(ctx, userID, "year", nil)
	if err != nil || gotIns.Snapshot == nil || gotIns.Snapshot.KeyInsight == nil || *gotIns.Snapshot.KeyInsight != secretInsight {
		t.Fatalf("GetInsights = (%+v, %v), want decrypted key_insight", gotIns, err)
	}
	deltaRes, err := syncSvc.PullDelta(ctx, userID, 0, 200)
	if err != nil {
		t.Fatalf("PullDelta: %v", err)
	}
	if deltaRes.Profile.DisplayName != secretName || len(deltaRes.Notes) != 2 || len(deltaRes.Reflections) != 2 || len(deltaRes.InsightSnapshots) != 1 {
		t.Fatalf("PullDelta returned unexpected counts or encrypted profile")
	}
	if *deltaRes.InsightSnapshots[0].KeyInsight != secretInsight {
		t.Fatalf("PullDelta snapshot key_insight = %q, want %q", *deltaRes.InsightSnapshots[0].KeyInsight, secretInsight)
	}

	// 8. Inspect raw PostgreSQL storage directly: ZERO plaintext may appear in any sensitive column.
	var (
		rawDisplayName  string
		rawRole         string
		rawBio          string
		rawEmail        string
		rawNote1        string
		rawSections     string
		rawSummary      string
		rawAction       string
		rawInsight      string
		rawIdemPayload  []byte
		userKeyRowCount int
	)
	err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, "SELECT count(*) FROM user_keys").Scan(&userKeyRowCount); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, "SELECT display_name, role_headline, bio FROM users WHERE id = $1", userID.String()).Scan(&rawDisplayName, &rawRole, &rawBio); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, "SELECT email FROM user_identities WHERE user_id = $1", userID.String()).Scan(&rawEmail); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, "SELECT content FROM notes WHERE id = $1", note1ID.String()).Scan(&rawNote1); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, "SELECT sections::text, summary_short FROM reflections WHERE id = $1", refOut1.Reflection.ID).Scan(&rawSections, &rawSummary); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, "SELECT text FROM reflection_actions WHERE id = $1", longActionID.String()).Scan(&rawAction); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, "SELECT key_insight FROM insight_snapshots WHERE id = $1", insOut.Snapshot.ID).Scan(&rawInsight); err != nil {
			return err
		}
		return tx.QueryRow(ctx, "SELECT response_payload FROM idempotency_keys WHERE idempotency_key = $1", noteIdem.Key).Scan(&rawIdemPayload)
	})
	if err != nil {
		t.Fatalf("raw DB inspection: %v", err)
	}

	if userKeyRowCount != 1 {
		t.Fatalf("user_keys count = %d, want 1", userKeyRowCount)
	}
	rawStringChecks := []struct {
		name      string
		raw       string
		plaintext string
	}{
		{name: "users.display_name", raw: rawDisplayName, plaintext: secretName},
		{name: "users.role_headline", raw: rawRole, plaintext: secretRole},
		{name: "users.bio", raw: rawBio, plaintext: secretBio},
		{name: "user_identities.email", raw: rawEmail, plaintext: secretEmail},
		{name: "notes.content", raw: rawNote1, plaintext: secretTextNote},
		{name: "reflections.summary_short", raw: rawSummary, plaintext: secretSumBook1},
		{name: "reflection_actions.text", raw: rawAction, plaintext: "żżżż"},
		{name: "insight_snapshots.key_insight", raw: rawInsight, plaintext: secretInsight},
	}
	for _, tc := range rawStringChecks {
		if !strings.HasPrefix(tc.raw, "enc:v1:") || strings.Contains(tc.raw, tc.plaintext) {
			t.Fatalf("raw %s = %q, want enc:v1: ciphertext without plaintext", tc.name, tc.raw)
		}
	}
	if !strings.Contains(rawSections, `"_enc_v1"`) || strings.Contains(rawSections, "what stayed secret") {
		t.Fatalf("raw reflections.sections = %q, want _enc_v1 ciphertext without plaintext", rawSections)
	}
	if !bytes.HasPrefix(rawIdemPayload, []byte("enc:v1:")) || bytes.Contains(rawIdemPayload, []byte(secretTextNote)) {
		t.Fatalf("raw idempotency_keys.response_payload leaked plaintext")
	}

	// 9. DeleteMe crypto-shreds user_keys and renders snapshotted backup ciphertext permanently undecryptable.
	if err := meSvc.DeleteMe(ctx, userID); err != nil {
		t.Fatalf("DeleteMe: %v", err)
	}

	err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
		var keysLeft int
		if err := tx.QueryRow(ctx, "SELECT count(*) FROM user_keys").Scan(&keysLeft); err != nil {
			return err
		}
		if keysLeft != 0 {
			t.Fatalf("user_keys count after DeleteMe = %d, want 0", keysLeft)
		}
		_, decErr := cipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "notes", note1ID.String(), "content"), rawNote1)
		return decErr
	})
	if !errors.Is(err, envelope.ErrKeyNotFound) {
		t.Fatalf("decrypt snapshotted ciphertext after DeleteMe = %v, want ErrKeyNotFound", err)
	}
}

type recordingMediaStore struct {
	mu              sync.Mutex
	deletedPrefixes []string
}

func (*recordingMediaStore) SignPutURL(_ context.Context, key, contentType string, _ int64, _ time.Time) (string, map[string]string, error) {
	return "https://storage.example/put/" + key, map[string]string{"Content-Type": contentType}, nil
}

func (*recordingMediaStore) SignGetURL(_ context.Context, key string, expiresAt time.Time) (string, error) {
	return "https://storage.example/get/" + key + "?exp=" + expiresAt.UTC().Format(time.RFC3339), nil
}

func (r *recordingMediaStore) DeletePrefix(_ context.Context, prefix string) error {
	r.mu.Lock()
	r.deletedPrefixes = append(r.deletedPrefixes, prefix)
	r.mu.Unlock()
	return nil
}

func (r *recordingMediaStore) prefixes() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return slices.Clone(r.deletedPrefixes)
}

func (*recordingMediaStore) Bucket() string { return "reflection-read-user-media" }

func (*recordingMediaStore) ObjectSize(context.Context, string) (int64, error) { return 4096, nil }

type stubSkillSuggester struct{}

func (stubSkillSuggester) SuggestSkills(context.Context, *books.SkillSuggestInput) (*books.SkillSuggestResult, error) {
	return &books.SkillSuggestResult{
		Skills:       []string{"Systems Thinking", "Leadership", "Decision Making"},
		Model:        books.DefaultSkillModel,
		InputTokens:  30,
		OutputTokens: 12,
	}, nil
}

func mustECDSAP256PEM(t *testing.T) []byte {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey P-256: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("MarshalPKCS8PrivateKey P-256: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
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

func TestEndToEndHTTPGDPRLifecycle(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()
	var nowMu sync.Mutex
	currentNow := time.Date(2026, 12, 4, 16, 0, 0, 0, time.UTC)
	clock := func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return currentNow
	}
	advanceClock := func(d time.Duration) {
		nowMu.Lock()
		currentNow = currentNow.Add(d)
		nowMu.Unlock()
	}

	localWrapper, err := envelope.NewLocalKeyWrapper(bytes.Repeat([]byte{0xcd}, 32))
	if err != nil {
		t.Fatalf("NewLocalKeyWrapper: %v", err)
	}
	envCipher, err := envelope.NewCipher(&envelope.Config{Wrapper: localWrapper, Now: clock})
	if err != nil {
		t.Fatalf("NewCipher: %v", err)
	}
	tokenCipher, err := auth.NewTokenCipher(bytes.Repeat([]byte{0x3c}, 32))
	if err != nil {
		t.Fatalf("NewTokenCipher: %v", err)
	}
	signer, err := auth.NewTokenSigner(mustEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, clock)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	const (
		appleRefreshSecret = "apple-gdpr-e2e-refresh-secret"
		secretName         = "Grace Hopper"
		secretEmail        = "grace.hopper@example.com"
		secretRole         = "Compiler Architect"
		secretBio          = "Writing private notes on compilers and engineering teams."
		secretTextNote     = "Private text note encrypted before export."
		secretVoiceTxt     = "Private voice transcript encrypted before export."
		secretSummary      = "Book reflection summary encrypted at rest."
		secretAction       = "Review interface boundaries weekly."
		secretInsight      = "Your reading connects compiler clarity to team communication."
	)

	var (
		appleMu       sync.Mutex
		revokedTokens []string
	)
	appleSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/auth/token":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"refresh_token":"` + appleRefreshSecret + `"}`))
		case "/auth/revoke":
			_ = r.ParseForm()
			appleMu.Lock()
			revokedTokens = append(revokedTokens, r.FormValue("token"))
			appleMu.Unlock()
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(appleSrv.Close)

	appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
		ClientID:       "com.rustatian.reflectionread",
		TeamID:         "TBPK9C57CU",
		KeyID:          "SR8SAPCZLL",
		PrivateKeyPEM:  mustECDSAP256PEM(t),
		TokenEndpoint:  appleSrv.URL + "/auth/token",
		RevokeEndpoint: appleSrv.URL + "/auth/revoke",
		HTTPClient:     appleSrv.Client(),
		Now:            clock,
	})
	if err != nil {
		t.Fatalf("NewAppleClient: %v", err)
	}

	const (
		rcProjectID      = "proj_gdpr_e2e"
		rcEntitlementID  = "entl_gdpr_e2e"
		rcEntitlementKey = "reflection_read_pro"
		rcAPIKey         = "sk_gdpr_e2e_rc"
	)
	var (
		rcMu               sync.Mutex
		deletedRCCustomers []string
	)
	rcSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+rcAPIKey {
			http.Error(w, `{"object":"error","type":"authorization_error"}`, http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		prefix := "/v2/projects/" + rcProjectID + "/customers/"
		rest, ok := strings.CutPrefix(r.URL.Path, prefix)
		if !ok || rest == "" {
			http.NotFound(w, r)
			return
		}
		switch {
		case r.Method == http.MethodGet && strings.HasSuffix(rest, "/subscriptions"):
			customerID := strings.TrimSuffix(rest, "/subscriptions")
			_, _ = w.Write([]byte(`{"object":"list","items":[{"original_customer_id":"` + customerID + `","status":"active","auto_renewal_status":"will_renew","gives_access":true,"starts_at":1796313600000,"current_period_ends_at":1799078400000,"entitlements":{"items":[{"id":"` + rcEntitlementID + `","lookup_key":"` + rcEntitlementKey + `"}]}}]}`))
		case r.Method == http.MethodGet && !strings.Contains(rest, "/"):
			_, _ = w.Write([]byte(`{"object":"customer","id":"` + rest + `","active_entitlements":{"items":[{"entitlement_id":"` + rcEntitlementID + `","expires_at":1799078400000}]}}`))
		case r.Method == http.MethodDelete && !strings.Contains(rest, "/"):
			rcMu.Lock()
			deletedRCCustomers = append(deletedRCCustomers, rest)
			rcMu.Unlock()
			_, _ = w.Write([]byte(`{"object":"customer","id":"` + rest + `","deleted_at":1796401831000}`))
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(rcSrv.Close)

	rcClient, err := billing.NewRevenueCatClient(&billing.RevenueCatConfig{
		APIKey:               rcAPIKey,
		ProjectID:            rcProjectID,
		BaseURL:              rcSrv.URL,
		EntitlementID:        rcEntitlementID,
		EntitlementLookupKey: rcEntitlementKey,
		HTTPClient:           rcSrv.Client(),
	})
	if err != nil {
		t.Fatalf("NewRevenueCatClient: %v", err)
	}

	mediaStore := new(recordingMediaStore)
	appleSub := "apple-sub-" + uuid.NewV7().String()

	authSvc := auth.NewService(auth.ServiceConfig{
		Pool: pool,
		AppleVerifier: stubOIDCVerifier{
			claims: auth.OIDCClaims{
				Subject: appleSub,
				Email:   secretEmail,
				Name:    secretName,
			},
		},
		AppleClient:    appleClient,
		TokenCipher:    tokenCipher,
		TokenSigner:    signer,
		EnvelopeCipher: envCipher,
		Now:            clock,
	})
	meSvc := me.NewService(&me.ServiceConfig{
		Pool:           pool,
		Media:          mediaStore,
		AppleRevoker:   appleClient,
		BillingDeleter: rcClient,
		TokenCipher:    tokenCipher,
		EnvelopeCipher: envCipher,
		Now:            clock,
	})
	bookSvc := books.NewService(&books.ServiceConfig{
		Pool:      pool,
		Suggester: stubSkillSuggester{},
		Now:       clock,
	})
	libSvc := library.NewService(&library.ServiceConfig{
		Pool:               pool,
		Media:              mediaStore,
		AudioObjects:       mediaStore,
		TranscribeEnqueuer: noopTaskEnqueuer{},
		ReflectEnqueuer:    noopTaskEnqueuer{},
		EnvelopeCipher:     envCipher,
		ReflectionCooldown: time.Second,
		Now:                clock,
	})
	insightSvc := insights.NewService(&insights.ServiceConfig{
		Pool:            pool,
		Media:           mediaStore,
		InsightEnqueuer: noopTaskEnqueuer{},
		EnvelopeCipher:  envCipher,
		RefreshCooldown: time.Second,
		Now:             clock,
	})
	syncSvc := deltas.NewService(&deltas.ServiceConfig{
		Pool:           pool,
		Media:          mediaStore,
		EnvelopeCipher: envCipher,
		Now:            clock,
	})
	const rcWebhookSecret = "rc-gdpr-e2e-webhook-secret"
	billingSvc := billing.NewService(&billing.ServiceConfig{
		Pool:                 pool,
		RevenueCat:           rcClient,
		EntitlementID:        rcEntitlementID,
		EntitlementLookupKey: rcEntitlementKey,
		WebhookSecret:        rcWebhookSecret,
		EnvelopeCipher:       envCipher,
		Now:                  clock,
	})

	srv := httptest.NewUnstartedServer(server.NewHandler(pool.Ping, func(mux *http.ServeMux) {
		auth.RegisterConnectRoutes(mux, authSvc, signer)
		me.RegisterConnectRoutes(mux, meSvc, signer)
		books.RegisterConnectRoutes(mux, bookSvc, signer, meSvc, nil)
		library.RegisterConnectRoutes(mux, libSvc, signer, meSvc, nil)
		insights.RegisterConnectRoutes(mux, insightSvc, signer, meSvc, nil)
		deltas.RegisterConnectRoutes(mux, syncSvc, signer)
		billing.RegisterConnectRoutes(mux, billingSvc, signer)
		billing.RegisterWebhookRoute(mux, billingSvc, nil)
	}))
	srv.Config.Protocols = server.NewProtocols()
	srv.Start()
	t.Cleanup(srv.Close)

	httpClient := newH2CClient()
	authClient := reflectionreadv1connect.NewAuthServiceClient(httpClient, srv.URL, connect.WithGRPC())
	meClient := reflectionreadv1connect.NewMeServiceClient(httpClient, srv.URL, connect.WithGRPC())
	bookClient := reflectionreadv1connect.NewBookServiceClient(httpClient, srv.URL, connect.WithGRPC())
	libClient := reflectionreadv1connect.NewLibraryServiceClient(httpClient, srv.URL, connect.WithGRPC())
	insightClient := reflectionreadv1connect.NewInsightServiceClient(httpClient, srv.URL, connect.WithGRPC())
	syncClient := reflectionreadv1connect.NewSyncServiceClient(httpClient, srv.URL, connect.WithGRPC())
	billingClient := reflectionreadv1connect.NewBillingServiceClient(httpClient, srv.URL, connect.WithGRPC())

	// 1. SignInWithApple over gRPC creates encrypted user_keys, display_name, email, and encrypted Apple refresh token.
	signInResp, err := authClient.SignInWithApple(ctx, connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{
		IdToken:           "apple-id-token",
		AuthorizationCode: "apple-auth-code",
		Nonce:             "raw-nonce-123456",
		DisplayName:       new(secretName),
	}))
	if err != nil {
		t.Fatalf("SignInWithApple: %v", err)
	}
	accessToken := signInResp.Msg.GetSession().GetAccessToken()
	userID, err := uuid.Parse(signInResp.Msg.GetSession().GetUser().GetId())
	if err != nil {
		t.Fatalf("parse userID: %v", err)
	}
	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanupCtx, pool, userID, func(tx pgx.Tx) error {
			_, _ = tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", userID.String())
			return nil
		})
	})

	authHeader := "Bearer " + accessToken
	avatarKey := "users/" + userID.String() + "/avatars/avatar.jpg"
	coverKey := "users/" + userID.String() + "/covers/book.jpg"

	// 2. UpdateMe sets encrypted role_headline, bio, avatar key, and focus skills.
	updReq := connect.NewRequest(&reflectionreadv1.UpdateMeRequest{
		RoleHeadline: new(secretRole),
		Bio:          new(secretBio),
		AvatarGcsKey: new(avatarKey),
		FocusSkills:  []string{"Systems Thinking"},
		UpdateMask:   &fieldmaskpb.FieldMask{Paths: []string{"role_headline", "bio", "avatar_gcs_key", "focus_skills"}},
	})
	updReq.Header().Set("Authorization", authHeader)
	if _, err := meClient.UpdateMe(ctx, updReq); err != nil {
		t.Fatalf("UpdateMe: %v", err)
	}

	// Add a book and text + voice notes before AI consent (non-AI features work without consent).
	bookID := uuid.NewV7()
	addBookReq := connect.NewRequest(&reflectionreadv1.AddBookRequest{
		Id:     bookID.String(),
		Title:  "Thinking in Systems",
		Author: "Donella Meadows",
		Status: reflectionreadv1.ReadingStatus_READING_STATUS_READ,
		Skills: []string{"Systems Thinking"},
	})
	addBookReq.Header().Set("Authorization", authHeader)
	addBookReq.Header().Set("idempotency-key", "add-book-"+bookID.String())
	if _, err := libClient.AddBook(ctx, addBookReq); err != nil {
		t.Fatalf("AddBook: %v", err)
	}

	updBookReq := connect.NewRequest(&reflectionreadv1.UpdateBookRequest{
		Id:                bookID.String(),
		CustomCoverGcsKey: new(coverKey),
		UpdateMask:        &fieldmaskpb.FieldMask{Paths: []string{"custom_cover_gcs_key"}},
	})
	updBookReq.Header().Set("Authorization", authHeader)
	if _, err := libClient.UpdateBook(ctx, updBookReq); err != nil {
		t.Fatalf("UpdateBook custom cover: %v", err)
	}

	textNoteID := uuid.NewV7()
	textNoteReq := connect.NewRequest(&reflectionreadv1.CreateTextNoteRequest{
		Id:         textNoteID.String(),
		UserBookId: bookID.String(),
		Content:    secretTextNote,
	})
	textNoteReq.Header().Set("Authorization", authHeader)
	textNoteReq.Header().Set("idempotency-key", "text-note-"+textNoteID.String())
	if _, err := libClient.CreateTextNote(ctx, textNoteReq); err != nil {
		t.Fatalf("CreateTextNote: %v", err)
	}

	voiceNoteID := uuid.NewV7()
	initVoiceReq := connect.NewRequest(&reflectionreadv1.InitVoiceNoteRequest{
		Id:               voiceNoteID.String(),
		UserBookId:       bookID.String(),
		AudioDurationSec: 35,
		AudioSizeBytes:   4096,
		WaveformPeaks:    []float32{0.3, 0.7},
	})
	initVoiceReq.Header().Set("Authorization", authHeader)
	initVoiceResp, err := libClient.InitVoiceNote(ctx, initVoiceReq)
	if err != nil {
		t.Fatalf("InitVoiceNote: %v", err)
	}
	audioKey := initVoiceResp.Msg.GetUpload().GetObjectKey()

	// 3. Before AI consent, all 4 real AI RPCs must return CodeFailedPrecondition (consent_required).
	assertAIBlocked := func(stage string) {
		t.Helper()
		blockedCases := []struct {
			name string
			call func() error
		}{
			{
				name: "BookService.SuggestSkills",
				call: func() error {
					req := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{Title: "Thinking in Systems", Author: "Donella Meadows"})
					req.Header().Set("Authorization", authHeader)
					_, err := bookClient.SuggestSkills(ctx, req)
					return err
				},
			},
			{
				name: "LibraryService.EnqueueNoteTranscription",
				call: func() error {
					req := connect.NewRequest(&reflectionreadv1.EnqueueNoteTranscriptionRequest{NoteId: voiceNoteID.String()})
					req.Header().Set("Authorization", authHeader)
					_, err := libClient.EnqueueNoteTranscription(ctx, req)
					return err
				},
			},
			{
				name: "LibraryService.GenerateBookReflection",
				call: func() error {
					req := connect.NewRequest(&reflectionreadv1.GenerateBookReflectionRequest{UserBookId: bookID.String()})
					req.Header().Set("Authorization", authHeader)
					_, err := libClient.GenerateBookReflection(ctx, req)
					return err
				},
			},
			{
				name: "InsightService.RefreshInsights",
				call: func() error {
					req := connect.NewRequest(&reflectionreadv1.RefreshInsightsRequest{Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR})
					req.Header().Set("Authorization", authHeader)
					_, err := insightClient.RefreshInsights(ctx, req)
					return err
				},
			},
		}
		for _, tc := range blockedCases {
			err := tc.call()
			if got := connect.CodeOf(err); got != connect.CodeFailedPrecondition {
				t.Fatalf("%s (%s): code = %v (err=%v), want CodeFailedPrecondition", stage, tc.name, got, err)
			}
			connErr, ok := errors.AsType[*connect.Error](err)
			if !ok || connErr.Message() != "consent_required" {
				t.Fatalf("%s (%s): message = %q, want consent_required", stage, tc.name, err.Error())
			}
		}
	}
	assertAIBlocked("pre-consent")

	// 4. Grant AI consent and run billing sync + real AI RPCs + encrypted workers.
	grantReq := connect.NewRequest(&reflectionreadv1.RecordAiConsentRequest{ConsentVersion: "2026-12-v1"})
	grantReq.Header().Set("Authorization", authHeader)
	if _, err := meClient.RecordAiConsent(ctx, grantReq); err != nil {
		t.Fatalf("RecordAiConsent: %v", err)
	}

	syncBillReq := connect.NewRequest(&reflectionreadv1.SyncBillingRequest{})
	syncBillReq.Header().Set("Authorization", authHeader)
	if _, err := billingClient.SyncBilling(ctx, syncBillReq); err != nil {
		t.Fatalf("SyncBilling: %v", err)
	}

	// Deliver a RevenueCat webhook over HTTP so iap_events is populated before ExportMyData and DeleteMe.
	webhookEventAtMs := clock().UnixMilli()
	webhookExpiryMs := clock().Add(30 * 24 * time.Hour).UnixMilli()
	webhookBody, err := json.Marshal(billing.WebhookRequest{
		APIVersion: "1.0",
		Event: &billing.WebhookEvent{
			ID:                "evt-gdpr-e2e-" + uuid.NewV7().String(),
			Type:              "INITIAL_PURCHASE",
			AppUserID:         userID.String(),
			OriginalAppUserID: "rc-orig-secret-do-not-export",
			EntitlementIDs:    []string{"reflection_read_pro"},
			EventTimestampMs:  &webhookEventAtMs,
			ExpirationAtMs:    &webhookExpiryMs,
		},
	})
	if err != nil {
		t.Fatalf("marshal revenuecat webhook: %v", err)
	}
	webhookReq, err := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+"/v1/webhooks/revenuecat", bytes.NewReader(webhookBody))
	if err != nil {
		t.Fatalf("build webhook request: %v", err)
	}
	webhookReq.Header.Set("Authorization", "Bearer "+rcWebhookSecret)
	webhookReq.Header.Set("Content-Type", "application/json")
	webhookResp, err := httpClient.Do(webhookReq)
	if err != nil {
		t.Fatalf("POST /v1/webhooks/revenuecat: %v", err)
	}
	_ = webhookResp.Body.Close()
	if webhookResp.StatusCode != http.StatusOK {
		t.Fatalf("webhook status = %d, want 200", webhookResp.StatusCode)
	}

	suggestReq := connect.NewRequest(&reflectionreadv1.SuggestSkillsRequest{Title: "Thinking in Systems", Author: "Donella Meadows"})
	suggestReq.Header().Set("Authorization", authHeader)
	if _, err := bookClient.SuggestSkills(ctx, suggestReq); err != nil {
		t.Fatalf("SuggestSkills after consent: %v", err)
	}

	enqReq := connect.NewRequest(&reflectionreadv1.EnqueueNoteTranscriptionRequest{NoteId: voiceNoteID.String()})
	enqReq.Header().Set("Authorization", authHeader)
	if _, err := libClient.EnqueueNoteTranscription(ctx, enqReq); err != nil {
		t.Fatalf("EnqueueNoteTranscription after consent: %v", err)
	}
	transcribeWorker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
		Pool:           pool,
		Objects:        mediaStore,
		Transcriber:    recordingTranscriber{transcript: secretVoiceTxt},
		EnvelopeCipher: envCipher,
		Now:            clock,
	})
	if err := transcribeWorker.Handle(ctx, &tasks.TranscribeTaskPayload{
		UserID:         userID.String(),
		NoteID:         voiceNoteID.String(),
		IdempotencyKey: "transcribe:" + voiceNoteID.String() + ":1",
	}, 0); err != nil {
		t.Fatalf("TranscribeWorker: %v", err)
	}

	genRefReq := connect.NewRequest(&reflectionreadv1.GenerateBookReflectionRequest{UserBookId: bookID.String()})
	genRefReq.Header().Set("Authorization", authHeader)
	genRefResp, err := libClient.GenerateBookReflection(ctx, genRefReq)
	if err != nil {
		t.Fatalf("GenerateBookReflection: %v", err)
	}
	reflectWorker := tasks.NewReflectWorker(&tasks.ReflectWorkerConfig{
		Pool: pool,
		Reflector: &recordingReflector{
			result: tasks.ReflectResult{
				WhatStayed:          "Leverage points stayed with me.",
				WhereStuck:          "Feedback delays in large teams.",
				AhaMoments:          "Mental models shape system structure.",
				PersonalConnections: "Applies to compiler reviews.",
				SuggestedActions:    []string{secretAction},
				SummaryShort:        secretSummary,
			},
		},
		EnvelopeCipher: envCipher,
		Now:            clock,
	})
	if err := reflectWorker.Handle(ctx, &tasks.ReflectTaskPayload{
		UserID:         userID.String(),
		UserBookID:     bookID.String(),
		ReflectionID:   genRefResp.Msg.GetReflection().GetId(),
		IdempotencyKey: "reflect:" + genRefResp.Msg.GetReflection().GetId(),
	}, 0); err != nil {
		t.Fatalf("ReflectWorker: %v", err)
	}

	refInsReq := connect.NewRequest(&reflectionreadv1.RefreshInsightsRequest{Period: reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR})
	refInsReq.Header().Set("Authorization", authHeader)
	refInsResp, err := insightClient.RefreshInsights(ctx, refInsReq)
	if err != nil {
		t.Fatalf("RefreshInsights: %v", err)
	}
	insightWorker := tasks.NewInsightWorker(&tasks.InsightWorkerConfig{
		Pool: pool,
		Generator: &recordingInsightGenerator{
			result: tasks.InsightResult{KeyInsight: secretInsight},
		},
		EnvelopeCipher: envCipher,
		Now:            clock,
	})
	if err := insightWorker.Handle(ctx, &tasks.InsightTaskPayload{
		UserID:         userID.String(),
		SnapshotID:     refInsResp.Msg.GetSnapshot().GetId(),
		Period:         "year",
		IdempotencyKey: "insight:" + refInsResp.Msg.GetSnapshot().GetId() + ":1",
	}, 0); err != nil {
		t.Fatalf("InsightWorker: %v", err)
	}

	// Verify PullDelta returns decrypted data over HTTP/gRPC.
	deltaReq := connect.NewRequest(&reflectionreadv1.PullDeltaRequest{Cursor: 0, Limit: 200})
	deltaReq.Header().Set("Authorization", authHeader)
	deltaResp, err := syncClient.PullDelta(ctx, deltaReq)
	if err != nil {
		t.Fatalf("PullDelta: %v", err)
	}
	if deltaResp.Msg.GetProfile().GetDisplayName() != secretName || len(deltaResp.Msg.GetNotes()) != 2 {
		t.Fatalf("PullDelta returned unexpected profile or notes count")
	}

	// Snapshot raw encrypted text note ciphertext for post-DeleteMe crypto-shredding check.
	var snapshottedNoteCiphertext string
	if err := db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, "SELECT content FROM notes WHERE id = $1", textNoteID.String()).Scan(&snapshottedNoteCiphertext)
	}); err != nil {
		t.Fatalf("snapshot raw note ciphertext: %v", err)
	}
	if !strings.HasPrefix(snapshottedNoteCiphertext, "enc:v1:") || strings.Contains(snapshottedNoteCiphertext, secretTextNote) {
		t.Fatalf("raw note ciphertext = %q, want enc:v1: without plaintext", snapshottedNoteCiphertext)
	}

	// 5. ExportMyData over gRPC returns decrypted archive with signed media URLs and zero secret leaks.
	exportReq := connect.NewRequest(&reflectionreadv1.ExportMyDataRequest{})
	exportReq.Header().Set("Authorization", authHeader)
	exportResp, err := meClient.ExportMyData(ctx, exportReq)
	if err != nil {
		t.Fatalf("ExportMyData: %v", err)
	}
	rawExport := string(exportResp.Msg.GetJsonData())
	for _, secret := range []string{"enc:v1:", "_enc_v1", appleRefreshSecret, appleSub, "rc-orig-secret-do-not-export", "wrapped_dek", "cost_micros"} {
		if strings.Contains(rawExport, secret) {
			t.Fatalf("ExportMyData leaked forbidden marker %q", secret)
		}
	}
	for _, want := range []string{
		secretName,
		secretEmail,
		secretRole,
		secretBio,
		secretTextNote,
		secretVoiceTxt,
		"Leverage points stayed with me.",
		"Feedback delays in large teams.",
		secretSummary,
		secretAction,
		secretInsight,
		"https://storage.example/get/" + avatarKey,
		"https://storage.example/get/" + coverKey,
		"https://storage.example/get/" + audioKey,
	} {
		if !strings.Contains(rawExport, want) {
			t.Fatalf("ExportMyData missing expected value %q", want)
		}
	}

	// 6. RevokeAiConsent immediately blocks all 4 real AI RPCs while non-AI writes and ExportMyData continue working.
	advanceClock(time.Minute)
	revokeReq := connect.NewRequest(&reflectionreadv1.RevokeAiConsentRequest{})
	revokeReq.Header().Set("Authorization", authHeader)
	revokeResp, err := meClient.RevokeAiConsent(ctx, revokeReq)
	if err != nil {
		t.Fatalf("RevokeAiConsent: %v", err)
	}
	if revokeResp.Msg.GetProfile().GetAiConsentAt() != nil {
		t.Fatalf("ai_consent_at after RevokeAiConsent = %v, want nil", revokeResp.Msg.GetProfile().GetAiConsentAt())
	}
	assertAIBlocked("post-revoke")

	postRevokeNoteID := uuid.NewV7()
	postRevokeNoteReq := connect.NewRequest(&reflectionreadv1.CreateTextNoteRequest{
		Id:         postRevokeNoteID.String(),
		UserBookId: bookID.String(),
		Content:    "Non-AI text note created after revoking AI consent.",
	})
	postRevokeNoteReq.Header().Set("Authorization", authHeader)
	if _, err := libClient.CreateTextNote(ctx, postRevokeNoteReq); err != nil {
		t.Fatalf("CreateTextNote after RevokeAiConsent failed: %v", err)
	}

	exportAfterRevokeReq := connect.NewRequest(&reflectionreadv1.ExportMyDataRequest{})
	exportAfterRevokeReq.Header().Set("Authorization", authHeader)
	exportAfterRevokeResp, err := meClient.ExportMyData(ctx, exportAfterRevokeReq)
	if err != nil {
		t.Fatalf("ExportMyData after revoke: %v", err)
	}
	var exportDoc struct {
		ConsentHistory []struct {
			Action string `json:"action"`
		} `json:"consent_history"`
	}
	if err := json.Unmarshal(exportAfterRevokeResp.Msg.GetJsonData(), &exportDoc); err != nil {
		t.Fatalf("unmarshal export after revoke: %v", err)
	}
	if len(exportDoc.ConsentHistory) != 2 || exportDoc.ConsentHistory[0].Action != "granted" || exportDoc.ConsentHistory[1].Action != "revoked" {
		t.Fatalf("consent_history = %+v, want [granted, revoked]", exportDoc.ConsentHistory)
	}

	// 7. Confirm every tenant table is populated before DeleteMe, then delete and verify full cascade + crypto-shredding.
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
	err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
		for _, tbl := range allTenantTables {
			var count int
			if err := tx.QueryRow(ctx, "SELECT count(*) FROM "+tbl).Scan(&count); err != nil {
				return err
			}
			if count == 0 {
				t.Fatalf("table %s count before DeleteMe = 0, want > 0", tbl)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatalf("verify pre-DeleteMe tenant rows: %v", err)
	}

	delReq := connect.NewRequest(&reflectionreadv1.DeleteMeRequest{})
	delReq.Header().Set("Authorization", authHeader)
	if _, err := meClient.DeleteMe(ctx, delReq); err != nil {
		t.Fatalf("DeleteMe: %v", err)
	}

	appleMu.Lock()
	gotRevoked := slices.Clone(revokedTokens)
	appleMu.Unlock()
	if !slices.Equal(gotRevoked, []string{appleRefreshSecret}) {
		t.Fatalf("revoked Apple tokens = %v, want [%s]", gotRevoked, appleRefreshSecret)
	}
	rcMu.Lock()
	gotDeletedRC := slices.Clone(deletedRCCustomers)
	rcMu.Unlock()
	if !slices.Equal(gotDeletedRC, []string{userID.String()}) {
		t.Fatalf("deleted RevenueCat customers = %v, want [%s]", gotDeletedRC, userID.String())
	}
	if gotPrefixes := mediaStore.prefixes(); !slices.Equal(gotPrefixes, []string{"users/" + userID.String() + "/"}) {
		t.Fatalf("deleted media prefixes = %v, want [users/%s/]", gotPrefixes, userID.String())
	}

	err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
		for _, tbl := range allTenantTables {
			var count int
			if err := tx.QueryRow(ctx, "SELECT count(*) FROM "+tbl).Scan(&count); err != nil {
				return err
			}
			if count != 0 {
				t.Fatalf("table %s count after DeleteMe = %d, want 0", tbl, count)
			}
		}
		_, decErr := envCipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "notes", textNoteID.String(), "content"), snapshottedNoteCiphertext)
		return decErr
	})
	if !errors.Is(err, envelope.ErrKeyNotFound) {
		t.Fatalf("decrypt snapshotted ciphertext after DeleteMe = %v, want ErrKeyNotFound", err)
	}

	// Old JWT must now fail closed on GetMe and ExportMyData.
	getMeReq := connect.NewRequest(&reflectionreadv1.GetMeRequest{})
	getMeReq.Header().Set("Authorization", authHeader)
	if _, err := meClient.GetMe(ctx, getMeReq); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("GetMe after DeleteMe code = %v, want CodeNotFound", connect.CodeOf(err))
	}
	postDelExportReq := connect.NewRequest(&reflectionreadv1.ExportMyDataRequest{})
	postDelExportReq.Header().Set("Authorization", authHeader)
	if _, err := meClient.ExportMyData(ctx, postDelExportReq); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("ExportMyData after DeleteMe code = %v, want CodeNotFound", connect.CodeOf(err))
	}
}
