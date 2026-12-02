package auth

import (
	"context"
	"net/http"
	"strings"
	"uuid"

	"github.com/rustatian/reflection_read/backend/internal/apierr"
)

type userIDContextKey struct{}

// AccessTokenVerifier validates a Bearer access token and returns the authenticated user ID.
type AccessTokenVerifier interface {
	Verify(rawToken string) (uuid.UUID, error)
}

// UserIDFromContext returns the authenticated user ID stored by RequireAuth.
func UserIDFromContext(ctx context.Context) (uuid.UUID, bool) {
	uid, ok := ctx.Value(userIDContextKey{}).(uuid.UUID)
	if !ok || uid == uuid.Nil() {
		return uuid.Nil(), false
	}
	return uid, true
}

// RequireAuth validates the Authorization Bearer token and attaches the user ID to the request context.
func RequireAuth(verifier AccessTokenVerifier) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			rawToken, ok := parseBearerToken(r.Header.Get("Authorization"))
			if !ok || verifier == nil {
				apierr.Write(w, http.StatusUnauthorized, apierr.CodeUnauthorized, "Missing or invalid Bearer token.")
				return
			}

			userID, err := verifier.Verify(rawToken)
			if err != nil {
				apierr.Write(w, http.StatusUnauthorized, apierr.CodeUnauthorized, "Invalid or expired access token.")
				return
			}

			ctx := context.WithValue(r.Context(), userIDContextKey{}, userID)
			next.ServeHTTP(w, r.WithContext(ctx))
		})
	}
}

func parseBearerToken(header string) (string, bool) {
	scheme, token, found := strings.Cut(header, " ")
	if !found || !strings.EqualFold(scheme, "Bearer") {
		return "", false
	}
	if token == "" || strings.ContainsAny(token, " \t\r\n") {
		return "", false
	}
	return token, true
}
