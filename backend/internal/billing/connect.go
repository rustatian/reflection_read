package billing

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

const maxRPCMessageBytes = 16 << 10

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.BillingService with Bearer JWT authentication.
func RegisterConnectRoutes(mux *http.ServeMux, svc *Service, verifier auth.AccessTokenVerifier) {
	path, handler := reflectionreadv1connect.NewBillingServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(auth.NewAuthInterceptor(verifier)),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) SyncBilling(
	ctx context.Context,
	_ *connect.Request[reflectionreadv1.SyncBillingRequest],
) (*connect.Response[reflectionreadv1.SyncBillingResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	res, err := h.svc.SyncBilling(ctx, userID)
	if err != nil {
		if errors.Is(err, auth.ErrUserNotFound) {
			return nil, connect.NewError(connect.CodeNotFound, errors.New("user not found"))
		}
		h.svc.logger.ErrorContext(ctx, "sync billing failed", slog.String("error", err.Error()))
		return nil, connect.NewError(connect.CodeUnavailable, errors.New("billing service is temporarily unavailable"))
	}

	return connect.NewResponse(&reflectionreadv1.SyncBillingResponse{
		Entitlement: auth.ToProtoEntitlementSummary(&res.Entitlement),
		Quota:       auth.ToProtoQuotaSummary(&res.Quota),
	}), nil
}
