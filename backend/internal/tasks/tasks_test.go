package tasks_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"encoding/base64"
	"encoding/json/v2"
	"errors"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"uuid"

	"cloud.google.com/go/cloudtasks/apiv2/cloudtaskspb"
	"github.com/golang-jwt/jwt/v5"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/api/option"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/media"
	"github.com/rustatian/reflection_read/backend/internal/server"
	"github.com/rustatian/reflection_read/backend/internal/tasks"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	testInvokerEmail   = "reflection-read-tasks-invoker@reflection-read.iam.gserviceaccount.com"
	testAudience       = "https://reflection-read-api-isx25dxi2a-ez.a.run.app"
	testBucket         = "reflection-read-user-media"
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

type fakeCloudTasksServer struct {
	cloudtaskspb.UnimplementedCloudTasksServer
	mu       sync.Mutex
	requests []*cloudtaskspb.CreateTaskRequest
	err      error
}

func (f *fakeCloudTasksServer) CreateTask(_ context.Context, req *cloudtaskspb.CreateTaskRequest) (*cloudtaskspb.Task, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return nil, f.err
	}
	f.requests = append(f.requests, req)
	return &cloudtaskspb.Task{Name: req.GetParent() + "/tasks/task-1"}, nil
}

func TestCloudTasksEnqueuer(t *testing.T) {
	t.Parallel()

	var lc net.ListenConfig
	lis, err := lc.Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen fake cloud tasks: %v", err)
	}
	fakeSrv := new(fakeCloudTasksServer)
	grpcSrv := grpc.NewServer()
	cloudtaskspb.RegisterCloudTasksServer(grpcSrv, fakeSrv)
	go func() { _ = grpcSrv.Serve(lis) }()
	t.Cleanup(grpcSrv.Stop)

	enqueuer, err := tasks.NewCloudTasksEnqueuer(t.Context(), &tasks.CloudTasksConfig{
		Project:      "reflection-read",
		Location:     "europe-west1",
		Queue:        "reflection-jobs",
		TargetURL:    testAudience,
		InvokerEmail: testInvokerEmail,
		ClientOptions: []option.ClientOption{
			option.WithEndpoint(lis.Addr().String()),
			option.WithoutAuthentication(),
			option.WithGRPCDialOption(grpc.WithTransportCredentials(insecure.NewCredentials())),
		},
	})
	if err != nil {
		t.Fatalf("NewCloudTasksEnqueuer: %v", err)
	}
	t.Cleanup(func() { _ = enqueuer.Close() })

	userID := uuid.NewV7()
	noteID := uuid.NewV7()
	idemKey := "transcribe:" + noteID.String() + ":42"

	if err := enqueuer.EnqueueTranscribe(t.Context(), userID, noteID, idemKey); err != nil {
		t.Fatalf("EnqueueTranscribe: %v", err)
	}

	fakeSrv.mu.Lock()
	defer fakeSrv.mu.Unlock()
	if len(fakeSrv.requests) != 1 {
		t.Fatalf("CreateTask calls = %d, want 1", len(fakeSrv.requests))
	}

	req := fakeSrv.requests[0]
	wantParent := "projects/reflection-read/locations/europe-west1/queues/reflection-jobs"
	if req.GetParent() != wantParent {
		t.Fatalf("parent = %q, want %q", req.GetParent(), wantParent)
	}

	httpReq := req.GetTask().GetHttpRequest()
	if httpReq.GetHttpMethod() != cloudtaskspb.HttpMethod_POST {
		t.Fatalf("http method = %v, want POST", httpReq.GetHttpMethod())
	}
	if httpReq.GetUrl() != testAudience+"/internal/tasks/transcribe" {
		t.Fatalf("target url = %q, want %q", httpReq.GetUrl(), testAudience+"/internal/tasks/transcribe")
	}
	if httpReq.GetHeaders()["Content-Type"] != "application/json" {
		t.Fatalf("Content-Type = %q, want application/json", httpReq.GetHeaders()["Content-Type"])
	}
	oidcToken := httpReq.GetOidcToken()
	if oidcToken.GetServiceAccountEmail() != testInvokerEmail || oidcToken.GetAudience() != testAudience {
		t.Fatalf("oidc token = (%q, %q), want (%q, %q)", oidcToken.GetServiceAccountEmail(), oidcToken.GetAudience(), testInvokerEmail, testAudience)
	}

	var payload tasks.TranscribeTaskPayload
	if err := json.Unmarshal(httpReq.GetBody(), &payload); err != nil {
		t.Fatalf("unmarshal task body: %v", err)
	}
	if payload.UserID != userID.String() || payload.NoteID != noteID.String() || payload.IdempotencyKey != idemKey {
		t.Fatalf("payload = %+v, want (%s, %s, %s)", payload, userID, noteID, idemKey)
	}
}

func TestGoogleOIDCVerifierAndHTTPAuth(t *testing.T) {
	t.Parallel()

	privKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate rsa key: %v", err)
	}
	otherKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate other rsa key: %v", err)
	}

	const keyID = "google-test-kid-1"
	var failJWKS atomic.Bool
	jwksSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if failJWKS.Load() {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		jwks := map[string]any{
			"keys": []map[string]any{
				{
					"kty": "RSA",
					"alg": "RS256",
					"use": "sig",
					"kid": keyID,
					"n":   base64.RawURLEncoding.EncodeToString(privKey.N.Bytes()),
					"e":   base64.RawURLEncoding.EncodeToString(big.NewInt(int64(privKey.E)).Bytes()),
				},
			},
		}
		body, _ := json.Marshal(jwks)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(body)
	}))
	t.Cleanup(jwksSrv.Close)

	signToken := func(t *testing.T, key *rsa.PrivateKey, claims jwt.MapClaims) string {
		t.Helper()
		tok := jwt.NewWithClaims(jwt.SigningMethodRS256, claims)
		tok.Header["kid"] = keyID
		signed, signErr := tok.SignedString(key)
		if signErr != nil {
			t.Fatalf("sign jwt: %v", signErr)
		}
		return signed
	}

	now := time.Now().UTC()
	verifier := tasks.NewGoogleOIDCVerifier(t.Context(), &tasks.OIDCVerifierConfig{
		Issuer:        "https://accounts.google.com",
		JWKSURL:       jwksSrv.URL,
		Audience:      testAudience,
		ExpectedEmail: testInvokerEmail,
		HTTPClient:    jwksSrv.Client(),
	})

	h := server.NewHandler(nil, func(mux *http.ServeMux) {
		tasks.RegisterTranscribeRoute(mux, verifier, nil, func(context.Context, *tasks.TranscribeTaskPayload, int) error {
			return nil
		})
	})
	ts := httptest.NewServer(h)
	t.Cleanup(ts.Close)

	validBody, _ := json.Marshal(tasks.TranscribeTaskPayload{
		UserID:         uuid.NewV7().String(),
		NoteID:         uuid.NewV7().String(),
		IdempotencyKey: "transcribe:key-1",
	})

	validJWT := signToken(t, privKey, jwt.MapClaims{
		"iss":            "https://accounts.google.com",
		"aud":            testAudience,
		"sub":            "1234567890",
		"email":          testInvokerEmail,
		"email_verified": true,
		"iat":            now.Add(-time.Minute).Unix(),
		"exp":            now.Add(10 * time.Minute).Unix(),
	})

	tests := []struct {
		name       string
		method     string
		authHeader string
		body       []byte
		wantStatus int
		wantCode   string
	}{
		{
			name:       "accepts valid Cloud Tasks OIDC token and valid payload",
			method:     http.MethodPost,
			authHeader: "Bearer " + validJWT,
			body:       validBody,
			wantStatus: http.StatusNoContent,
		},
		{
			name:       "rejects non-POST HTTP method with 405 method_not_allowed",
			method:     http.MethodGet,
			authHeader: "Bearer " + validJWT,
			wantStatus: http.StatusMethodNotAllowed,
			wantCode:   "method_not_allowed",
		},
		{
			name:       "rejects missing Authorization header with 401 unauthorized",
			method:     http.MethodPost,
			body:       validBody,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:   "rejects token signed by unknown key with 401 unauthorized",
			method: http.MethodPost,
			authHeader: "Bearer " + signToken(t, otherKey, jwt.MapClaims{
				"iss":            "https://accounts.google.com",
				"aud":            testAudience,
				"email":          testInvokerEmail,
				"email_verified": true,
				"exp":            now.Add(10 * time.Minute).Unix(),
			}),
			body:       validBody,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:   "rejects expired token with 401 unauthorized",
			method: http.MethodPost,
			authHeader: "Bearer " + signToken(t, privKey, jwt.MapClaims{
				"iss":            "https://accounts.google.com",
				"aud":            testAudience,
				"email":          testInvokerEmail,
				"email_verified": true,
				"exp":            now.Add(-time.Minute).Unix(),
			}),
			body:       validBody,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:   "rejects wrong audience with 401 unauthorized",
			method: http.MethodPost,
			authHeader: "Bearer " + signToken(t, privKey, jwt.MapClaims{
				"iss":            "https://accounts.google.com",
				"aud":            "https://other-service.a.run.app",
				"email":          testInvokerEmail,
				"email_verified": true,
				"exp":            now.Add(10 * time.Minute).Unix(),
			}),
			body:       validBody,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:   "rejects wrong service account email with 403 forbidden",
			method: http.MethodPost,
			authHeader: "Bearer " + signToken(t, privKey, jwt.MapClaims{
				"iss":            "https://accounts.google.com",
				"aud":            testAudience,
				"email":          "someone-else@reflection-read.iam.gserviceaccount.com",
				"email_verified": true,
				"exp":            now.Add(10 * time.Minute).Unix(),
			}),
			body:       validBody,
			wantStatus: http.StatusForbidden,
			wantCode:   "forbidden",
		},
		{
			name:   "rejects unverified email claim with 403 forbidden",
			method: http.MethodPost,
			authHeader: "Bearer " + signToken(t, privKey, jwt.MapClaims{
				"iss":            "https://accounts.google.com",
				"aud":            testAudience,
				"email":          testInvokerEmail,
				"email_verified": false,
				"exp":            now.Add(10 * time.Minute).Unix(),
			}),
			body:       validBody,
			wantStatus: http.StatusForbidden,
			wantCode:   "forbidden",
		},
		{
			name:       "rejects unknown JSON fields with 400 validation_error",
			method:     http.MethodPost,
			authHeader: "Bearer " + validJWT,
			body:       []byte(`{"user_id":"` + uuid.NewV7().String() + `","note_id":"` + uuid.NewV7().String() + `","idempotency_key":"k1","extra":true}`),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:   "rejects wrong issuer with 401 unauthorized",
			method: http.MethodPost,
			authHeader: "Bearer " + signToken(t, privKey, jwt.MapClaims{
				"iss":            "https://evil.example.com",
				"aud":            testAudience,
				"email":          testInvokerEmail,
				"email_verified": true,
				"exp":            now.Add(10 * time.Minute).Unix(),
			}),
			body:       validBody,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:   "rejects missing email claim with 401 unauthorized",
			method: http.MethodPost,
			authHeader: "Bearer " + signToken(t, privKey, jwt.MapClaims{
				"iss":            "https://accounts.google.com",
				"aud":            testAudience,
				"email_verified": true,
				"exp":            now.Add(10 * time.Minute).Unix(),
			}),
			body:       validBody,
			wantStatus: http.StatusUnauthorized,
			wantCode:   "unauthorized",
		},
		{
			name:       "rejects oversized body (> 64 KiB) with 400 validation_error",
			method:     http.MethodPost,
			authHeader: "Bearer " + validJWT,
			body:       bytes.Repeat([]byte("a"), 70<<10),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "rejects UUIDv4 note_id with 400 validation_error",
			method:     http.MethodPost,
			authHeader: "Bearer " + validJWT,
			body:       []byte(`{"user_id":"` + uuid.NewV7().String() + `","note_id":"` + uuid.New().String() + `","idempotency_key":"k1"}`),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			req, err := http.NewRequestWithContext(t.Context(), tc.method, ts.URL+"/internal/tasks/transcribe", bytes.NewReader(tc.body))
			if err != nil {
				t.Fatalf("new request: %v", err)
			}
			if tc.authHeader != "" {
				req.Header.Set("Authorization", tc.authHeader)
			}
			req.Header.Set("Content-Type", "application/json")

			resp, err := ts.Client().Do(req)
			if err != nil {
				t.Fatalf("http do: %v", err)
			}
			defer func() { _ = resp.Body.Close() }()

			if resp.StatusCode != tc.wantStatus {
				raw, _ := io.ReadAll(resp.Body)
				t.Fatalf("status = %d, want %d (body: %s)", resp.StatusCode, tc.wantStatus, string(raw))
			}
			if tc.wantCode != "" {
				var errResp struct {
					Error struct {
						Code    string `json:"code"`
						Message string `json:"message"`
					} `json:"error"`
				}
				raw, _ := io.ReadAll(resp.Body)
				if err := json.Unmarshal(raw, &errResp); err != nil {
					t.Fatalf("decode error response %q: %v", string(raw), err)
				}
				if errResp.Error.Code != tc.wantCode {
					t.Fatalf("error.code = %q, want %q", errResp.Error.Code, tc.wantCode)
				}
			}
		})
	}

	t.Run("returns 503 service_unavailable when Google JWKS returns HTTP 500 on cold verifier", func(t *testing.T) {
		failJWKS.Store(true)
		t.Cleanup(func() { failJWKS.Store(false) })

		coldVerifier := tasks.NewGoogleOIDCVerifier(t.Context(), &tasks.OIDCVerifierConfig{
			Issuer:        "https://accounts.google.com",
			JWKSURL:       jwksSrv.URL,
			Audience:      testAudience,
			ExpectedEmail: testInvokerEmail,
			HTTPClient:    jwksSrv.Client(),
		})
		coldHandler := server.NewHandler(nil, func(mux *http.ServeMux) {
			tasks.RegisterTranscribeRoute(mux, coldVerifier, nil, func(context.Context, *tasks.TranscribeTaskPayload, int) error {
				return nil
			})
		})
		coldTS := httptest.NewServer(coldHandler)
		t.Cleanup(coldTS.Close)

		req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, coldTS.URL+"/internal/tasks/transcribe", bytes.NewReader(validBody))
		if err != nil {
			t.Fatalf("new request: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+validJWT)
		req.Header.Set("Content-Type", "application/json")

		resp, err := coldTS.Client().Do(req)
		if err != nil {
			t.Fatalf("http do: %v", err)
		}
		defer func() { _ = resp.Body.Close() }()

		if resp.StatusCode != http.StatusServiceUnavailable {
			raw, _ := io.ReadAll(resp.Body)
			t.Fatalf("status = %d, want 503 (body: %s)", resp.StatusCode, string(raw))
		}
	})
}

func TestGeminiTranscriberZeroCopyURI(t *testing.T) {
	t.Parallel()

	var (
		capturedPath string
		capturedBody []byte
	)
	fakeVertex := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedPath = r.URL.Path
		capturedBody, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"candidates": [{
				"content": {
					"role": "model",
					"parts": [{"text": "The main takeaway was focusing on leverage points."}]
				}
			}],
			"usageMetadata": {
				"promptTokenCount": 1400,
				"candidatesTokenCount": 42
			}
		}`))
	}))
	t.Cleanup(fakeVertex.Close)

	transcriber, err := tasks.NewGeminiTranscriber(t.Context(), &tasks.GeminiTranscribeConfig{
		Project:    "reflection-read",
		Location:   "global",
		Model:      tasks.DefaultTranscribeModel,
		BaseURL:    fakeVertex.URL,
		HTTPClient: fakeVertex.Client(),
	})
	if err != nil {
		t.Fatalf("NewGeminiTranscriber: %v", err)
	}

	gcsURI := "gs://reflection-read-user-media/users/" + uuid.NewV7().String() + "/audio/" + uuid.NewV7().String() + ".m4a"
	out, err := transcriber.Transcribe(t.Context(), &tasks.TranscribeInput{
		AudioGCSURI: gcsURI,
		BookTitle:   "Thinking in Systems",
		BookAuthor:  "Donella Meadows",
	})
	if err != nil {
		t.Fatalf("Transcribe: %v", err)
	}

	if !strings.Contains(capturedPath, "locations/global") || !strings.Contains(capturedPath, "gemini-4-hydrogen") {
		t.Fatalf("request path = %q, want locations/global and gemini-4-hydrogen", capturedPath)
	}
	bodyStr := string(capturedBody)
	if !strings.Contains(bodyStr, gcsURI) || !strings.Contains(bodyStr, `"audio/mp4"`) {
		t.Fatalf("request body missing zero-copy gs:// URI or audio/mp4 MIME: %s", bodyStr)
	}
	if !strings.Contains(bodyStr, "Thinking in Systems") || !strings.Contains(bodyStr, "Donella Meadows") {
		t.Fatalf("request body missing book title/author context: %s", bodyStr)
	}
	if out.Transcript != "The main takeaway was focusing on leverage points." {
		t.Fatalf("transcript = %q", out.Transcript)
	}
	if out.Model != tasks.DefaultTranscribeModel || out.InputTokens != 1400 || out.OutputTokens != 42 || out.CostMicros <= 0 {
		t.Fatalf("unexpected accounting: %+v", out)
	}
}

type fakeObjectInspector struct {
	bucket string
	sizes  map[string]int64
	errs   map[string]error
}

func (f *fakeObjectInspector) Bucket() string { return f.bucket }

func (f *fakeObjectInspector) ObjectSize(_ context.Context, objectKey string) (int64, error) {
	if err := f.errs[objectKey]; err != nil {
		return 0, err
	}
	size, ok := f.sizes[objectKey]
	if !ok {
		return 0, media.ErrObjectNotFound
	}
	return size, nil
}

type fakeTranscriber struct {
	calls atomic.Int32
	fn    func(ctx context.Context, input *tasks.TranscribeInput) (*tasks.TranscribeResult, error)
}

func (f *fakeTranscriber) Transcribe(ctx context.Context, input *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
	f.calls.Add(1)
	return f.fn(ctx, input)
}

type passthroughOIDC struct{}

func (passthroughOIDC) Verify(_ context.Context, _ string) error { return nil }

func TestTranscribeWorkerEndToEndIdempotencyGuardsAndRedaction(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()
	now := time.Date(2026, 6, 15, 12, 0, 0, 0, time.UTC)

	seedVoiceNote := func(t *testing.T, status string, durationSec int32) (uuid.UUID, uuid.UUID, string) {
		t.Helper()
		userID := uuid.NewV7()
		bookID := uuid.NewV7()
		noteID := uuid.NewV7()
		audioKey := "users/" + userID.String() + "/audio/" + noteID.String() + ".m4a"

		err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx,
				"INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Voice Reader', $2)",
				userID.String(), now,
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				"INSERT INTO entitlements (user_id, tier, status) VALUES ($1, 'free', 'active')",
				userID.String(),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				"INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Deep Work', 'Cal Newport', 'reading')",
				bookID.String(), userID.String(),
			); err != nil {
				return err
			}
			_, err := tx.Exec(ctx,
				`INSERT INTO notes (id, user_id, user_book_id, kind, content, audio_gcs_key, audio_duration_sec, audio_size_bytes, waveform_peaks, transcription_status)
				 VALUES ($1, $2, $3, 'voice', '', $4, $5, 120000, ARRAY[0.2, 0.8]::real[], $6)`,
				noteID.String(), userID.String(), bookID.String(), audioKey, durationSec, status,
			)
			return err
		})
		if err != nil {
			t.Fatalf("seed voice note: %v", err)
		}
		t.Cleanup(func() {
			cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanCtx, pool, userID, func(tx pgx.Tx) error {
				_, err := tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", userID.String())
				return err
			})
		})
		return userID, noteID, audioKey
	}

	t.Run("persists transcript, writes usage_ledger, redacts logs, and ignores duplicate deliveries", func(t *testing.T) {
		userID, noteID, audioKey := seedVoiceNote(t, "processing", 95)

		secretTranscript := "PRIVATE-TRANSCRIPT-CONTENT-DO-NOT-LOG-99123"
		objects := &fakeObjectInspector{
			bucket: testBucket,
			sizes:  map[string]int64{audioKey: 450000},
		}
		transcriber := &fakeTranscriber{
			fn: func(_ context.Context, in *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
				wantURI := "gs://" + testBucket + "/" + audioKey
				if in.AudioGCSURI != wantURI {
					t.Errorf("AudioGCSURI = %q, want %q", in.AudioGCSURI, wantURI)
				}
				if in.BookTitle != "Deep Work" || in.BookAuthor != "Cal Newport" {
					t.Errorf("book context = (%q, %q)", in.BookTitle, in.BookAuthor)
				}
				return &tasks.TranscribeResult{
					Transcript:   secretTranscript,
					Model:        tasks.DefaultTranscribeModel,
					InputTokens:  900,
					OutputTokens: 35,
					CostMicros:   1250,
				}, nil
			},
		}

		var logBuf bytes.Buffer
		logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
		worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
			Pool:        pool,
			Objects:     objects,
			Transcriber: transcriber,
			Now:         func() time.Time { return now },
			Logger:      logger,
		})

		h := server.NewHandler(nil, func(mux *http.ServeMux) {
			tasks.RegisterTranscribeRoute(mux, passthroughOIDC{}, logger, worker.Handle)
		})
		ts := httptest.NewServer(h)
		t.Cleanup(ts.Close)

		payloadBytes, _ := json.Marshal(tasks.TranscribeTaskPayload{
			UserID:         userID.String(),
			NoteID:         noteID.String(),
			IdempotencyKey: "transcribe:" + noteID.String() + ":1",
		})

		// First delivery completes transcription.
		req1, _ := http.NewRequestWithContext(ctx, http.MethodPost, ts.URL+"/internal/tasks/transcribe", bytes.NewReader(payloadBytes))
		req1.Header.Set("Authorization", "Bearer dummy")
		resp1, err := ts.Client().Do(req1)
		if err != nil {
			t.Fatalf("first task delivery: %v", err)
		}
		_ = resp1.Body.Close()
		if resp1.StatusCode != http.StatusNoContent {
			t.Fatalf("first delivery status = %d, want 204", resp1.StatusCode)
		}

		// User edits the transcript; a duplicate task delivery must not call Gemini or clobber the user's edit.
		err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(ctx, "UPDATE notes SET content = 'User edited transcript' WHERE id = $1", noteID.String())
			return execErr
		})
		if err != nil {
			t.Fatalf("edit transcript: %v", err)
		}

		req2, _ := http.NewRequestWithContext(ctx, http.MethodPost, ts.URL+"/internal/tasks/transcribe", bytes.NewReader(payloadBytes))
		req2.Header.Set("Authorization", "Bearer dummy")
		resp2, err := ts.Client().Do(req2)
		if err != nil {
			t.Fatalf("duplicate task delivery: %v", err)
		}
		_ = resp2.Body.Close()
		if resp2.StatusCode != http.StatusNoContent {
			t.Fatalf("duplicate delivery status = %d, want 204", resp2.StatusCode)
		}

		if got := transcriber.calls.Load(); got != 1 {
			t.Fatalf("Gemini calls = %d, want 1", got)
		}

		var (
			content     string
			status      string
			audioSize   int32
			ledgerCount int
			ledgerSec   int32
			ledgerCost  int64
		)
		err = db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if err := tx.QueryRow(ctx,
				"SELECT content, transcription_status, audio_size_bytes FROM notes WHERE id = $1",
				noteID.String(),
			).Scan(&content, &status, &audioSize); err != nil {
				return err
			}
			return tx.QueryRow(ctx,
				"SELECT count(*), COALESCE(SUM(audio_seconds), 0), COALESCE(SUM(cost_micros), 0) FROM usage_ledger WHERE operation = 'transcribe'",
			).Scan(&ledgerCount, &ledgerSec, &ledgerCost)
		})
		if err != nil {
			t.Fatalf("verify db state: %v", err)
		}
		if content != "User edited transcript" || status != "ready" || audioSize != 450000 {
			t.Fatalf("note = (%q, %q, %d), want edited content, ready, 450000", content, status, audioSize)
		}
		if ledgerCount != 1 || ledgerSec != 95 || ledgerCost != 1250 {
			t.Fatalf("usage_ledger = (count=%d, sec=%d, cost=%d), want (1, 95, 1250)", ledgerCount, ledgerSec, ledgerCost)
		}

		logs := logBuf.String()
		if strings.Contains(logs, secretTranscript) || strings.Contains(logs, "X-Goog-Signature") || strings.Contains(logs, "Deep Work") {
			t.Fatalf("structured logs leaked transcript or sensitive content: %s", logs)
		}
	})

	t.Run("rejects oversized or missing GCS object before calling Gemini and marks note failed", func(t *testing.T) {
		tests := []struct {
			name string
			size int64
			miss bool
		}{
			{name: "oversized audio (> 2 MiB)", size: library.MaxVoiceSizeBytes + 1},
			{name: "zero-byte audio upload", size: 0},
			{name: "missing GCS object", miss: true},
		}

		for _, tc := range tests {
			t.Run(tc.name, func(t *testing.T) {
				userID, noteID, audioKey := seedVoiceNote(t, "processing", 60)
				objects := &fakeObjectInspector{
					bucket: testBucket,
					sizes:  map[string]int64{},
				}
				if !tc.miss {
					objects.sizes[audioKey] = tc.size
				}
				transcriber := &fakeTranscriber{
					fn: func(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
						t.Fatal("Gemini must not be called for missing or oversized audio")
						return nil, nil
					},
				}
				worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
					Pool:        pool,
					Objects:     objects,
					Transcriber: transcriber,
					Now:         func() time.Time { return now },
				})

				err := worker.Handle(ctx, &tasks.TranscribeTaskPayload{
					UserID:         userID.String(),
					NoteID:         noteID.String(),
					IdempotencyKey: "transcribe:" + noteID.String() + ":1",
				}, 0)
				if err != nil {
					t.Fatalf("Handle permanent media error returned %v, want nil (ack task)", err)
				}
				if transcriber.calls.Load() != 0 {
					t.Fatalf("Gemini calls = %d, want 0", transcriber.calls.Load())
				}

				var status string
				var errMsg *string
				if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					return tx.QueryRow(ctx,
						"SELECT transcription_status, transcription_error FROM notes WHERE id = $1",
						noteID.String(),
					).Scan(&status, &errMsg)
				}); err != nil {
					t.Fatalf("read failed note: %v", err)
				}
				if status != "failed" || errMsg == nil || *errMsg == "" {
					t.Fatalf("note = (status=%q, err=%v), want failed with non-empty error", status, errMsg)
				}
			})
		}
	})

	t.Run("retries on transient Gemini error and marks failed on final Cloud Tasks retry attempt", func(t *testing.T) {
		userID, noteID, audioKey := seedVoiceNote(t, "processing", 40)
		objects := &fakeObjectInspector{
			bucket: testBucket,
			sizes:  map[string]int64{audioKey: 100000},
		}
		transcriber := &fakeTranscriber{
			fn: func(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
				return nil, errors.New("vertex ai transient 503")
			},
		}
		worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
			Pool:        pool,
			Objects:     objects,
			Transcriber: transcriber,
			MaxRetries:  4,
			Now:         func() time.Time { return now },
		})

		h := server.NewHandler(nil, func(mux *http.ServeMux) {
			tasks.RegisterTranscribeRoute(mux, passthroughOIDC{}, nil, worker.Handle)
		})
		ts := httptest.NewServer(h)
		t.Cleanup(ts.Close)

		payloadBytes, _ := json.Marshal(tasks.TranscribeTaskPayload{
			UserID:         userID.String(),
			NoteID:         noteID.String(),
			IdempotencyKey: "transcribe:" + noteID.String() + ":1",
		})

		// Retry 0: returns 503 and leaves note in processing.
		req0, _ := http.NewRequestWithContext(ctx, http.MethodPost, ts.URL+"/internal/tasks/transcribe", bytes.NewReader(payloadBytes))
		req0.Header.Set("Authorization", "Bearer dummy")
		req0.Header.Set("X-CloudTasks-TaskRetryCount", "0")
		resp0, err := ts.Client().Do(req0)
		if err != nil {
			t.Fatalf("retry 0 request: %v", err)
		}
		_ = resp0.Body.Close()
		if resp0.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("retry 0 status = %d, want 503", resp0.StatusCode)
		}

		var status string
		if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, "SELECT transcription_status FROM notes WHERE id = $1", noteID.String()).Scan(&status)
		}); err != nil || status != "processing" {
			t.Fatalf("status after retry 0 = %q (err=%v), want processing", status, err)
		}

		// Final retry (4): marks note failed and returns 503.
		req4, _ := http.NewRequestWithContext(ctx, http.MethodPost, ts.URL+"/internal/tasks/transcribe", bytes.NewReader(payloadBytes))
		req4.Header.Set("Authorization", "Bearer dummy")
		req4.Header.Set("X-CloudTasks-TaskRetryCount", "4")
		resp4, err := ts.Client().Do(req4)
		if err != nil {
			t.Fatalf("retry 4 request: %v", err)
		}
		_ = resp4.Body.Close()
		if resp4.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("retry 4 status = %d, want 503", resp4.StatusCode)
		}

		if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, "SELECT transcription_status FROM notes WHERE id = $1", noteID.String()).Scan(&status)
		}); err != nil || status != "failed" {
			t.Fatalf("status after final retry = %q (err=%v), want failed", status, err)
		}
	})

	t.Run("acknowledges soft-deleted note cleanly without calling Gemini", func(t *testing.T) {
		userID, noteID, audioKey := seedVoiceNote(t, "processing", 40)
		if err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, "UPDATE notes SET deleted_at = $2 WHERE id = $1", noteID.String(), now)
			return err
		}); err != nil {
			t.Fatalf("soft-delete note: %v", err)
		}

		transcriber := &fakeTranscriber{
			fn: func(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
				t.Fatal("Gemini must not be called for soft-deleted note")
				return nil, nil
			},
		}
		worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
			Pool:        pool,
			Objects:     &fakeObjectInspector{bucket: testBucket, sizes: map[string]int64{audioKey: 100000}},
			Transcriber: transcriber,
			Now:         func() time.Time { return now },
		})

		if err := worker.Handle(ctx, &tasks.TranscribeTaskPayload{
			UserID:         userID.String(),
			NoteID:         noteID.String(),
			IdempotencyKey: "transcribe:" + noteID.String() + ":1",
		}, 0); err != nil {
			t.Fatalf("Handle soft-deleted note returned %v, want nil", err)
		}
		if transcriber.calls.Load() != 0 {
			t.Fatalf("Gemini calls = %d, want 0", transcriber.calls.Load())
		}
	})

	t.Run("retries transient GCS ObjectSize error and marks failed on final attempt", func(t *testing.T) {
		userID, noteID, audioKey := seedVoiceNote(t, "processing", 40)
		objects := &fakeObjectInspector{
			bucket: testBucket,
			errs:   map[string]error{audioKey: errors.New("gcs grpc unavailable")},
		}
		transcriber := &fakeTranscriber{
			fn: func(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
				t.Fatal("Gemini must not be called when ObjectSize fails")
				return nil, nil
			},
		}
		worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
			Pool:        pool,
			Objects:     objects,
			Transcriber: transcriber,
			MaxRetries:  4,
			Now:         func() time.Time { return now },
		})
		payload := &tasks.TranscribeTaskPayload{
			UserID:         userID.String(),
			NoteID:         noteID.String(),
			IdempotencyKey: "transcribe:" + noteID.String() + ":1",
		}

		if err := worker.Handle(ctx, payload, 0); err == nil {
			t.Fatal("expected error on transient ObjectSize retry 0")
		}
		var status string
		if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, "SELECT transcription_status FROM notes WHERE id = $1", noteID.String()).Scan(&status)
		}); err != nil || status != "processing" {
			t.Fatalf("status after retry 0 = %q (err=%v), want processing", status, err)
		}

		if err := worker.Handle(ctx, payload, 4); err == nil {
			t.Fatal("expected error on transient ObjectSize retry 4")
		}
		if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, "SELECT transcription_status FROM notes WHERE id = $1", noteID.String()).Scan(&status)
		}); err != nil || status != "failed" {
			t.Fatalf("status after final retry = %q (err=%v), want failed", status, err)
		}
	})
}
