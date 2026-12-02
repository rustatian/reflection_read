package db_test

import (
	"cmp"
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/server"
)

const defaultTestDatabaseURL = "postgres://reflection_read:reflection_read@127.0.0.1:5432/reflection_read?sslmode=disable"

func TestPostgresIntegration(t *testing.T) {
	t.Parallel()

	ctx := t.Context()
	dsn := cmp.Or(os.Getenv("DATABASE_URL"), defaultTestDatabaseURL)

	pool, err := db.Open(ctx, dsn)
	if err != nil {
		t.Fatalf("db.Open failed: %v", err)
	}
	t.Cleanup(pool.Close)

	tests := []struct {
		name string
		run  func(t *testing.T)
	}{
		{
			name: "runs PostgreSQL 18 or newer",
			run: func(t *testing.T) {
				var versionNum int
				if err := pool.QueryRow(t.Context(), "SELECT current_setting('server_version_num')::int").Scan(&versionNum); err != nil {
					t.Fatalf("query server_version_num: %v", err)
				}
				if versionNum < 180000 {
					t.Fatalf("server_version_num = %d, want >= 180000", versionNum)
				}
			},
		},
		{
			name: "enables pg_trgm extension and trigram similarity",
			run: func(t *testing.T) {
				var sim float64
				if err := pool.QueryRow(t.Context(), "SELECT similarity('reflection', 'reflections')").Scan(&sim); err != nil {
					t.Fatalf("query pg_trgm similarity: %v", err)
				}
				if sim <= 0.5 {
					t.Fatalf("similarity = %f, want > 0.5", sim)
				}
			},
		},
		{
			name: "readyz returns 200 against live database",
			run: func(t *testing.T) {
				req := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/readyz", nil)
				rec := httptest.NewRecorder()

				server.NewHandler(pool.Ping).ServeHTTP(rec, req)

				if rec.Code != http.StatusOK {
					t.Fatalf("status = %d, want %d", rec.Code, http.StatusOK)
				}
			},
		},
		{
			name: "readyz returns 503 when request context is canceled",
			run: func(t *testing.T) {
				canceledCtx, cancel := context.WithCancel(t.Context())
				cancel()

				req := httptest.NewRequestWithContext(canceledCtx, http.MethodGet, "/readyz", nil)
				rec := httptest.NewRecorder()

				server.NewHandler(pool.Ping).ServeHTTP(rec, req)

				if rec.Code != http.StatusServiceUnavailable {
					t.Fatalf("status = %d, want %d", rec.Code, http.StatusServiceUnavailable)
				}
			},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, tc.run)
	}
}
