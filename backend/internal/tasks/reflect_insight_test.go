package tasks_test

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
	"uuid"

	"cloud.google.com/go/cloudtasks/apiv2/cloudtaskspb"
	"github.com/jackc/pgx/v5"
	"google.golang.org/api/option"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/server"
	"github.com/rustatian/reflection_read/backend/internal/tasks"
)

func TestCloudTasksEnqueuerReflectAndInsight(t *testing.T) {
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
	bookID := uuid.NewV7()
	reflectionID := uuid.NewV7()
	snapshotID := uuid.NewV7()

	if err := enqueuer.EnqueueReflect(t.Context(), userID, bookID, reflectionID, "reflect:"+reflectionID.String()); err != nil {
		t.Fatalf("EnqueueReflect: %v", err)
	}
	if err := enqueuer.EnqueueInsight(t.Context(), userID, snapshotID, "3m", "insight:"+snapshotID.String()+":12"); err != nil {
		t.Fatalf("EnqueueInsight: %v", err)
	}

	validationCases := []struct {
		name string
		call func() error
	}{
		{
			name: "EnqueueReflect rejects nil reflectionID",
			call: func() error { return enqueuer.EnqueueReflect(t.Context(), userID, bookID, uuid.Nil(), "reflect:k") },
		},
		{
			name: "EnqueueReflect rejects blank idempotency key",
			call: func() error { return enqueuer.EnqueueReflect(t.Context(), userID, bookID, reflectionID, "   ") },
		},
		{
			name: "EnqueueInsight rejects invalid period",
			call: func() error { return enqueuer.EnqueueInsight(t.Context(), userID, snapshotID, "week", "insight:k") },
		},
		{
			name: "EnqueueInsight rejects nil snapshotID",
			call: func() error { return enqueuer.EnqueueInsight(t.Context(), userID, uuid.Nil(), "year", "insight:k") },
		},
	}
	for _, tc := range validationCases {
		t.Run(tc.name, func(t *testing.T) {
			if err := tc.call(); err == nil {
				t.Fatal("expected validation error, got nil")
			}
		})
	}

	fakeSrv.mu.Lock()
	defer fakeSrv.mu.Unlock()
	if len(fakeSrv.requests) != 2 {
		t.Fatalf("CreateTask calls = %d, want 2", len(fakeSrv.requests))
	}

	reflectReq := fakeSrv.requests[0].GetTask().GetHttpRequest()
	if reflectReq.GetUrl() != testAudience+"/internal/tasks/reflect" {
		t.Fatalf("reflect target url = %q", reflectReq.GetUrl())
	}
	var reflectPayload tasks.ReflectTaskPayload
	if err := json.Unmarshal(reflectReq.GetBody(), &reflectPayload); err != nil {
		t.Fatalf("unmarshal reflect payload: %v", err)
	}
	if reflectPayload.UserID != userID.String() || reflectPayload.UserBookID != bookID.String() ||
		reflectPayload.ReflectionID != reflectionID.String() || reflectPayload.IdempotencyKey != "reflect:"+reflectionID.String() {
		t.Fatalf("unexpected reflect payload: %+v", reflectPayload)
	}

	insightReq := fakeSrv.requests[1].GetTask().GetHttpRequest()
	if insightReq.GetUrl() != testAudience+"/internal/tasks/insight" {
		t.Fatalf("insight target url = %q", insightReq.GetUrl())
	}
	var insightPayload tasks.InsightTaskPayload
	if err := json.Unmarshal(insightReq.GetBody(), &insightPayload); err != nil {
		t.Fatalf("unmarshal insight payload: %v", err)
	}
	if insightPayload.UserID != userID.String() || insightPayload.SnapshotID != snapshotID.String() ||
		insightPayload.Period != "3m" || insightPayload.IdempotencyKey != "insight:"+snapshotID.String()+":12" {
		t.Fatalf("unexpected insight payload: %+v", insightPayload)
	}
}

func TestReflectAndInsightHTTPRouteValidation(t *testing.T) {
	t.Parallel()

	var reflectErr error
	var insightErr error

	h := server.NewHandler(nil, func(mux *http.ServeMux) {
		tasks.RegisterReflectRoute(mux, passthroughOIDC{}, nil, func(context.Context, *tasks.ReflectTaskPayload, int) error {
			return reflectErr
		})
		tasks.RegisterInsightRoute(mux, passthroughOIDC{}, nil, func(context.Context, *tasks.InsightTaskPayload, int) error {
			return insightErr
		})
	})
	ts := httptest.NewServer(h)
	t.Cleanup(ts.Close)

	uid := uuid.NewV7().String()
	bid := uuid.NewV7().String()
	rid := uuid.NewV7().String()
	sid := uuid.NewV7().String()

	tests := []struct {
		name       string
		method     string
		path       string
		body       string
		setErr     error
		wantStatus int
		wantCode   string
	}{
		{
			name:       "reflect accepts valid payload",
			method:     http.MethodPost,
			path:       "/internal/tasks/reflect",
			body:       fmt.Sprintf(`{"user_id":%q,"user_book_id":%q,"reflection_id":%q,"idempotency_key":"reflect:1"}`, uid, bid, rid),
			wantStatus: http.StatusNoContent,
		},
		{
			name:       "reflect rejects GET with 405",
			method:     http.MethodGet,
			path:       "/internal/tasks/reflect",
			wantStatus: http.StatusMethodNotAllowed,
			wantCode:   "method_not_allowed",
		},
		{
			name:       "reflect rejects unknown JSON field with 400",
			method:     http.MethodPost,
			path:       "/internal/tasks/reflect",
			body:       fmt.Sprintf(`{"user_id":%q,"user_book_id":%q,"reflection_id":%q,"idempotency_key":"reflect:1","extra":1}`, uid, bid, rid),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "reflect rejects invalid reflection_id with 400",
			method:     http.MethodPost,
			path:       "/internal/tasks/reflect",
			body:       fmt.Sprintf(`{"user_id":%q,"user_book_id":%q,"reflection_id":"not-a-uuid","idempotency_key":"reflect:1"}`, uid, bid),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "reflect maps circuit breaker error to 503",
			method:     http.MethodPost,
			path:       "/internal/tasks/reflect",
			body:       fmt.Sprintf(`{"user_id":%q,"user_book_id":%q,"reflection_id":%q,"idempotency_key":"reflect:1"}`, uid, bid, rid),
			setErr:     db.ErrDailyAICostLimitExceeded,
			wantStatus: http.StatusServiceUnavailable,
			wantCode:   "service_unavailable",
		},
		{
			name:       "insight accepts valid payload",
			method:     http.MethodPost,
			path:       "/internal/tasks/insight",
			body:       fmt.Sprintf(`{"user_id":%q,"snapshot_id":%q,"period":"year","idempotency_key":"insight:1"}`, uid, sid),
			wantStatus: http.StatusNoContent,
		},
		{
			name:       "insight rejects invalid period with 400",
			method:     http.MethodPost,
			path:       "/internal/tasks/insight",
			body:       fmt.Sprintf(`{"user_id":%q,"snapshot_id":%q,"period":"month","idempotency_key":"insight:1"}`, uid, sid),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "insight rejects unknown JSON field with 400",
			method:     http.MethodPost,
			path:       "/internal/tasks/insight",
			body:       fmt.Sprintf(`{"user_id":%q,"snapshot_id":%q,"period":"all","idempotency_key":"insight:1","extra":true}`, uid, sid),
			wantStatus: http.StatusBadRequest,
			wantCode:   "validation_error",
		},
		{
			name:       "insight maps transient error to 503",
			method:     http.MethodPost,
			path:       "/internal/tasks/insight",
			body:       fmt.Sprintf(`{"user_id":%q,"snapshot_id":%q,"period":"3m","idempotency_key":"insight:1"}`, uid, sid),
			setErr:     errors.New("vertex timeout"),
			wantStatus: http.StatusServiceUnavailable,
			wantCode:   "service_unavailable",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			reflectErr = nil
			insightErr = nil
			if tc.path == "/internal/tasks/reflect" {
				reflectErr = tc.setErr
			} else {
				insightErr = tc.setErr
			}

			req, err := http.NewRequestWithContext(t.Context(), tc.method, ts.URL+tc.path, strings.NewReader(tc.body))
			if err != nil {
				t.Fatalf("new request: %v", err)
			}
			req.Header.Set("Authorization", "Bearer test-token")
			req.Header.Set("Content-Type", "application/json")

			resp, err := ts.Client().Do(req)
			if err != nil {
				t.Fatalf("do request: %v", err)
			}
			rawBody, _ := io.ReadAll(resp.Body)
			_ = resp.Body.Close()

			if resp.StatusCode != tc.wantStatus {
				t.Fatalf("status = %d, want %d (body: %s)", resp.StatusCode, tc.wantStatus, rawBody)
			}
			if tc.wantCode != "" {
				var errEnv struct {
					Error struct {
						Code string `json:"code"`
					} `json:"error"`
				}
				if err := json.Unmarshal(rawBody, &errEnv); err != nil {
					t.Fatalf("decode error envelope: %v (body: %s)", err, rawBody)
				}
				if errEnv.Error.Code != tc.wantCode {
					t.Fatalf("error code = %q, want %q", errEnv.Error.Code, tc.wantCode)
				}
			}
		})
	}
}

func TestGeminiClientStructuredReflectionAndInsight(t *testing.T) {
	t.Parallel()

	t.Run("GenerateReflection sends JSON Schema, cross-book memory, and computes cost", func(t *testing.T) {
		t.Parallel()

		var capturedPath string
		var capturedBody []byte

		fakeVertex := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			capturedPath = r.URL.Path
			capturedBody, _ = io.ReadAll(r.Body)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{
				"candidates": [{
					"content": {
						"role": "model",
						"parts": [{
							"text": "{\"what_stayed\":\"Systems respond most to paradigm shifts.\",\"where_stuck\":\"Mapping feedback delays in team workflows.\",\"aha_moments\":\"Small buffer tweaks rarely fix structural loops.\",\"personal_connections\":\"Connects to your product strategy work and prior reading on Deep Work.\",\"suggested_actions\":[\"Map one weekly feedback loop at work\",\"Remove one recurring status meeting\"],\"summary_short\":\"Focuses on leverage points over local tweaks. Connects systems delays to daily product leadership.\"}"
						}]
					}
				}],
				"usageMetadata": {
					"promptTokenCount": 2400,
					"candidatesTokenCount": 320
				}
			}`))
		}))
		t.Cleanup(fakeVertex.Close)

		client, err := tasks.NewGeminiClient(t.Context(), &tasks.GeminiConfig{
			Project:    "reflection-read",
			Location:   "global",
			Model:      tasks.DefaultAIModel,
			BaseURL:    fakeVertex.URL,
			HTTPClient: fakeVertex.Client(),
		})
		if err != nil {
			t.Fatalf("NewGeminiClient: %v", err)
		}

		res, err := client.GenerateReflection(t.Context(), &tasks.ReflectInput{
			Profile: tasks.ReaderProfileContext{
				DisplayName:  "Alex",
				RoleHeadline: "Staff Product Designer",
				Bio:          "Building thoughtful developer tools.",
				FocusSkills:  []string{"Systems Thinking", "Leadership"},
			},
			BookTitle:  "Thinking in Systems",
			BookAuthor: "Donella Meadows",
			BookSkills: []string{"Systems Thinking"},
			Notes: []tasks.BookNoteContext{
				{Kind: "text", Content: "Leverage points are places where a small shift produces big changes."},
				{Kind: "voice", Content: "I got stuck applying delays to our sprint planning cadence."},
			},
			PriorReflections: []tasks.PriorReflectionSummary{
				{
					BookTitle:    "Deep Work",
					BookAuthor:   "Cal Newport",
					SummaryShort: "Protected focus blocks beat fragmented reactive work.",
				},
			},
			ExistingActions: []string{"Block 2 hours every morning"},
		})
		if err != nil {
			t.Fatalf("GenerateReflection: %v", err)
		}

		if !strings.Contains(capturedPath, "locations/global") || !strings.Contains(capturedPath, "gemini-4-hydrogen") {
			t.Fatalf("request path = %q, want locations/global and gemini-4-hydrogen", capturedPath)
		}
		bodyStr := string(capturedBody)
		for _, want := range []string{
			`"application/json"`,
			`"what_stayed"`,
			`"where_stuck"`,
			`"aha_moments"`,
			`"personal_connections"`,
			`"suggested_actions"`,
			`"summary_short"`,
			"Staff Product Designer",
			"Building thoughtful developer tools.",
			"Systems Thinking",
			"Thinking in Systems",
			"Protected focus blocks beat fragmented reactive work.",
		} {
			if !strings.Contains(bodyStr, want) {
				t.Fatalf("vertex request body missing %q: %s", want, bodyStr)
			}
		}

		if res.WhatStayed == "" || res.WhereStuck == "" || res.AhaMoments == "" || res.PersonalConnections == "" || res.SummaryShort == "" {
			t.Fatalf("empty required section in result: %+v", res)
		}
		if len(res.SuggestedActions) != 2 {
			t.Fatalf("suggested actions = %v, want 2 items", res.SuggestedActions)
		}
		if res.Model != tasks.DefaultAIModel || res.InputTokens != 2400 || res.OutputTokens != 320 || res.CostMicros <= 0 {
			t.Fatalf("unexpected accounting: %+v", res)
		}
	})

	t.Run("GenerateInsight sends JSON Schema and period context", func(t *testing.T) {
		t.Parallel()

		var capturedPath string
		var capturedBody []byte

		fakeVertex := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			capturedPath = r.URL.Path
			capturedBody, _ = io.ReadAll(r.Body)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{
				"candidates": [{
					"content": {
						"role": "model",
						"parts": [{
							"text": "{\"key_insight\":\"Your recent reading clusters around systems design and deep focus, turning abstract models into weekly workflow habits.\"}"
						}]
					}
				}],
				"usageMetadata": {
					"promptTokenCount": 1100,
					"candidatesTokenCount": 45
				}
			}`))
		}))
		t.Cleanup(fakeVertex.Close)

		client, err := tasks.NewGeminiClient(t.Context(), &tasks.GeminiConfig{
			Project:    "reflection-read",
			Location:   "global",
			Model:      tasks.DefaultAIModel,
			BaseURL:    fakeVertex.URL,
			HTTPClient: fakeVertex.Client(),
		})
		if err != nil {
			t.Fatalf("NewGeminiClient: %v", err)
		}

		res, err := client.GenerateInsight(t.Context(), &tasks.InsightInput{
			Period: "3m",
			Profile: tasks.ReaderProfileContext{
				RoleHeadline: "Engineering Manager",
				FocusSkills:  []string{"Leadership"},
			},
			BooksRead:        4,
			PagesRead:        1240,
			ActionsCompleted: 7,
			Themes: []tasks.InsightThemeContext{
				{Name: "Systems Thinking", Percentage: 60, BookCount: 3},
				{Name: "Leadership", Percentage: 40, BookCount: 2},
			},
			Reflections: []tasks.PriorReflectionSummary{
				{BookTitle: "Thinking in Systems", BookAuthor: "Donella Meadows", SummaryShort: "Leverage points beat local tweaks."},
			},
		})
		if err != nil {
			t.Fatalf("GenerateInsight: %v", err)
		}

		if !strings.Contains(capturedPath, "locations/global") || !strings.Contains(capturedPath, "gemini-4-hydrogen") {
			t.Fatalf("request path = %q", capturedPath)
		}
		bodyStr := string(capturedBody)
		for _, want := range []string{`"application/json"`, `"key_insight"`, "Engineering Manager", "Systems Thinking", "Leverage points beat local tweaks."} {
			if !strings.Contains(bodyStr, want) {
				t.Fatalf("vertex request body missing %q: %s", want, bodyStr)
			}
		}
		if !strings.Contains(res.KeyInsight, "systems design") {
			t.Fatalf("KeyInsight = %q", res.KeyInsight)
		}
		if res.InputTokens != 1100 || res.OutputTokens != 45 || res.CostMicros <= 0 {
			t.Fatalf("unexpected accounting: %+v", res)
		}
	})
}

type fakeReflector struct {
	calls atomic.Int32
	fn    func(ctx context.Context, input *tasks.ReflectInput) (*tasks.ReflectResult, error)
}

func (f *fakeReflector) GenerateReflection(ctx context.Context, input *tasks.ReflectInput) (*tasks.ReflectResult, error) {
	f.calls.Add(1)
	return f.fn(ctx, input)
}

type fakeInsightGenerator struct {
	calls atomic.Int32
	fn    func(ctx context.Context, input *tasks.InsightInput) (*tasks.InsightResult, error)
}

func (f *fakeInsightGenerator) GenerateInsight(ctx context.Context, input *tasks.InsightInput) (*tasks.InsightResult, error) {
	f.calls.Add(1)
	return f.fn(ctx, input)
}

func TestReflectWorkerCrossBookMemoryActionPreservationAndCircuitBreaker(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()

	cleanupUser := func(t *testing.T, userID uuid.UUID) {
		t.Helper()
		t.Cleanup(func() {
			cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanCtx, pool, userID, func(tx pgx.Tx) error {
				_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", userID.String())
				return nil
			})
		})
	}

	t.Run("includes cross-book memory capped at 10 books, preserves completed and user-edited actions, redacts logs, and deduplicates retries", func(t *testing.T) {
		now := time.Date(2098, time.March, 10, 12, 0, 0, 0, time.UTC)
		userID := uuid.NewV7()
		targetBookID := uuid.NewV7()
		targetRefID := uuid.NewV7()
		oldRefID := uuid.NewV7()
		completedActionID := uuid.NewV7()
		editedActionID := uuid.NewV7()
		userAddedActionID := uuid.NewV7()
		staleAIActionID := uuid.NewV7()
		cleanupUser(t, userID)

		err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx,
				`INSERT INTO users (id, display_name, role_headline, bio, ai_consent_at)
				 VALUES ($1, 'Maya', 'Principal Engineer', 'SECRET-BIO-DO-NOT-LOG', $2)`,
				userID.String(), now,
			); err != nil {
				return err
			}

			focusSkillID := uuid.NewV7()
			if _, err := tx.Exec(ctx,
				"INSERT INTO user_skills (id, user_id, name) VALUES ($1, $2, 'Architecture')",
				focusSkillID.String(), userID.String(),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				"INSERT INTO user_focus_skills (user_id, user_skill_id) VALUES ($1, $2)",
				userID.String(), focusSkillID.String(),
			); err != nil {
				return err
			}

			// Seed 12 prior books with ready reflections to verify strict top-10 recency cap.
			for i := range 12 {
				priorBookID := uuid.NewV7()
				priorRefID := uuid.NewV7()
				genAt := now.Add(-time.Duration(12-i) * 24 * time.Hour)
				if _, err := tx.Exec(ctx,
					"INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, $3, 'Prior Author', 'read')",
					priorBookID.String(), userID.String(), fmt.Sprintf("Prior Book %02d", i+1),
				); err != nil {
					return err
				}
				if _, err := tx.Exec(ctx,
					`INSERT INTO reflections (id, user_id, user_book_id, version, status, sections, summary_short, source_notes_watermark, generated_at)
					 VALUES ($1, $2, $3, 1, 'ready', '{}'::jsonb, $4, 1, $5)`,
					priorRefID.String(), userID.String(), priorBookID.String(), fmt.Sprintf("Summary %02d", i+1), genAt,
				); err != nil {
					return err
				}
			}

			// Seed target book, active notes, prior reflection v1, queued v2, and 4 actions.
			if _, err := tx.Exec(ctx,
				"INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'SECRET-TITLE-991', 'Author Target', 'reading')",
				targetBookID.String(), userID.String(),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO notes (id, user_id, user_book_id, kind, content)
				 VALUES ($1, $2, $3, 'text', 'SECRET-NOTE-CONTENT-881')`,
				uuid.NewV7().String(), userID.String(), targetBookID.String(),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflections (id, user_id, user_book_id, version, status, sections, summary_short, source_notes_watermark, generated_at)
				 VALUES ($1, $2, $3, 1, 'ready', '{}'::jsonb, 'Old summary of target book', 0, $4)`,
				oldRefID.String(), userID.String(), targetBookID.String(), now.Add(-2*time.Hour),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflections (id, user_id, user_book_id, version, status, sections, source_notes_watermark)
				 VALUES ($1, $2, $3, 2, 'queued', '{}'::jsonb, 0)`,
				targetRefID.String(), userID.String(), targetBookID.String(),
			); err != nil {
				return err
			}

			// 1) Completed AI action -> MUST survive.
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text, is_completed, completed_at, is_user_edited, sort_order)
				 VALUES ($1, $2, $3, $4, 'Completed AI action', true, $5, false, 0)`,
				completedActionID.String(), userID.String(), targetBookID.String(), oldRefID.String(), now.Add(-time.Hour),
			); err != nil {
				return err
			}
			// 2) User-edited uncompleted AI action -> MUST survive.
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text, is_completed, is_user_edited, sort_order)
				 VALUES ($1, $2, $3, $4, 'User edited action', false, true, 1)`,
				editedActionID.String(), userID.String(), targetBookID.String(), oldRefID.String(),
			); err != nil {
				return err
			}
			// 3) User-created custom action -> MUST survive.
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text, is_completed, is_user_edited, sort_order)
				 VALUES ($1, $2, $3, NULL, 'Custom reader action', false, true, 2)`,
				userAddedActionID.String(), userID.String(), targetBookID.String(),
			); err != nil {
				return err
			}
			// 4) Uncompleted unedited AI action -> MUST be soft-deleted and replaced.
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text, is_completed, is_user_edited, sort_order)
				 VALUES ($1, $2, $3, $4, 'Stale AI action to replace', false, false, 3)`,
				staleAIActionID.String(), userID.String(), targetBookID.String(), oldRefID.String(),
			); err != nil {
				return err
			}
			return nil
		})
		if err != nil {
			t.Fatalf("seed reflect scenario: %v", err)
		}

		var gotInput *tasks.ReflectInput
		reflector := &fakeReflector{
			fn: func(_ context.Context, in *tasks.ReflectInput) (*tasks.ReflectResult, error) {
				gotInput = in
				return &tasks.ReflectResult{
					WhatStayed:          "SECRET-REFLECTION-STAYED",
					WhereStuck:          "Applying ideas under deadlines",
					AhaMoments:          "Simplicity compounds",
					PersonalConnections: "Matches your architecture focus",
					SuggestedActions:    []string{"Run one design review with fewer layers", "Write an ADR before coding"},
					SummaryShort:        "SECRET-SUMMARY-SHORT-771",
					Model:               tasks.DefaultAIModel,
					InputTokens:         1800,
					OutputTokens:        260,
					CostMicros:          1190,
				}, nil
			},
		}

		var logBuf bytes.Buffer
		worker := tasks.NewReflectWorker(&tasks.ReflectWorkerConfig{
			Pool:      pool,
			Reflector: reflector,
			Now:       func() time.Time { return now },
			Logger:    slog.New(slog.NewJSONHandler(&logBuf, nil)),
		})

		payload := &tasks.ReflectTaskPayload{
			UserID:         userID.String(),
			UserBookID:     targetBookID.String(),
			ReflectionID:   targetRefID.String(),
			IdempotencyKey: "reflect:" + targetRefID.String(),
		}

		if err := worker.Handle(ctx, payload, 0); err != nil {
			t.Fatalf("first Handle: %v", err)
		}
		// Duplicate Cloud Tasks delivery must be idempotent and skip Gemini.
		if err := worker.Handle(ctx, payload, 1); err != nil {
			t.Fatalf("duplicate Handle: %v", err)
		}
		if reflector.calls.Load() != 1 {
			t.Fatalf("reflector calls = %d, want 1", reflector.calls.Load())
		}

		// Verify cross-book memory inputs passed to Gemini.
		if gotInput == nil {
			t.Fatal("reflector did not receive input")
		}
		if gotInput.Profile.RoleHeadline != "Principal Engineer" || !slices.Equal(gotInput.Profile.FocusSkills, []string{"Architecture"}) {
			t.Fatalf("unexpected profile context: %+v", gotInput.Profile)
		}
		if len(gotInput.PriorReflections) != 10 {
			t.Fatalf("prior reflections count = %d, want 10", len(gotInput.PriorReflections))
		}
		if gotInput.PriorReflections[0].BookTitle != "Prior Book 12" || gotInput.PriorReflections[9].BookTitle != "Prior Book 03" {
			t.Fatalf("prior reflections ordering = (%q .. %q), want (Prior Book 12 .. Prior Book 03)",
				gotInput.PriorReflections[0].BookTitle, gotInput.PriorReflections[9].BookTitle)
		}

		// Verify DB state: reflection ready, watermark set, actions preserved, usage billed once.
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			var (
				status       string
				summaryShort string
				watermark    int64
				maxNoteSeq   int64
				rawSections  []byte
			)
			if err := tx.QueryRow(ctx,
				"SELECT status, summary_short, source_notes_watermark, sections FROM reflections WHERE id = $1",
				targetRefID.String(),
			).Scan(&status, &summaryShort, &watermark, &rawSections); err != nil {
				return err
			}
			if err := tx.QueryRow(ctx,
				"SELECT COALESCE(MAX(sync_seq), 0) FROM notes WHERE user_book_id = $1",
				targetBookID.String(),
			).Scan(&maxNoteSeq); err != nil {
				return err
			}
			if status != "ready" || summaryShort != "SECRET-SUMMARY-SHORT-771" || watermark != maxNoteSeq {
				t.Fatalf("reflection row = (%q, %q, %d), want (ready, summary, %d)", status, summaryShort, watermark, maxNoteSeq)
			}
			if !strings.Contains(string(rawSections), "SECRET-REFLECTION-STAYED") {
				t.Fatalf("sections jsonb missing what_stayed: %s", rawSections)
			}

			// Verify stale AI action was soft-deleted.
			var staleDeleted bool
			if err := tx.QueryRow(ctx, "SELECT deleted_at IS NOT NULL FROM reflection_actions WHERE id = $1", staleAIActionID.String()).Scan(&staleDeleted); err != nil {
				return err
			}
			if !staleDeleted {
				t.Fatal("stale uncompleted AI action was not soft-deleted")
			}

			// Verify active actions = 3 preserved + 2 newly suggested = 5.
			rows, err := tx.Query(ctx,
				`SELECT id::text, text, is_completed, is_user_edited, sort_order
				 FROM reflection_actions
				 WHERE user_book_id = $1 AND deleted_at IS NULL
				 ORDER BY sort_order ASC, created_at ASC`,
				targetBookID.String(),
			)
			if err != nil {
				return err
			}
			defer rows.Close()

			activeIDs := map[string]bool{}
			var newCount int
			for rows.Next() {
				var (
					id, text          string
					completed, edited bool
					sortOrder         int32
				)
				if err := rows.Scan(&id, &text, &completed, &edited, &sortOrder); err != nil {
					return err
				}
				activeIDs[id] = true
				if !completed && !edited {
					newCount++
					if sortOrder < 3 {
						t.Errorf("new AI action %q sort_order = %d, want >= 3", text, sortOrder)
					}
				}
			}
			if len(activeIDs) != 5 || newCount != 2 {
				t.Fatalf("active actions = %d (new AI = %d), want 5 (new AI = 2)", len(activeIDs), newCount)
			}
			for _, preservedID := range []string{completedActionID.String(), editedActionID.String(), userAddedActionID.String()} {
				if !activeIDs[preservedID] {
					t.Fatalf("preserved action %s is missing", preservedID)
				}
			}

			var ledgerCount int
			var costSum int64
			if err := tx.QueryRow(ctx,
				"SELECT count(*), COALESCE(SUM(cost_micros), 0) FROM usage_ledger WHERE operation = 'reflect'",
			).Scan(&ledgerCount, &costSum); err != nil {
				return err
			}
			if ledgerCount != 1 || costSum != 1190 {
				t.Fatalf("usage_ledger = (%d, %d), want (1, 1190)", ledgerCount, costSum)
			}
			return nil
		})
		if err != nil {
			t.Fatalf("verify reflect db state: %v", err)
		}

		// Verify strict log redaction.
		logOutput := logBuf.String()
		for _, forbidden := range []string{
			"SECRET-BIO-DO-NOT-LOG",
			"SECRET-TITLE-991",
			"SECRET-NOTE-CONTENT-881",
			"SECRET-REFLECTION-STAYED",
			"SECRET-SUMMARY-SHORT-771",
		} {
			if strings.Contains(logOutput, forbidden) {
				t.Fatalf("worker log leaked %q: %s", forbidden, logOutput)
			}
		}
	})

	t.Run("global daily cost circuit breaker blocks Gemini call and marks failed on final retry", func(t *testing.T) {
		now := time.Date(2098, time.March, 11, 12, 0, 0, 0, time.UTC)
		otherUser := uuid.NewV7()
		userID := uuid.NewV7()
		bookID := uuid.NewV7()
		refID := uuid.NewV7()
		cleanupUser(t, otherUser)
		cleanupUser(t, userID)

		// Another tenant exhausts the global daily budget.
		err := db.WithTenantWriteTx(ctx, pool, otherUser, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'Big Spender')", otherUser.String()); err != nil {
				return err
			}
			_, err := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, 'breaker-hit-1', 'reflect', 'gemini-4-hydrogen', 50000, $3)`,
				uuid.NewV7().String(), otherUser.String(), now,
			)
			return err
		})
		if err != nil {
			t.Fatalf("seed other tenant spend: %v", err)
		}

		err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Blocked Reader', $2)", userID.String(), now); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Book', 'Author', 'reading')", bookID.String(), userID.String()); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO notes (id, user_id, user_book_id, kind, content) VALUES ($1, $2, $3, 'text', 'A real note')", uuid.NewV7().String(), userID.String(), bookID.String()); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, "INSERT INTO reflections (id, user_id, user_book_id, version, status) VALUES ($1, $2, $3, 1, 'queued')", refID.String(), userID.String(), bookID.String())
			return err
		})
		if err != nil {
			t.Fatalf("seed blocked reflect job: %v", err)
		}

		reflector := &fakeReflector{
			fn: func(context.Context, *tasks.ReflectInput) (*tasks.ReflectResult, error) {
				return nil, errors.New("should never be called")
			},
		}

		worker := tasks.NewReflectWorker(&tasks.ReflectWorkerConfig{
			Pool:                   pool,
			Reflector:              reflector,
			DailyAICostLimitMicros: 50_000,
			MaxRetries:             2,
			Now:                    func() time.Time { return now },
		})

		payload := &tasks.ReflectTaskPayload{
			UserID:         userID.String(),
			UserBookID:     bookID.String(),
			ReflectionID:   refID.String(),
			IdempotencyKey: "reflect:" + refID.String(),
		}

		err = worker.Handle(ctx, payload, 0)
		if !errors.Is(err, db.ErrDailyAICostLimitExceeded) {
			t.Fatalf("first attempt err = %v, want ErrDailyAICostLimitExceeded", err)
		}
		if reflector.calls.Load() != 0 {
			t.Fatalf("reflector calls = %d, want 0", reflector.calls.Load())
		}

		// Final retry marks reflection failed so client is not stuck queued forever.
		err = worker.Handle(ctx, payload, 2)
		if !errors.Is(err, db.ErrDailyAICostLimitExceeded) {
			t.Fatalf("final attempt err = %v, want ErrDailyAICostLimitExceeded", err)
		}
		if reflector.calls.Load() != 0 {
			t.Fatalf("reflector calls after retry = %d, want 0", reflector.calls.Load())
		}

		var status string
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, "SELECT status FROM reflections WHERE id = $1", refID.String()).Scan(&status)
		})
		if err != nil {
			t.Fatalf("query reflection status: %v", err)
		}
		if status != "failed" {
			t.Fatalf("reflection status = %q, want failed", status)
		}
	})
}

func TestInsightWorkerEndToEndAndCircuitBreaker(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()

	cleanupUser := func(t *testing.T, userID uuid.UUID) {
		t.Helper()
		t.Cleanup(func() {
			cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanCtx, pool, userID, func(tx pgx.Tx) error {
				_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", userID.String())
				return nil
			})
		})
	}

	t.Run("generates key insight, writes usage_ledger, redacts logs, and skips duplicate deliveries", func(t *testing.T) {
		now := time.Date(2098, time.March, 12, 12, 0, 0, 0, time.UTC)
		userID := uuid.NewV7()
		bookID := uuid.NewV7()
		snapID := uuid.NewV7()
		cleanupUser(t, userID)

		err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx,
				"INSERT INTO users (id, display_name, role_headline, ai_consent_at) VALUES ($1, 'Insight Reader', 'Founder', $2)",
				userID.String(), now,
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				"INSERT INTO user_books (id, user_id, title, author, page_count, status, finished_at) VALUES ($1, $2, 'Zero to One', 'Peter Thiel', 210, 'read', $3)",
				bookID.String(), userID.String(), now.Add(-10*24*time.Hour),
			); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`INSERT INTO reflections (id, user_id, user_book_id, version, status, sections, summary_short, generated_at)
				 VALUES ($1, $2, $3, 1, 'ready', '{}'::jsonb, 'Contrarian truths drive durable products.', $4)`,
				uuid.NewV7().String(), userID.String(), bookID.String(), now.Add(-9*24*time.Hour),
			); err != nil {
				return err
			}
			_, err := tx.Exec(ctx,
				`INSERT INTO insight_snapshots (id, user_id, period, status, source_watermark)
				 VALUES ($1, $2, 'year', 'queued', 0)`,
				snapID.String(), userID.String(),
			)
			return err
		})
		if err != nil {
			t.Fatalf("seed insight job: %v", err)
		}

		secretInsight := "PRIVATE-KEY-INSIGHT-DO-NOT-LOG-442"
		gen := &fakeInsightGenerator{
			fn: func(_ context.Context, in *tasks.InsightInput) (*tasks.InsightResult, error) {
				if in.Period != "year" || in.BooksRead != 1 || in.PagesRead != 210 || len(in.Reflections) != 1 {
					t.Errorf("unexpected insight input: %+v", in)
				}
				return &tasks.InsightResult{
					KeyInsight:   secretInsight,
					Model:        tasks.DefaultAIModel,
					InputTokens:  750,
					OutputTokens: 55,
					CostMicros:   363,
				}, nil
			},
		}

		var logBuf bytes.Buffer
		worker := tasks.NewInsightWorker(&tasks.InsightWorkerConfig{
			Pool:      pool,
			Generator: gen,
			Now:       func() time.Time { return now },
			Logger:    slog.New(slog.NewJSONHandler(&logBuf, nil)),
		})

		payload := &tasks.InsightTaskPayload{
			UserID:         userID.String(),
			SnapshotID:     snapID.String(),
			Period:         "year",
			IdempotencyKey: "insight:" + snapID.String() + ":1",
		}

		if err := worker.Handle(ctx, payload, 0); err != nil {
			t.Fatalf("first Handle: %v", err)
		}
		if err := worker.Handle(ctx, payload, 1); err != nil {
			t.Fatalf("duplicate Handle: %v", err)
		}
		if gen.calls.Load() != 1 {
			t.Fatalf("generator calls = %d, want 1", gen.calls.Load())
		}

		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			var (
				status     string
				keyInsight string
				watermark  int64
			)
			if err := tx.QueryRow(ctx,
				"SELECT status, key_insight, source_watermark FROM insight_snapshots WHERE id = $1",
				snapID.String(),
			).Scan(&status, &keyInsight, &watermark); err != nil {
				return err
			}
			if status != "ready" || keyInsight != secretInsight || watermark <= 0 {
				t.Fatalf("snapshot = (%q, %q, %d)", status, keyInsight, watermark)
			}

			var count int
			var costSum int64
			if err := tx.QueryRow(ctx,
				"SELECT count(*), COALESCE(SUM(cost_micros), 0) FROM usage_ledger WHERE operation = 'insight'",
			).Scan(&count, &costSum); err != nil {
				return err
			}
			if count != 1 || costSum != 363 {
				t.Fatalf("usage_ledger = (%d, %d), want (1, 363)", count, costSum)
			}
			return nil
		})
		if err != nil {
			t.Fatalf("verify insight db state: %v", err)
		}
		if strings.Contains(logBuf.String(), secretInsight) {
			t.Fatalf("insight worker log leaked key_insight: %s", logBuf.String())
		}
	})

	t.Run("marks insufficient_data without calling Gemini when period has no activity", func(t *testing.T) {
		now := time.Date(2098, time.March, 13, 12, 0, 0, 0, time.UTC)
		userID := uuid.NewV7()
		snapID := uuid.NewV7()
		cleanupUser(t, userID)

		err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Empty Reader', $2)", userID.String(), now); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, "INSERT INTO insight_snapshots (id, user_id, period, status) VALUES ($1, $2, '3m', 'queued')", snapID.String(), userID.String())
			return err
		})
		if err != nil {
			t.Fatalf("seed empty insight snapshot: %v", err)
		}

		gen := &fakeInsightGenerator{
			fn: func(context.Context, *tasks.InsightInput) (*tasks.InsightResult, error) {
				return nil, errors.New("should never be called")
			},
		}

		worker := tasks.NewInsightWorker(&tasks.InsightWorkerConfig{
			Pool:      pool,
			Generator: gen,
			Now:       func() time.Time { return now },
		})

		if err := worker.Handle(ctx, &tasks.InsightTaskPayload{
			UserID:         userID.String(),
			SnapshotID:     snapID.String(),
			Period:         "3m",
			IdempotencyKey: "insight:" + snapID.String() + ":1",
		}, 0); err != nil {
			t.Fatalf("Handle empty period: %v", err)
		}
		if gen.calls.Load() != 0 {
			t.Fatalf("generator calls = %d, want 0", gen.calls.Load())
		}

		var status string
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, "SELECT status FROM insight_snapshots WHERE id = $1", snapID.String()).Scan(&status)
		})
		if err != nil {
			t.Fatalf("query snapshot status: %v", err)
		}
		if status != "insufficient_data" {
			t.Fatalf("snapshot status = %q, want insufficient_data", status)
		}
	})

	t.Run("daily global circuit breaker blocks insight Gemini call", func(t *testing.T) {
		now := time.Date(2098, time.March, 14, 12, 0, 0, 0, time.UTC)
		otherUser := uuid.NewV7()
		userID := uuid.NewV7()
		bookID := uuid.NewV7()
		snapID := uuid.NewV7()
		cleanupUser(t, otherUser)
		cleanupUser(t, userID)

		err := db.WithTenantWriteTx(ctx, pool, otherUser, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'Spender')", otherUser.String()); err != nil {
				return err
			}
			_, err := tx.Exec(ctx,
				`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
				 VALUES ($1, $2, 'insight-breaker-1', 'insight', 'gemini-4-hydrogen', 100000, $3)`,
				uuid.NewV7().String(), otherUser.String(), now,
			)
			return err
		})
		if err != nil {
			t.Fatalf("seed spend: %v", err)
		}

		err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Reader', $2)", userID.String(), now); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Book', 'Author', 'reading')", bookID.String(), userID.String()); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, "INSERT INTO insight_snapshots (id, user_id, period, status) VALUES ($1, $2, 'all', 'queued')", snapID.String(), userID.String())
			return err
		})
		if err != nil {
			t.Fatalf("seed insight job: %v", err)
		}

		gen := &fakeInsightGenerator{
			fn: func(context.Context, *tasks.InsightInput) (*tasks.InsightResult, error) {
				return nil, errors.New("should never be called")
			},
		}

		worker := tasks.NewInsightWorker(&tasks.InsightWorkerConfig{
			Pool:                   pool,
			Generator:              gen,
			DailyAICostLimitMicros: 100_000,
			Now:                    func() time.Time { return now },
		})

		err = worker.Handle(ctx, &tasks.InsightTaskPayload{
			UserID:         userID.String(),
			SnapshotID:     snapID.String(),
			Period:         "all",
			IdempotencyKey: "insight:" + snapID.String() + ":1",
		}, 0)
		if !errors.Is(err, db.ErrDailyAICostLimitExceeded) {
			t.Fatalf("err = %v, want ErrDailyAICostLimitExceeded", err)
		}
		if gen.calls.Load() != 0 {
			t.Fatalf("generator calls = %d, want 0", gen.calls.Load())
		}
	})
}

func TestTranscribeWorkerDailyGlobalCircuitBreaker(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()
	now := time.Date(2098, time.March, 15, 12, 0, 0, 0, time.UTC)

	otherUser := uuid.NewV7()
	userID := uuid.NewV7()
	bookID := uuid.NewV7()
	noteID := uuid.NewV7()
	audioKey := "users/" + userID.String() + "/audio/" + noteID.String() + ".m4a"
	for _, uid := range []uuid.UUID{otherUser, userID} {
		t.Cleanup(func() {
			cleanCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanCtx, pool, uid, func(tx pgx.Tx) error {
				_, _ = tx.Exec(cleanCtx, "DELETE FROM users WHERE id = $1", uid.String())
				return nil
			})
		})
	}

	err := db.WithTenantWriteTx(ctx, pool, otherUser, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'Spender')", otherUser.String()); err != nil {
			return err
		}
		_, err := tx.Exec(ctx,
			`INSERT INTO usage_ledger (id, user_id, idempotency_key, operation, model, cost_micros, created_at)
			 VALUES ($1, $2, 'transcribe-breaker-1', 'transcribe', 'gemini-4-hydrogen', 75000, $3)`,
			uuid.NewV7().String(), otherUser.String(), now,
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed spend: %v", err)
	}

	err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Reader', $2)", userID.String(), now); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Book', 'Author', 'reading')", bookID.String(), userID.String()); err != nil {
			return err
		}
		_, err := tx.Exec(ctx,
			`INSERT INTO notes (id, user_id, user_book_id, kind, content, audio_gcs_key, audio_duration_sec, audio_size_bytes, waveform_peaks, transcription_status)
			 VALUES ($1, $2, $3, 'voice', '', $4, 60, 120000, ARRAY[0.2, 0.8]::real[], 'processing')`,
			noteID.String(), userID.String(), bookID.String(), audioKey,
		)
		return err
	})
	if err != nil {
		t.Fatalf("seed note: %v", err)
	}

	transcriber := &fakeTranscriber{
		fn: func(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
			return nil, errors.New("should never be called")
		},
	}

	worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
		Pool:                   pool,
		Objects:                &fakeObjectInspector{bucket: testBucket, sizes: map[string]int64{audioKey: 120000}},
		Transcriber:            transcriber,
		DailyAICostLimitMicros: 75_000,
		Now:                    func() time.Time { return now },
	})

	err = worker.Handle(ctx, &tasks.TranscribeTaskPayload{
		UserID:         userID.String(),
		NoteID:         noteID.String(),
		IdempotencyKey: "transcribe:" + noteID.String() + ":1",
	}, 0)
	if !errors.Is(err, db.ErrDailyAICostLimitExceeded) {
		t.Fatalf("err = %v, want ErrDailyAICostLimitExceeded", err)
	}
	if transcriber.calls.Load() != 0 {
		t.Fatalf("transcriber calls = %d, want 0", transcriber.calls.Load())
	}
}

func TestWorkersFailAndSkipGeminiWhenAIConsentMissing(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()
	now := time.Date(2098, time.March, 15, 12, 0, 0, 0, time.UTC)

	cleanupUser := func(t *testing.T, userID uuid.UUID) {
		t.Helper()
		t.Cleanup(func() {
			cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanupCtx, pool, userID, func(tx pgx.Tx) error {
				_, err := tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", userID.String())
				return err
			})
		})
	}

	cases := []struct {
		name string
		run  func(t *testing.T)
	}{
		{
			name: "transcribe worker marks voice note failed and skips Gemini without consent",
			run: func(t *testing.T) {
				userID := uuid.NewV7()
				bookID := uuid.NewV7()
				noteID := uuid.NewV7()
				audioKey := "users/" + userID.String() + "/audio/" + noteID.String() + ".m4a"
				cleanupUser(t, userID)

				err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'No Consent')", userID.String()); err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Book', 'Author', 'reading')", bookID.String(), userID.String()); err != nil {
						return err
					}
					_, err := tx.Exec(ctx,
						`INSERT INTO notes (id, user_id, user_book_id, kind, content, audio_gcs_key, audio_duration_sec, audio_size_bytes, transcription_status)
						 VALUES ($1, $2, $3, 'voice', '', $4, 30, 60000, 'processing')`,
						noteID.String(), userID.String(), bookID.String(), audioKey,
					)
					return err
				})
				if err != nil {
					t.Fatalf("seed transcribe note: %v", err)
				}

				transcriber := &fakeTranscriber{
					fn: func(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
						return nil, errors.New("should never be called")
					},
				}
				worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
					Pool:        pool,
					Objects:     &fakeObjectInspector{bucket: testBucket, sizes: map[string]int64{audioKey: 60000}},
					Transcriber: transcriber,
					Now:         func() time.Time { return now },
				})

				err = worker.Handle(ctx, &tasks.TranscribeTaskPayload{
					UserID:         userID.String(),
					NoteID:         noteID.String(),
					IdempotencyKey: "transcribe:noconsent:" + noteID.String(),
				}, 0)
				if !errors.Is(err, tasks.ErrInvalidTask) {
					t.Fatalf("err = %v, want ErrInvalidTask", err)
				}
				if transcriber.calls.Load() != 0 {
					t.Fatalf("transcriber calls = %d, want 0", transcriber.calls.Load())
				}

				var status, errMsg *string
				if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					return tx.QueryRow(ctx, "SELECT transcription_status, transcription_error FROM notes WHERE id = $1", noteID.String()).Scan(&status, &errMsg)
				}); err != nil {
					t.Fatalf("read note status: %v", err)
				}
				if status == nil || *status != "failed" || errMsg == nil || *errMsg != "AI consent withdrawn" {
					t.Fatalf("note status/error = (%v, %v), want (failed, AI consent withdrawn)", status, errMsg)
				}
			},
		},
		{
			name: "reflect worker marks reflection failed and skips Gemini without consent",
			run: func(t *testing.T) {
				userID := uuid.NewV7()
				bookID := uuid.NewV7()
				reflectionID := uuid.NewV7()
				cleanupUser(t, userID)

				err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'No Consent')", userID.String()); err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Book', 'Author', 'reading')", bookID.String(), userID.String()); err != nil {
						return err
					}
					_, err := tx.Exec(ctx, "INSERT INTO reflections (id, user_id, user_book_id, version, status) VALUES ($1, $2, $3, 1, 'queued')", reflectionID.String(), userID.String(), bookID.String())
					return err
				})
				if err != nil {
					t.Fatalf("seed reflection: %v", err)
				}

				reflector := &fakeReflector{
					fn: func(context.Context, *tasks.ReflectInput) (*tasks.ReflectResult, error) {
						return nil, errors.New("should never be called")
					},
				}
				worker := tasks.NewReflectWorker(&tasks.ReflectWorkerConfig{
					Pool:      pool,
					Reflector: reflector,
					Now:       func() time.Time { return now },
				})

				err = worker.Handle(ctx, &tasks.ReflectTaskPayload{
					UserID:         userID.String(),
					UserBookID:     bookID.String(),
					ReflectionID:   reflectionID.String(),
					IdempotencyKey: "reflect:noconsent:" + reflectionID.String(),
				}, 0)
				if !errors.Is(err, tasks.ErrInvalidTask) {
					t.Fatalf("err = %v, want ErrInvalidTask", err)
				}
				if reflector.calls.Load() != 0 {
					t.Fatalf("reflector calls = %d, want 0", reflector.calls.Load())
				}

				var status string
				if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					return tx.QueryRow(ctx, "SELECT status FROM reflections WHERE id = $1", reflectionID.String()).Scan(&status)
				}); err != nil {
					t.Fatalf("read reflection status: %v", err)
				}
				if status != "failed" {
					t.Fatalf("reflection status = %q, want failed", status)
				}
			},
		},
		{
			name: "insight worker marks snapshot failed and skips Gemini without consent",
			run: func(t *testing.T) {
				userID := uuid.NewV7()
				snapshotID := uuid.NewV7()
				cleanupUser(t, userID)

				err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name) VALUES ($1, 'No Consent')", userID.String()); err != nil {
						return err
					}
					_, err := tx.Exec(ctx, "INSERT INTO insight_snapshots (id, user_id, period, status) VALUES ($1, $2, 'year', 'queued')", snapshotID.String(), userID.String())
					return err
				})
				if err != nil {
					t.Fatalf("seed snapshot: %v", err)
				}

				gen := &fakeInsightGenerator{
					fn: func(context.Context, *tasks.InsightInput) (*tasks.InsightResult, error) {
						return nil, errors.New("should never be called")
					},
				}
				worker := tasks.NewInsightWorker(&tasks.InsightWorkerConfig{
					Pool:      pool,
					Generator: gen,
					Now:       func() time.Time { return now },
				})

				err = worker.Handle(ctx, &tasks.InsightTaskPayload{
					UserID:         userID.String(),
					SnapshotID:     snapshotID.String(),
					Period:         "year",
					IdempotencyKey: "insight:noconsent:" + snapshotID.String(),
				}, 0)
				if !errors.Is(err, tasks.ErrInvalidTask) {
					t.Fatalf("err = %v, want ErrInvalidTask", err)
				}
				if gen.calls.Load() != 0 {
					t.Fatalf("insight generator calls = %d, want 0", gen.calls.Load())
				}

				var status string
				if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					return tx.QueryRow(ctx, "SELECT status FROM insight_snapshots WHERE id = $1", snapshotID.String()).Scan(&status)
				}); err != nil {
					t.Fatalf("read snapshot status: %v", err)
				}
				if status != "failed" {
					t.Fatalf("snapshot status = %q, want failed", status)
				}
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, tc.run)
	}
}

func TestWorkersDoNotPersistAfterMidFlightConsentRevocation(t *testing.T) {
	pool := openAppPool(t)
	ctx := t.Context()
	now := time.Date(2098, time.March, 16, 12, 0, 0, 0, time.UTC)

	cleanupUser := func(t *testing.T, userID uuid.UUID) {
		t.Helper()
		t.Cleanup(func() {
			cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(cleanupCtx, pool, userID, func(tx pgx.Tx) error {
				_, err := tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", userID.String())
				return err
			})
		})
	}

	revokeInDB := func(userID uuid.UUID) error {
		return db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "UPDATE users SET ai_consent_at = NULL, ai_consent_version = NULL WHERE id = $1", userID.String()); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "UPDATE notes SET transcription_status = 'failed', transcription_error = 'AI consent withdrawn' WHERE user_id = $1 AND kind = 'voice' AND transcription_status = 'processing'", userID.String()); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, "UPDATE reflections SET status = 'failed' WHERE user_id = $1 AND status IN ('queued', 'processing')", userID.String()); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, "UPDATE insight_snapshots SET status = 'failed' WHERE user_id = $1 AND status IN ('queued', 'processing')", userID.String())
			return err
		})
	}

	cases := []struct {
		name string
		run  func(t *testing.T)
	}{
		{
			name: "transcribe worker keeps failed state if consent revoked while Gemini runs",
			run: func(t *testing.T) {
				userID := uuid.NewV7()
				bookID := uuid.NewV7()
				noteID := uuid.NewV7()
				audioKey := "users/" + userID.String() + "/audio/" + noteID.String() + ".m4a"
				cleanupUser(t, userID)

				err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Reader', $2)", userID.String(), now); err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Book', 'Author', 'reading')", bookID.String(), userID.String()); err != nil {
						return err
					}
					_, err := tx.Exec(ctx,
						`INSERT INTO notes (id, user_id, user_book_id, kind, content, audio_gcs_key, audio_duration_sec, audio_size_bytes, transcription_status)
						 VALUES ($1, $2, $3, 'voice', '', $4, 30, 60000, 'processing')`,
						noteID.String(), userID.String(), bookID.String(), audioKey,
					)
					return err
				})
				if err != nil {
					t.Fatalf("seed transcribe note: %v", err)
				}

				transcriber := &fakeTranscriber{
					fn: func(context.Context, *tasks.TranscribeInput) (*tasks.TranscribeResult, error) {
						if err := revokeInDB(userID); err != nil {
							return nil, err
						}
						return &tasks.TranscribeResult{
							Transcript:   "Should never be persisted",
							Model:        tasks.DefaultTranscribeModel,
							InputTokens:  100,
							OutputTokens: 20,
							CostMicros:   50,
						}, nil
					},
				}
				worker := tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
					Pool:        pool,
					Objects:     &fakeObjectInspector{bucket: testBucket, sizes: map[string]int64{audioKey: 60000}},
					Transcriber: transcriber,
					Now:         func() time.Time { return now },
				})

				if err := worker.Handle(ctx, &tasks.TranscribeTaskPayload{
					UserID:         userID.String(),
					NoteID:         noteID.String(),
					IdempotencyKey: "transcribe:midflight:" + noteID.String(),
				}, 0); err != nil {
					t.Fatalf("Handle: %v", err)
				}

				var (
					content string
					status  *string
				)
				if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					return tx.QueryRow(ctx, "SELECT content, transcription_status FROM notes WHERE id = $1", noteID.String()).Scan(&content, &status)
				}); err != nil {
					t.Fatalf("read note: %v", err)
				}
				if status == nil || *status != "failed" || content != "" {
					t.Fatalf("note = (status=%v, content=%q), want (failed, empty)", status, content)
				}
			},
		},
		{
			name: "reflect worker keeps failed state and skips action writes if consent revoked while Gemini runs",
			run: func(t *testing.T) {
				userID := uuid.NewV7()
				bookID := uuid.NewV7()
				reflectionID := uuid.NewV7()
				cleanupUser(t, userID)

				err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Reader', $2)", userID.String(), now); err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status) VALUES ($1, $2, 'Book', 'Author', 'reading')", bookID.String(), userID.String()); err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, "INSERT INTO notes (id, user_id, user_book_id, kind, content) VALUES ($1, $2, $3, 'text', 'A reading note')", uuid.NewV7().String(), userID.String(), bookID.String()); err != nil {
						return err
					}
					_, err := tx.Exec(ctx, "INSERT INTO reflections (id, user_id, user_book_id, version, status) VALUES ($1, $2, $3, 1, 'queued')", reflectionID.String(), userID.String(), bookID.String())
					return err
				})
				if err != nil {
					t.Fatalf("seed reflection: %v", err)
				}

				reflector := &fakeReflector{
					fn: func(context.Context, *tasks.ReflectInput) (*tasks.ReflectResult, error) {
						if err := revokeInDB(userID); err != nil {
							return nil, err
						}
						return &tasks.ReflectResult{
							WhatStayed:       "Should not save",
							SummaryShort:     "Should not save",
							SuggestedActions: []string{"Should not save action"},
							Model:            tasks.DefaultAIModel,
							InputTokens:      100,
							OutputTokens:     20,
							CostMicros:       50,
						}, nil
					},
				}
				worker := tasks.NewReflectWorker(&tasks.ReflectWorkerConfig{
					Pool:      pool,
					Reflector: reflector,
					Now:       func() time.Time { return now },
				})

				if err := worker.Handle(ctx, &tasks.ReflectTaskPayload{
					UserID:         userID.String(),
					UserBookID:     bookID.String(),
					ReflectionID:   reflectionID.String(),
					IdempotencyKey: "reflect:midflight:" + reflectionID.String(),
				}, 0); err != nil {
					t.Fatalf("Handle: %v", err)
				}

				var (
					status      string
					summary     *string
					actionCount int
				)
				if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					if err := tx.QueryRow(ctx, "SELECT status, summary_short FROM reflections WHERE id = $1", reflectionID.String()).Scan(&status, &summary); err != nil {
						return err
					}
					return tx.QueryRow(ctx, "SELECT count(*) FROM reflection_actions WHERE user_book_id = $1", bookID.String()).Scan(&actionCount)
				}); err != nil {
					t.Fatalf("read reflection: %v", err)
				}
				if status != "failed" || summary != nil || actionCount != 0 {
					t.Fatalf("reflection = (status=%q, summary=%v, actions=%d), want (failed, nil, 0)", status, summary, actionCount)
				}
			},
		},
		{
			name: "insight worker keeps failed state if consent revoked while Gemini runs",
			run: func(t *testing.T) {
				userID := uuid.NewV7()
				bookID := uuid.NewV7()
				snapshotID := uuid.NewV7()
				cleanupUser(t, userID)

				err := db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
					if _, err := tx.Exec(ctx, "INSERT INTO users (id, display_name, ai_consent_at) VALUES ($1, 'Reader', $2)", userID.String(), now); err != nil {
						return err
					}
					if _, err := tx.Exec(ctx, "INSERT INTO user_books (id, user_id, title, author, status, finished_at) VALUES ($1, $2, 'Book', 'Author', 'read', $3)", bookID.String(), userID.String(), now); err != nil {
						return err
					}
					_, err := tx.Exec(ctx, "INSERT INTO insight_snapshots (id, user_id, period, status) VALUES ($1, $2, 'year', 'queued')", snapshotID.String(), userID.String())
					return err
				})
				if err != nil {
					t.Fatalf("seed insight: %v", err)
				}

				gen := &fakeInsightGenerator{
					fn: func(context.Context, *tasks.InsightInput) (*tasks.InsightResult, error) {
						if err := revokeInDB(userID); err != nil {
							return nil, err
						}
						return &tasks.InsightResult{
							KeyInsight:   "Should not save insight",
							Model:        tasks.DefaultAIModel,
							InputTokens:  100,
							OutputTokens: 20,
							CostMicros:   50,
						}, nil
					},
				}
				worker := tasks.NewInsightWorker(&tasks.InsightWorkerConfig{
					Pool:      pool,
					Generator: gen,
					Now:       func() time.Time { return now },
				})

				if err := worker.Handle(ctx, &tasks.InsightTaskPayload{
					UserID:         userID.String(),
					SnapshotID:     snapshotID.String(),
					Period:         "year",
					IdempotencyKey: "insight:midflight:" + snapshotID.String(),
				}, 0); err != nil {
					t.Fatalf("Handle: %v", err)
				}

				var (
					status     string
					keyInsight *string
				)
				if err := db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					return tx.QueryRow(ctx, "SELECT status, key_insight FROM insight_snapshots WHERE id = $1", snapshotID.String()).Scan(&status, &keyInsight)
				}); err != nil {
					t.Fatalf("read insight: %v", err)
				}
				if status != "failed" || keyInsight != nil {
					t.Fatalf("insight = (status=%q, keyInsight=%v), want (failed, nil)", status, keyInsight)
				}
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, tc.run)
	}
}
