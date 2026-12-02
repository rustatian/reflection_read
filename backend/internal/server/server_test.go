package server_test

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/rustatian/reflection_read/backend/internal/server"
)

func TestHealthAndReadinessEndpoints(t *testing.T) {
	t.Parallel()

	errDBDown := errors.New("connection refused")

	tests := []struct {
		name           string
		method         string
		target         string
		ping           func(context.Context) error
		wantStatus     int
		wantBodyStatus string
	}{
		{
			name:           "health returns ok",
			method:         http.MethodGet,
			target:         "/health",
			wantStatus:     http.StatusOK,
			wantBodyStatus: "ok",
		},
		{
			name:       "health rejects POST",
			method:     http.MethodPost,
			target:     "/health",
			wantStatus: http.StatusMethodNotAllowed,
		},
		{
			name:           "ready succeeds when database ping succeeds",
			method:         http.MethodGet,
			target:         "/ready",
			ping:           func(context.Context) error { return nil },
			wantStatus:     http.StatusOK,
			wantBodyStatus: "ok",
		},
		{
			name:           "ready returns 503 when database ping fails",
			method:         http.MethodGet,
			target:         "/ready",
			ping:           func(context.Context) error { return errDBDown },
			wantStatus:     http.StatusServiceUnavailable,
			wantBodyStatus: "unavailable",
		},
		{
			name:           "ready returns 503 when no pinger is configured",
			method:         http.MethodGet,
			target:         "/ready",
			wantStatus:     http.StatusServiceUnavailable,
			wantBodyStatus: "unavailable",
		},
		{
			name:       "unknown route returns 404",
			method:     http.MethodGet,
			target:     "/missing",
			wantStatus: http.StatusNotFound,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			req := httptest.NewRequestWithContext(t.Context(), tc.method, tc.target, nil)
			rec := httptest.NewRecorder()

			server.NewHandler(tc.ping).ServeHTTP(rec, req)

			if rec.Code != tc.wantStatus {
				t.Fatalf("status = %d, want %d (body: %s)", rec.Code, tc.wantStatus, rec.Body.String())
			}

			if tc.wantBodyStatus == "" {
				return
			}

			if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
				t.Fatalf("Content-Type = %q, want %q", ct, "application/json")
			}

			var payload struct {
				Status string `json:"status"`
			}
			if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
				t.Fatalf("unmarshal response body %q: %v", rec.Body.String(), err)
			}
			if payload.Status != tc.wantBodyStatus {
				t.Fatalf("payload.status = %q, want %q", payload.Status, tc.wantBodyStatus)
			}
		})
	}
}
