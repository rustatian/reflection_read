// Package vault stores client-side E2EE key-wrapping metadata in PostgreSQL.
package vault

import (
	"context"
	"errors"
	"log/slog"
	"net/http"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
)

const maxRPCMessageBytes = 64 << 10

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.VaultService with Bearer JWT authentication.
func RegisterConnectRoutes(mux *http.ServeMux, svc *Service, verifier auth.AccessTokenVerifier) {
	path, handler := reflectionreadv1connect.NewVaultServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(auth.NewAuthInterceptor(verifier)),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) GetVault(
	ctx context.Context,
	_ *connect.Request[reflectionreadv1.GetVaultRequest],
) (*connect.Response[reflectionreadv1.GetVaultResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	v, err := h.svc.GetVault(ctx, userID)
	if err != nil {
		return nil, h.mapError(ctx, "get vault", err)
	}
	return connect.NewResponse(&reflectionreadv1.GetVaultResponse{
		Vault: toProtoVault(v),
	}), nil
}

func (h *connectHandler) CreateVault(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.CreateVaultRequest],
) (*connect.Response[reflectionreadv1.CreateVaultResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	v, err := h.svc.CreateVault(ctx, userID, &CreateVaultInput{
		VaultVersion:     req.Msg.GetVaultVersion(),
		KDFID:            req.Msg.GetKdfId(),
		RecoverySalt:     req.Msg.GetRecoverySalt(),
		WrappedMasterKey: req.Msg.GetWrappedMasterKey(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "create vault", err)
	}
	return connect.NewResponse(&reflectionreadv1.CreateVaultResponse{
		Vault: toProtoVault(v),
	}), nil
}

func (h *connectHandler) RotateRecoveryKey(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.RotateRecoveryKeyRequest],
) (*connect.Response[reflectionreadv1.RotateRecoveryKeyResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	v, err := h.svc.RotateRecoveryKey(ctx, userID, &RotateRecoveryKeyInput{
		ExpectedRecoveryKeyVersion: req.Msg.GetExpectedRecoveryKeyVersion(),
		KDFID:                      req.Msg.GetKdfId(),
		RecoverySalt:               req.Msg.GetRecoverySalt(),
		WrappedMasterKey:           req.Msg.GetWrappedMasterKey(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "rotate recovery key", err)
	}
	return connect.NewResponse(&reflectionreadv1.RotateRecoveryKeyResponse{
		Vault: toProtoVault(v),
	}), nil
}

func (h *connectHandler) mapError(ctx context.Context, op string, err error) error {
	switch {
	case errors.Is(err, ErrInvalidInput):
		return connect.NewError(connect.CodeInvalidArgument, err)
	case errors.Is(err, ErrVaultNotFound), errors.Is(err, auth.ErrUserNotFound):
		return connect.NewError(connect.CodeNotFound, errors.New("vault not found"))
	case errors.Is(err, ErrVaultAlreadyExists):
		return connect.NewError(connect.CodeAlreadyExists, errors.New("vault already exists"))
	case errors.Is(err, ErrVersionConflict):
		return connect.NewError(connect.CodeFailedPrecondition, errors.New("recovery key version conflict"))
	case errors.Is(err, auth.ErrProRequired):
		return connect.NewError(connect.CodePermissionDenied, errors.New("pro_required"))
	default:
		h.svc.logger.ErrorContext(ctx, op+" failed", slog.String("error", err.Error()))
		return connect.NewError(connect.CodeUnavailable, errors.New("vault service is temporarily unavailable"))
	}
}

func toProtoVault(v *UserVault) *reflectionreadv1.UserVault {
	return &reflectionreadv1.UserVault{
		VaultVersion:       v.VaultVersion,
		KdfId:              v.KDFID,
		RecoverySalt:       v.RecoverySalt,
		WrappedMasterKey:   v.WrappedMasterKey,
		RecoveryKeyVersion: v.RecoveryKeyVersion,
		CreatedAt:          timestamppb.New(v.CreatedAt),
		UpdatedAt:          timestamppb.New(v.UpdatedAt),
	}
}
