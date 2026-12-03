package tasks

import (
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"
	"uuid"
)

const (
	maxTaskBodyBytes = 64 << 10
	retryCountHeader = "X-CloudTasks-TaskRetryCount"
)

// ErrInvalidTask indicates a permanently malformed or unprocessable task payload (HTTP 400).
var ErrInvalidTask = errors.New("invalid task payload")

type apiErrorDetail struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

type apiErrorResponse struct {
	Error apiErrorDetail `json:"error"`
}

// RegisterTranscribeRoute mounts the OIDC-authenticated POST /internal/tasks/transcribe worker endpoint.
func RegisterTranscribeRoute(
	mux *http.ServeMux,
	verifier OIDCVerifier,
	logger *slog.Logger,
	handle func(ctx context.Context, payload *TranscribeTaskPayload, retryCount int) error,
) {
	registerTaskRoute(mux, transcribeTaskPath, verifier, logger, validateTranscribePayload, handle)
}

// RegisterReflectRoute mounts the OIDC-authenticated POST /internal/tasks/reflect worker endpoint.
func RegisterReflectRoute(
	mux *http.ServeMux,
	verifier OIDCVerifier,
	logger *slog.Logger,
	handle func(ctx context.Context, payload *ReflectTaskPayload, retryCount int) error,
) {
	registerTaskRoute(mux, reflectTaskPath, verifier, logger, validateReflectPayload, handle)
}

// RegisterInsightRoute mounts the OIDC-authenticated POST /internal/tasks/insight worker endpoint.
func RegisterInsightRoute(
	mux *http.ServeMux,
	verifier OIDCVerifier,
	logger *slog.Logger,
	handle func(ctx context.Context, payload *InsightTaskPayload, retryCount int) error,
) {
	registerTaskRoute(mux, insightTaskPath, verifier, logger, validateInsightPayload, handle)
}

func registerTaskRoute[T any](
	mux *http.ServeMux,
	routePath string,
	verifier OIDCVerifier,
	logger *slog.Logger,
	validate func(*T) error,
	handle func(ctx context.Context, payload *T, retryCount int) error,
) {
	if logger == nil {
		logger = slog.Default()
	}

	mux.HandleFunc(routePath, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeTaskError(w, http.StatusMethodNotAllowed, "method_not_allowed", "method not allowed")
			return
		}
		if verifier == nil || handle == nil {
			writeTaskError(w, http.StatusServiceUnavailable, "service_unavailable", "task worker is not configured")
			return
		}

		token, ok := bearerToken(r.Header.Get("Authorization"))
		if !ok {
			writeTaskError(w, http.StatusUnauthorized, "unauthorized", "missing bearer token")
			return
		}

		if err := verifier.Verify(r.Context(), token); err != nil {
			if errors.Is(err, ErrUnauthenticated) {
				writeTaskError(w, http.StatusUnauthorized, "unauthorized", "invalid oidc token")
				return
			}
			if errors.Is(err, ErrForbidden) {
				writeTaskError(w, http.StatusForbidden, "forbidden", "caller is not permitted")
				return
			}
			logger.ErrorContext(r.Context(), "task oidc verification failed", slog.String("route", routePath), slog.String("error", err.Error()))
			writeTaskError(w, http.StatusServiceUnavailable, "service_unavailable", "oidc verification is temporarily unavailable")
			return
		}

		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxTaskBodyBytes))
		if err != nil {
			writeTaskError(w, http.StatusBadRequest, "validation_error", "request body could not be read")
			return
		}

		payload := new(T)
		if err := json.Unmarshal(body, payload, json.RejectUnknownMembers(true)); err != nil {
			writeTaskError(w, http.StatusBadRequest, "validation_error", "invalid json task payload")
			return
		}
		if err := validate(payload); err != nil {
			writeTaskError(w, http.StatusBadRequest, "validation_error", err.Error())
			return
		}

		retryCount := parseRetryCount(r.Header.Get(retryCountHeader))
		if err := handle(r.Context(), payload, retryCount); err != nil {
			if errors.Is(err, ErrInvalidTask) {
				writeTaskError(w, http.StatusBadRequest, "validation_error", err.Error())
				return
			}
			logger.ErrorContext(r.Context(), "task execution failed",
				slog.String("route", routePath),
				slog.Int("retry_count", retryCount),
				slog.String("error", err.Error()),
			)
			writeTaskError(w, http.StatusServiceUnavailable, "service_unavailable", "task processing failed")
			return
		}

		w.WriteHeader(http.StatusNoContent)
	})
}

func bearerToken(header string) (string, bool) {
	prefix, token, ok := strings.Cut(strings.TrimSpace(header), " ")
	if !ok || !strings.EqualFold(prefix, "Bearer") {
		return "", false
	}
	trimmed := strings.TrimSpace(token)
	if trimmed == "" {
		return "", false
	}
	return trimmed, true
}

func parseRetryCount(raw string) int {
	n, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || n < 0 {
		return 0
	}
	return n
}

func writeTaskError(w http.ResponseWriter, statusCode int, code, message string) {
	body, err := json.Marshal(apiErrorResponse{
		Error: apiErrorDetail{
			Code:    code,
			Message: message,
		},
	})
	if err != nil {
		http.Error(w, http.StatusText(http.StatusInternalServerError), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(statusCode)
	_, _ = w.Write(body)
}

func parseUUIDv7(field, raw string) (uuid.UUID, error) {
	uid, err := uuid.Parse(raw)
	if err != nil || uid == uuid.Nil() {
		return uuid.Nil(), fmt.Errorf("%s must be a lowercase RFC 9562 UUIDv7", field)
	}
	if raw != uid.String() || (uid[6]>>4) != 7 || (uid[8]>>6) != 2 {
		return uuid.Nil(), fmt.Errorf("%s must be a lowercase RFC 9562 UUIDv7", field)
	}
	return uid, nil
}

func validateTaskIdempotencyKey(key string) error {
	trimmed := strings.TrimSpace(key)
	n := utf8.RuneCountInString(trimmed)
	if trimmed != key || n < 1 || n > 128 {
		return errors.New("idempotency_key must be between 1 and 128 characters")
	}
	return nil
}
