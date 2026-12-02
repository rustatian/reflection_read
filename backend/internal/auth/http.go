package auth

import (
	"encoding/json/v2"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"unicode/utf8"

	"github.com/rustatian/reflection_read/backend/internal/apierr"
)

const (
	maxAuthRequestBodyBytes = 64 << 10
	minNonceLength          = 8
	maxNonceLength          = 256
	maxDisplayNameLength    = 120
	minRefreshTokenLength   = 16
)

type appleAuthRequest struct {
	IDToken           string  `json:"id_token"`
	AuthorizationCode string  `json:"authorization_code"`
	Nonce             string  `json:"nonce"`
	DisplayName       *string `json:"display_name"`
}

type googleAuthRequest struct {
	IDToken string `json:"id_token"`
	Nonce   string `json:"nonce"`
}

type refreshTokenRequest struct {
	RefreshToken string `json:"refresh_token"`
}

type httpHandler struct {
	svc *Service
}

// RegisterRoutes attaches the /v1/auth/* HTTP endpoints to mux.
func RegisterRoutes(mux *http.ServeMux, svc *Service, verifier AccessTokenVerifier) {
	h := &httpHandler{svc: svc}
	mux.HandleFunc("POST /v1/auth/apple", h.handleApple)
	mux.HandleFunc("POST /v1/auth/google", h.handleGoogle)
	mux.HandleFunc("POST /v1/auth/refresh", h.handleRefresh)
	mux.Handle("POST /v1/auth/logout", RequireAuth(verifier)(http.HandlerFunc(h.handleLogout)))
}

func (h *httpHandler) handleApple(w http.ResponseWriter, r *http.Request) {
	var req appleAuthRequest
	if !decodeJSON(w, r, &req) {
		return
	}

	if strings.TrimSpace(req.IDToken) == "" || strings.TrimSpace(req.AuthorizationCode) == "" {
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "id_token and authorization_code are required.")
		return
	}
	if !validNonce(req.Nonce) {
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "nonce must be between 8 and 256 characters.")
		return
	}

	var displayName string
	if req.DisplayName != nil {
		if utf8.RuneCountInString(*req.DisplayName) > maxDisplayNameLength {
			apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "display_name must be at most 120 characters.")
			return
		}
		displayName = *req.DisplayName
	}

	resp, err := h.svc.SignInWithApple(r.Context(), req.IDToken, req.AuthorizationCode, req.Nonce, displayName)
	if err != nil {
		h.writeAuthError(w, r, "apple sign-in failed", err)
		return
	}

	writeJSON(w, http.StatusOK, resp)
}

func (h *httpHandler) handleGoogle(w http.ResponseWriter, r *http.Request) {
	var req googleAuthRequest
	if !decodeJSON(w, r, &req) {
		return
	}

	if strings.TrimSpace(req.IDToken) == "" {
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "id_token is required.")
		return
	}
	if !validNonce(req.Nonce) {
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "nonce must be between 8 and 256 characters.")
		return
	}

	resp, err := h.svc.SignInWithGoogle(r.Context(), req.IDToken, req.Nonce)
	if err != nil {
		h.writeAuthError(w, r, "google sign-in failed", err)
		return
	}

	writeJSON(w, http.StatusOK, resp)
}

func (h *httpHandler) handleRefresh(w http.ResponseWriter, r *http.Request) {
	var req refreshTokenRequest
	if !decodeJSON(w, r, &req) {
		return
	}

	if utf8.RuneCountInString(req.RefreshToken) < minRefreshTokenLength {
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "refresh_token must be at least 16 characters.")
		return
	}

	resp, err := h.svc.Refresh(r.Context(), req.RefreshToken)
	if err != nil {
		h.writeAuthError(w, r, "refresh session failed", err)
		return
	}

	writeJSON(w, http.StatusOK, resp)
}

func (h *httpHandler) handleLogout(w http.ResponseWriter, r *http.Request) {
	userID, ok := UserIDFromContext(r.Context())
	if !ok {
		apierr.Write(w, http.StatusUnauthorized, apierr.CodeUnauthorized, "Authentication required.")
		return
	}

	var req refreshTokenRequest
	if !decodeJSON(w, r, &req) {
		return
	}
	if utf8.RuneCountInString(req.RefreshToken) < minRefreshTokenLength {
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "refresh_token must be at least 16 characters.")
		return
	}

	if err := h.svc.Logout(r.Context(), userID, req.RefreshToken); err != nil {
		h.writeAuthError(w, r, "logout failed", err)
		return
	}

	w.WriteHeader(http.StatusNoContent)
}

func (h *httpHandler) writeAuthError(w http.ResponseWriter, r *http.Request, msg string, err error) {
	if errors.Is(err, ErrInvalidToken) {
		apierr.Write(w, http.StatusUnauthorized, apierr.CodeUnauthorized, "Authentication failed.")
		return
	}

	h.svc.logger.ErrorContext(r.Context(), msg, slog.String("error", err.Error()))
	apierr.Write(w, http.StatusServiceUnavailable, apierr.CodeServiceUnavailable, "Authentication service is temporarily unavailable.")
}

func decodeJSON(w http.ResponseWriter, r *http.Request, dst any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, maxAuthRequestBodyBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		if _, tooLarge := errors.AsType[*http.MaxBytesError](err); tooLarge {
			apierr.Write(w, http.StatusRequestEntityTooLarge, apierr.CodePayloadTooLarge, "Request body is too large.")
			return false
		}
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "Invalid request body.")
		return false
	}

	if err := json.Unmarshal(body, dst, json.RejectUnknownMembers(true)); err != nil {
		apierr.Write(w, http.StatusBadRequest, apierr.CodeValidationError, "Invalid JSON request body.")
		return false
	}
	return true
}

func validNonce(nonce string) bool {
	if strings.TrimSpace(nonce) == "" {
		return false
	}
	n := utf8.RuneCountInString(nonce)
	return n >= minNonceLength && n <= maxNonceLength
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	body, err := json.Marshal(payload)
	if err != nil {
		apierr.Write(w, http.StatusServiceUnavailable, apierr.CodeServiceUnavailable, "Failed to encode response.")
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_, _ = w.Write(body)
}
