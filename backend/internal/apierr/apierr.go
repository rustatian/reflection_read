// Package apierr writes JSON error responses that match the OpenAPI ErrorResponse schema.
package apierr

import (
	"encoding/json/v2"
	"net/http"
)

// Error codes defined by the OpenAPI ErrorCode enum.
const (
	CodeValidationError    = "validation_error"
	CodeUnauthorized       = "unauthorized"
	CodeConsentRequired    = "consent_required"
	CodeNotFound           = "not_found"
	CodeMethodNotAllowed   = "method_not_allowed"
	CodeConflict           = "conflict"
	CodePayloadTooLarge    = "payload_too_large"
	CodeQuotaExceeded      = "quota_exceeded"
	CodeRateLimited        = "rate_limited"
	CodeServiceUnavailable = "service_unavailable"
)

type errorResponse struct {
	Error errorDetail `json:"error"`
}

type errorDetail struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// Write marshals an OpenAPI ErrorResponse envelope and writes it with the given HTTP status.
func Write(w http.ResponseWriter, status int, code, message string) {
	body, err := json.Marshal(errorResponse{
		Error: errorDetail{
			Code:    code,
			Message: message,
		},
	})
	if err != nil {
		http.Error(w, http.StatusText(http.StatusInternalServerError), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(body)
}
