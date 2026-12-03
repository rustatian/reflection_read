package billing

import (
	"cmp"
	"encoding/json/v2"
	"errors"
	"io"
	"log/slog"
	"net/http"
)

const (
	revenueCatWebhookPath = "/v1/webhooks/revenuecat"
	maxWebhookBodyBytes   = 256 << 10
)

type apiErrorDetail struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

type apiErrorResponse struct {
	Error apiErrorDetail `json:"error"`
}

// RegisterWebhookRoute mounts POST /v1/webhooks/revenuecat with constant-time secret verification.
func RegisterWebhookRoute(mux *http.ServeMux, svc *Service, logger *slog.Logger) {
	log := cmp.Or(logger, slog.Default())

	mux.HandleFunc(revenueCatWebhookPath, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed", "method not allowed")
			return
		}
		if svc == nil || !svc.HasWebhookSecret() {
			writeJSONError(w, http.StatusServiceUnavailable, "service_unavailable", "revenuecat webhook is not configured")
			return
		}

		if !svc.VerifyWebhookAuth(r.Header.Get("Authorization")) {
			writeJSONError(w, http.StatusUnauthorized, "unauthorized", "invalid webhook authorization")
			return
		}

		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxWebhookBodyBytes))
		if err != nil {
			writeJSONError(w, http.StatusBadRequest, "validation_error", "request body could not be read")
			return
		}

		ack, err := svc.HandleWebhook(r.Context(), body)
		if err != nil {
			if errors.Is(err, ErrInvalidWebhook) {
				writeJSONError(w, http.StatusBadRequest, "validation_error", err.Error())
				return
			}
			log.ErrorContext(r.Context(), "revenuecat webhook processing failed", slog.String("error", err.Error()))
			writeJSONError(w, http.StatusServiceUnavailable, "service_unavailable", "webhook processing failed")
			return
		}

		writeJSON(w, http.StatusOK, ack)
	})
}

func writeJSON(w http.ResponseWriter, statusCode int, v any) {
	body, err := json.Marshal(v)
	if err != nil {
		http.Error(w, http.StatusText(http.StatusInternalServerError), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(statusCode)
	_, _ = w.Write(body)
}

func writeJSONError(w http.ResponseWriter, statusCode int, code, message string) {
	writeJSON(w, statusCode, apiErrorResponse{
		Error: apiErrorDetail{
			Code:    code,
			Message: message,
		},
	})
}
