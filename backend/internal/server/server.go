// Package server provides the HTTP handlers for the Reflection Read API.
package server

import (
	"context"
	"encoding/json/v2"
	"net/http"
	"time"
)

const readyCheckTimeout = 2 * time.Second

type statusResponse struct {
	Status string `json:"status"`
}

// NewHandler creates the HTTP handler with liveness and readiness probes and any registered route groups.
// Cloud Run Google Frontend reserves /healthz, so probes use /health and /ready.
func NewHandler(ping func(context.Context) error, registerRoutes ...func(*http.ServeMux)) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) {
		writeStatus(w, http.StatusOK, "ok")
	})
	mux.HandleFunc("GET /ready", func(w http.ResponseWriter, r *http.Request) {
		if ping == nil {
			writeStatus(w, http.StatusServiceUnavailable, "unavailable")
			return
		}

		ctx, cancel := context.WithTimeout(r.Context(), readyCheckTimeout)
		defer cancel()

		if err := ping(ctx); err != nil {
			writeStatus(w, http.StatusServiceUnavailable, "unavailable")
			return
		}
		writeStatus(w, http.StatusOK, "ok")
	})
	for _, register := range registerRoutes {
		if register != nil {
			register(mux)
		}
	}
	return mux
}

func writeStatus(w http.ResponseWriter, code int, status string) {
	body, err := json.Marshal(statusResponse{Status: status})
	if err != nil {
		http.Error(w, http.StatusText(http.StatusInternalServerError), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_, _ = w.Write(body)
}
