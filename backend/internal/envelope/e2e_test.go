package envelope_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/billing"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
	"github.com/rustatian/reflection_read/backend/internal/insights"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/me"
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
