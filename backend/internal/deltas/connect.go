package deltas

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
	"github.com/rustatian/reflection_read/backend/internal/insights"
	"github.com/rustatian/reflection_read/backend/internal/library"
)

const maxRPCMessageBytes = 64 << 10

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.SyncService with Bearer JWT auth.
func RegisterConnectRoutes(mux *http.ServeMux, svc *Service, verifier auth.AccessTokenVerifier) {
	path, handler := reflectionreadv1connect.NewSyncServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(auth.NewAuthInterceptor(verifier)),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) PullDelta(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.PullDeltaRequest],
) (*connect.Response[reflectionreadv1.PullDeltaResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	res, err := h.svc.PullDelta(ctx, userID, req.Msg.GetCursor(), int(req.Msg.GetLimit()))
	if err != nil {
		return nil, h.mapError(ctx, "pull sync delta failed", err)
	}

	books := make([]*reflectionreadv1.UserBook, 0, len(res.Books))
	for _, b := range res.Books {
		books = append(books, library.ToProtoUserBook(b))
	}
	skills := make([]*reflectionreadv1.UserSkill, 0, len(res.Skills))
	for _, sk := range res.Skills {
		skills = append(skills, library.ToProtoUserSkill(sk))
	}
	notes := make([]*reflectionreadv1.Note, 0, len(res.Notes))
	for _, n := range res.Notes {
		notes = append(notes, library.ToProtoNote(n))
	}
	reflections := make([]*reflectionreadv1.Reflection, 0, len(res.Reflections))
	for _, r := range res.Reflections {
		reflections = append(reflections, library.ToProtoReflection(r))
	}
	actions := make([]*reflectionreadv1.ReflectionAction, 0, len(res.Actions))
	for _, a := range res.Actions {
		actions = append(actions, library.ToProtoReflectionAction(a))
	}
	snapshots := make([]*reflectionreadv1.InsightSnapshot, 0, len(res.InsightSnapshots))
	for _, sn := range res.InsightSnapshots {
		snapshots = append(snapshots, insights.ToProtoSnapshot(sn))
	}

	protoProfile := auth.ToProtoUserProfile(res.Profile)
	return connect.NewResponse(&reflectionreadv1.PullDeltaResponse{
		NextCursor:       res.NextCursor,
		HasMore:          res.HasMore,
		ServerTime:       timestamppb.New(res.ServerTime),
		Books:            books,
		Skills:           skills,
		Notes:            notes,
		Reflections:      reflections,
		Actions:          actions,
		InsightSnapshots: snapshots,
		Profile:          protoProfile,
		Entitlement:      protoProfile.GetEntitlement(),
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
	return connect.NewError(connect.CodeUnavailable, errors.New("sync service is temporarily unavailable"))
}
