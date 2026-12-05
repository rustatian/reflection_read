package me

import (
	"context"
	"errors"
	"log/slog"
	"net/http"

	"connectrpc.com/connect"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
)

const maxRPCMessageBytes = 64 << 10

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.MeService on mux with Bearer auth enforcement.
func RegisterConnectRoutes(mux *http.ServeMux, svc *Service, verifier auth.AccessTokenVerifier) {
	path, handler := reflectionreadv1connect.NewMeServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(auth.NewAuthInterceptor(verifier)),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) GetMe(
	ctx context.Context,
	_ *connect.Request[reflectionreadv1.GetMeRequest],
) (*connect.Response[reflectionreadv1.GetMeResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	profile, err := h.svc.GetMe(ctx, userID)
	if err != nil {
		return nil, h.mapError(ctx, "get profile failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.GetMeResponse{
		Profile: auth.ToProtoUserProfile(profile),
	}), nil
}

func (h *connectHandler) DeleteMe(
	ctx context.Context,
	_ *connect.Request[reflectionreadv1.DeleteMeRequest],
) (*connect.Response[reflectionreadv1.DeleteMeResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	if err := h.svc.DeleteMe(ctx, userID); err != nil {
		return nil, h.mapError(ctx, "delete account failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.DeleteMeResponse{}), nil
}

func (h *connectHandler) RecordAiConsent(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.RecordAiConsentRequest],
) (*connect.Response[reflectionreadv1.RecordAiConsentResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	profile, err := h.svc.RecordAIConsent(ctx, userID, req.Msg.GetConsentVersion())
	if err != nil {
		return nil, h.mapError(ctx, "record ai consent failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.RecordAiConsentResponse{
		Profile: auth.ToProtoUserProfile(profile),
	}), nil
}

func (h *connectHandler) RevokeAiConsent(
	ctx context.Context,
	_ *connect.Request[reflectionreadv1.RevokeAiConsentRequest],
) (*connect.Response[reflectionreadv1.RevokeAiConsentResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	profile, err := h.svc.RevokeAIConsent(ctx, userID)
	if err != nil {
		return nil, h.mapError(ctx, "revoke ai consent failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.RevokeAiConsentResponse{
		Profile: auth.ToProtoUserProfile(profile),
	}), nil
}

func (h *connectHandler) mapError(ctx context.Context, msg string, err error) error {
	if errors.Is(err, ErrInvalidInput) {
		return connect.NewError(connect.CodeInvalidArgument, err)
	}
	if errors.Is(err, auth.ErrUserNotFound) {
		return connect.NewError(connect.CodeNotFound, errors.New("user profile not found"))
	}

	h.svc.logger.ErrorContext(ctx, msg, slog.String("error", err.Error()))
	return connect.NewError(connect.CodeUnavailable, errors.New("profile service is temporarily unavailable"))
}
