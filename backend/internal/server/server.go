// Package server provides the HTTP/2 and ConnectRPC/gRPC handlers for the Reflection Read API.
package server

import (
	"context"
	"encoding/json/v2"
	"net/http"
	"time"

	"connectrpc.com/grpchealth"
)

const readyCheckTimeout = 2 * time.Second

type statusResponse struct {
	Status string `json:"status"`
}

// NewProtocols returns HTTP/1.1 and unencrypted HTTP/2 (h2c) protocols for Cloud Run end-to-end HTTP/2.
func NewProtocols() *http.Protocols {
	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	protocols.SetUnencryptedHTTP2(true)
	return protocols
}

type healthChecker struct {
	ping func(context.Context) error
}

func (c healthChecker) Check(ctx context.Context, req *grpchealth.CheckRequest) (*grpchealth.CheckResponse, error) {
	if req.Service == "" {
		return &grpchealth.CheckResponse{Status: grpchealth.StatusServing}, nil
	}
	if !checkReady(ctx, c.ping) {
		return &grpchealth.CheckResponse{Status: grpchealth.StatusNotServing}, nil
	}
	return &grpchealth.CheckResponse{Status: grpchealth.StatusServing}, nil
}

// NewHandler creates the HTTP handler with HTTP probes, gRPC health checks, and registered route groups.
// Cloud Run Google Frontend reserves /healthz, so HTTP probes use /health and /ready.
func NewHandler(ping func(context.Context) error, registerRoutes ...func(*http.ServeMux)) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) {
		writeStatus(w, http.StatusOK, "ok")
	})
	mux.HandleFunc("GET /ready", func(w http.ResponseWriter, r *http.Request) {
		if !checkReady(r.Context(), ping) {
			writeStatus(w, http.StatusServiceUnavailable, "unavailable")
			return
		}
		writeStatus(w, http.StatusOK, "ok")
	})
	registerLegalRoutes(mux)

	// Expose standard grpc.health.v1.Health/Check for Cloud Run gRPC probes and gRPC clients.
	mux.Handle(grpchealth.NewHandler(healthChecker{ping: ping}))

	for _, register := range registerRoutes {
		if register != nil {
			register(mux)
		}
	}
	return mux
}

func checkReady(ctx context.Context, ping func(context.Context) error) bool {
	if ping == nil {
		return false
	}

	checkCtx, cancel := context.WithTimeout(ctx, readyCheckTimeout)
	defer cancel()
	return ping(checkCtx) == nil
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
