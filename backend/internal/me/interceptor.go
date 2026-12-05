package me

import (
	"context"
	"errors"
	"log/slog"

	"connectrpc.com/connect"

	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
)

// AIProcedures returns every ConnectRPC and gRPC procedure that triggers cloud AI processing
// and therefore requires recorded AI consent (users.ai_consent_at IS NOT NULL).
func AIProcedures() []string {
	return []string{
		reflectionreadv1connect.AiServiceTranscribeAudioProcedure,
		reflectionreadv1connect.AiServiceGenerateReflectionProcedure,
		reflectionreadv1connect.AiServiceGenerateInsightProcedure,
		reflectionreadv1connect.AiServiceSuggestBookSkillsProcedure,
		reflectionreadv1connect.BookServiceSuggestSkillsProcedure,
		reflectionreadv1connect.LibraryServiceEnqueueNoteTranscriptionProcedure,
		reflectionreadv1connect.LibraryServiceGenerateBookReflectionProcedure,
		reflectionreadv1connect.InsightServiceRefreshInsightsProcedure,
	}
}

type aiConsentInterceptor struct {
	checker ConsentChecker
	logger  *slog.Logger
	gated   map[string]struct{}
}

// NewAIConsentInterceptor blocks AI RPCs with FAILED_PRECONDITION (consent_required) while users.ai_consent_at is NULL.
// When gatedProcedures is omitted, all procedures from AIProcedures() are enforced.
func NewAIConsentInterceptor(checker ConsentChecker, logger *slog.Logger, gatedProcedures ...string) connect.Interceptor {
	if len(gatedProcedures) == 0 {
		gatedProcedures = AIProcedures()
	}
	if logger == nil {
		logger = slog.Default()
	}

	gated := make(map[string]struct{}, len(gatedProcedures))
	for _, proc := range gatedProcedures {
		gated[proc] = struct{}{}
	}

	return &aiConsentInterceptor{
		checker: checker,
		logger:  logger,
		gated:   gated,
	}
}

func (i *aiConsentInterceptor) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		if req.Spec().IsClient {
			return next(ctx, req)
		}
		if _, isGated := i.gated[req.Spec().Procedure]; !isGated {
			return next(ctx, req)
		}

		if err := i.enforceConsent(ctx); err != nil {
			return nil, err
		}
		return next(ctx, req)
	}
}

func (i *aiConsentInterceptor) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return next
}

func (i *aiConsentInterceptor) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return func(ctx context.Context, conn connect.StreamingHandlerConn) error {
		if _, isGated := i.gated[conn.Spec().Procedure]; !isGated {
			return next(ctx, conn)
		}

		if err := i.enforceConsent(ctx); err != nil {
			return err
		}
		return next(ctx, conn)
	}
}

func (i *aiConsentInterceptor) enforceConsent(ctx context.Context) error {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}
	if i.checker == nil {
		return connect.NewError(connect.CodeUnavailable, errors.New("consent check is not configured"))
	}

	consented, err := i.checker.HasAIConsent(ctx, userID)
	if errors.Is(err, auth.ErrUserNotFound) {
		return connect.NewError(connect.CodeUnauthenticated, errors.New("account no longer exists"))
	}
	if err != nil {
		i.logger.ErrorContext(ctx, "ai consent check failed", slog.String("error", err.Error()))
		return connect.NewError(connect.CodeUnavailable, errors.New("consent check is temporarily unavailable"))
	}
	if !consented {
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("consent_required"))
	}

	return nil
}
