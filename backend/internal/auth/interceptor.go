package auth

import (
	"context"
	"errors"
	"strings"
	"uuid"

	"connectrpc.com/connect"
)

type userIDContextKey struct{}

// AccessTokenVerifier validates a Bearer access token and returns the authenticated user ID.
type AccessTokenVerifier interface {
	Verify(rawToken string) (uuid.UUID, error)
}

// UserIDFromContext returns the authenticated user ID stored by the auth interceptor.
func UserIDFromContext(ctx context.Context) (uuid.UUID, bool) {
	uid, ok := ctx.Value(userIDContextKey{}).(uuid.UUID)
	if !ok || uid == uuid.Nil() {
		return uuid.Nil(), false
	}
	return uid, true
}

type authInterceptor struct {
	verifier AccessTokenVerifier
	public   map[string]struct{}
}

// NewAuthInterceptor validates Bearer JWTs on all Connect and gRPC procedures except publicProcedures.
func NewAuthInterceptor(verifier AccessTokenVerifier, publicProcedures ...string) connect.Interceptor {
	public := make(map[string]struct{}, len(publicProcedures))
	for _, proc := range publicProcedures {
		public[proc] = struct{}{}
	}
	return &authInterceptor{
		verifier: verifier,
		public:   public,
	}
}

func (i *authInterceptor) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		if req.Spec().IsClient {
			return next(ctx, req)
		}
		if _, isPublic := i.public[req.Spec().Procedure]; isPublic {
			return next(ctx, req)
		}

		userID, err := i.authenticate(req.Header().Get("Authorization"))
		if err != nil {
			return nil, err
		}

		ctx = context.WithValue(ctx, userIDContextKey{}, userID)
		return next(ctx, req)
	}
}

func (i *authInterceptor) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return next
}

func (i *authInterceptor) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return func(ctx context.Context, conn connect.StreamingHandlerConn) error {
		if _, isPublic := i.public[conn.Spec().Procedure]; isPublic {
			return next(ctx, conn)
		}

		userID, err := i.authenticate(conn.RequestHeader().Get("Authorization"))
		if err != nil {
			return err
		}

		ctx = context.WithValue(ctx, userIDContextKey{}, userID)
		return next(ctx, conn)
	}
}

func (i *authInterceptor) authenticate(authHeader string) (uuid.UUID, error) {
	rawToken, ok := parseBearerToken(authHeader)
	if !ok || i.verifier == nil {
		return uuid.Nil(), connect.NewError(connect.CodeUnauthenticated, errors.New("missing or invalid bearer token"))
	}

	userID, err := i.verifier.Verify(rawToken)
	if err != nil {
		return uuid.Nil(), connect.NewError(connect.CodeUnauthenticated, errors.New("invalid or expired access token"))
	}

	return userID, nil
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
