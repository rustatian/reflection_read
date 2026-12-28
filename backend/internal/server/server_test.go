package server_test

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json/v2"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"connectrpc.com/grpchealth"
	"google.golang.org/protobuf/encoding/protowire"

	"github.com/rustatian/reflection_read/backend/internal/server"
)

func newH2CClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetUnencryptedHTTP2(true)
	return &http.Client{
		Transport: &http.Transport{
			Protocols: protocols,
		},
	}
}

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

func TestGRPCHealthOverH2C(t *testing.T) {
	t.Parallel()

	errDBDown := errors.New("db unavailable")

	tests := []struct {
		name       string
		service    string
		ping       func(context.Context) error
		wantStatus grpchealth.Status
	}{
		{
			name:       "overall liveness returns SERVING even without database pinger",
			service:    "",
			ping:       nil,
			wantStatus: grpchealth.StatusServing,
		},
		{
			name:       "named service returns SERVING when database ping succeeds",
			service:    "reflectionread.v1.AuthService",
			ping:       func(context.Context) error { return nil },
			wantStatus: grpchealth.StatusServing,
		},
		{
			name:       "named service returns NOT_SERVING when database ping fails",
			service:    "reflectionread.v1.AuthService",
			ping:       func(context.Context) error { return errDBDown },
			wantStatus: grpchealth.StatusNotServing,
		},
		{
			name:       "named service returns NOT_SERVING when pinger is nil",
			service:    "reflectionread.v1.AuthService",
			ping:       nil,
			wantStatus: grpchealth.StatusNotServing,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			srv := httptest.NewUnstartedServer(server.NewHandler(tc.ping))
			srv.Config.Protocols = server.NewProtocols()
			srv.Start()
			t.Cleanup(srv.Close)

			var protoPayload []byte
			if tc.service != "" {
				protoPayload = protowire.AppendTag(protoPayload, 1, protowire.BytesType)
				protoPayload = protowire.AppendString(protoPayload, tc.service)
			}
			frame := make([]byte, 5+len(protoPayload))
			binary.BigEndian.PutUint32(frame[1:5], uint32(len(protoPayload)))
			copy(frame[5:], protoPayload)

			req, err := http.NewRequestWithContext(
				t.Context(),
				http.MethodPost,
				srv.URL+"/"+grpchealth.HealthV1ServiceName+"/Check",
				bytes.NewReader(frame),
			)
			if err != nil {
				t.Fatalf("build grpc health request: %v", err)
			}
			req.Header.Set("Content-Type", "application/grpc")

			resp, err := newH2CClient().Do(req)
			if err != nil {
				t.Fatalf("grpc health request failed: %v", err)
			}
			defer func() { _ = resp.Body.Close() }()

			body, err := io.ReadAll(resp.Body)
			if err != nil {
				t.Fatalf("read grpc health response: %v", err)
			}
			if resp.ProtoMajor != 2 {
				t.Fatalf("ProtoMajor = %d, want 2 (h2c)", resp.ProtoMajor)
			}
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("status = %d, want 200", resp.StatusCode)
			}
			if grpcStatus := resp.Trailer.Get("Grpc-Status"); grpcStatus != "0" {
				t.Fatalf("Grpc-Status trailer = %q, want %q", grpcStatus, "0")
			}
			if len(body) < 5 {
				t.Fatalf("short gRPC frame: %x", body)
			}
			msgLen := binary.BigEndian.Uint32(body[1:5])
			msg := body[5 : 5+msgLen]
			num, typ, n := protowire.ConsumeTag(msg)
			if num != 1 || typ != protowire.VarintType || n < 0 {
				t.Fatalf("unexpected health response tag (%d, %v, %d)", num, typ, n)
			}
			val, m := protowire.ConsumeVarint(msg[n:])
			if m < 0 {
				t.Fatalf("invalid varint in health response")
			}
			if got := grpchealth.Status(val); got != tc.wantStatus {
				t.Fatalf("health status = %v, want %v", got, tc.wantStatus)
			}
		})
	}
}

func TestLegalHTMLEndpoints(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name              string
		method            string
		target            string
		wantStatus        int
		wantBodySnippets  []string
		forbidBodySnippet []string
	}{
		{
			name:       "privacy returns HTML privacy policy with GDPR Art. 13/14 disclosures and global Vertex AI disclosures",
			method:     http.MethodGet,
			target:     "/privacy",
			wantStatus: http.StatusOK,
			wantBodySnippets: []string{
				"Privacy Policy",
				"2026-12-v2",
				"Valery Piashchynski",
				"Article 6(1)(b)",
				"Article 6(1)(a)",
				"Article 6(1)(f)",
				"Article 7(3)",
				"Vertex AI",
				"gemini-helium",
				"global endpoint",
				"end-to-end encryption",
				"encrypted_records",
				"SpeechAnalyzer",
				"7 days",
				"Standard Contractual Clauses",
				"copies of applicable transfer safeguards",
				"not a statutory requirement",
				"publicly accessible sources",
				"Export my data",
				"Privacy &amp; Data",
				"Delete account",
				"RevenueCat",
				"deletes your opaque RevenueCat customer record",
				"remain dormant and readable",
				"supervisory authority",
				"piashchynski.valery@gmail.com",
			},
			forbidBodySnippet: []string{
				"EU multi-region",
				"gemini-4-hydrogen",
				"gemini-3.5-flash-lite",
				"Cloud KMS",
				"Cloud Tasks",
			},
		},
		{
			name:       "support returns HTML support page with contact and privacy link",
			method:     http.MethodGet,
			target:     "/support",
			wantStatus: http.StatusOK,
			wantBodySnippets: []string{
				"Reflection Read Support",
				"piashchynski.valery@gmail.com",
				"/privacy",
				"Privacy &amp; Data",
				"Cloud AI features",
				"offline JSON archive",
				"$2.99/month",
				"remains dormant and readable",
			},
			forbidBodySnippet: []string{
				"Privacy &amp; GDPR",
				"crypto-shred",
				"AI Features &amp; Consent",
			},
		},
		{
			name:       "privacy rejects POST",
			method:     http.MethodPost,
			target:     "/privacy",
			wantStatus: http.StatusMethodNotAllowed,
		},
		{
			name:       "support rejects POST",
			method:     http.MethodPost,
			target:     "/support",
			wantStatus: http.StatusMethodNotAllowed,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			req := httptest.NewRequestWithContext(t.Context(), tc.method, tc.target, nil)
			rec := httptest.NewRecorder()

			server.NewHandler(nil).ServeHTTP(rec, req)

			if rec.Code != tc.wantStatus {
				t.Fatalf("status = %d, want %d", rec.Code, tc.wantStatus)
			}
			if tc.wantStatus != http.StatusOK {
				return
			}

			if ct := rec.Header().Get("Content-Type"); ct != "text/html; charset=utf-8" {
				t.Fatalf("Content-Type = %q, want %q", ct, "text/html; charset=utf-8")
			}
			if nosniff := rec.Header().Get("X-Content-Type-Options"); nosniff != "nosniff" {
				t.Fatalf("X-Content-Type-Options = %q, want %q", nosniff, "nosniff")
			}
			if csp := rec.Header().Get("Content-Security-Policy"); !strings.Contains(csp, "default-src 'none'") {
				t.Fatalf("Content-Security-Policy = %q, want default-src 'none'", csp)
			}

			body := rec.Body.String()
			for _, snippet := range tc.wantBodySnippets {
				if !strings.Contains(body, snippet) {
					t.Fatalf("body for %s missing %q", tc.target, snippet)
				}
			}
			for _, forbidden := range tc.forbidBodySnippet {
				if strings.Contains(body, forbidden) {
					t.Fatalf("body for %s must not contain %q", tc.target, forbidden)
				}
			}
		})
	}
}
