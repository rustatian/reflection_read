package main

import (
	"bytes"
	"encoding/json/v2"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
)

type recordingCloser struct {
	name   string
	closed *[]string
	err    error
}

func (r recordingCloser) Close() error {
	*r.closed = append(*r.closed, r.name)
	return r.err
}

func TestAPIAppCloseAndProbeOnlyHandler(t *testing.T) {
	t.Parallel()

	t.Run("closes resources in reverse registration order and joins errors", func(t *testing.T) {
		t.Parallel()

		errFirst := errors.New("close first failed")
		errThird := errors.New("close third failed")
		var order []string

		app := &apiApp{
			closers: []io.Closer{
				recordingCloser{name: "first", closed: &order, err: errFirst},
				recordingCloser{name: "second", closed: &order},
				recordingCloser{name: "third", closed: &order, err: errThird},
			},
		}

		err := app.Close()
		wantOrder := []string{"third", "second", "first"}
		if !slices.Equal(order, wantOrder) {
			t.Fatalf("close order = %v, want %v", order, wantOrder)
		}
		if !errors.Is(err, errFirst) || !errors.Is(err, errThird) {
			t.Fatalf("Close() error = %v, want joined %v and %v", err, errFirst, errThird)
		}
	})

	t.Run("zero-value apiApp serves health probes and closes without error", func(t *testing.T) {
		t.Parallel()

		app := new(apiApp)
		if err := app.Close(); err != nil {
			t.Fatalf("Close() = %v, want nil", err)
		}

		rec := httptest.NewRecorder()
		req := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/health", nil)
		app.Handler(nil).ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("GET /health status = %d, want 200", rec.Code)
		}
	})
}

func TestInitBillingWiresCustomerDeleter(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name       string
		cfg        apiConfig
		wantClient bool
	}{
		{
			name:       "leaves RevenueCat and BillingDeleter nil when api key is empty",
			cfg:        apiConfig{},
			wantClient: false,
		},
		{
			name: "wires RevenueCat client into both billing and me services when api key is set",
			cfg: apiConfig{
				RevenueCatAPIKey:               "sk_test_rc_v2_key",
				RevenueCatProjectID:            "proj48524acb",
				RevenueCatEntitlementID:        "entl12345678",
				RevenueCatEntitlementLookupKey: "reflection_read_pro",
			},
			wantClient: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			app := new(apiApp)
			deps := new(appDeps)
			if err := app.initBilling(&tc.cfg, deps); err != nil {
				t.Fatalf("initBilling: %v", err)
			}
			if (deps.billing.RevenueCat != nil) != tc.wantClient {
				t.Fatalf("deps.billing.RevenueCat != nil is %v, want %v", deps.billing.RevenueCat != nil, tc.wantClient)
			}
			if (deps.me.BillingDeleter != nil) != tc.wantClient {
				t.Fatalf("deps.me.BillingDeleter != nil is %v, want %v", deps.me.BillingDeleter != nil, tc.wantClient)
			}
		})
	}
}

func TestNewCloudLoggerMapsLevelToSeverity(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name         string
		level        slog.Level
		wantSeverity string
	}{
		{name: "info maps to INFO", level: slog.LevelInfo, wantSeverity: "INFO"},
		{name: "warn maps to WARNING", level: slog.LevelWarn, wantSeverity: "WARNING"},
		{name: "error maps to ERROR", level: slog.LevelError, wantSeverity: "ERROR"},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var buf bytes.Buffer
			logger := newCloudLogger(&buf)
			logger.Log(t.Context(), tc.level, "probe message")

			var entry map[string]any
			if err := json.Unmarshal(buf.Bytes(), &entry); err != nil {
				t.Fatalf("unmarshal log entry: %v (raw=%s)", err, buf.String())
			}
			if _, hasLevel := entry["level"]; hasLevel {
				t.Errorf("log entry unexpectedly contains level key: %v", entry)
			}
			if got := entry["severity"]; got != tc.wantSeverity {
				t.Errorf("severity = %v, want %q", got, tc.wantSeverity)
			}
		})
	}

	t.Run("preserves nested group level attributes", func(t *testing.T) {
		t.Parallel()

		var buf bytes.Buffer
		logger := newCloudLogger(&buf).WithGroup("req")
		logger.WarnContext(t.Context(), "nested level", slog.String("level", "gold"))

		var entry struct {
			Severity string `json:"severity"`
			Req      struct {
				Level string `json:"level"`
			} `json:"req"`
		}
		if err := json.Unmarshal(buf.Bytes(), &entry); err != nil {
			t.Fatalf("unmarshal log entry: %v (raw=%s)", err, buf.String())
		}
		if entry.Severity != "WARNING" {
			t.Errorf("severity = %q, want WARNING", entry.Severity)
		}
		if entry.Req.Level != "gold" {
			t.Errorf("req.level = %q, want gold", entry.Req.Level)
		}
	})
}
