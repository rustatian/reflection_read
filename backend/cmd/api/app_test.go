package main

import (
	"errors"
	"io"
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
