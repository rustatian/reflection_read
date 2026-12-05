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
)

// Allow up to 4 MiB messages so batched encrypted record pushes fit comfortably.
const maxRPCMessageBytes = 4 << 20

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

func (h *connectHandler) PushRecords(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.PushRecordsRequest],
) (*connect.Response[reflectionreadv1.PushRecordsResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	items := make([]PushRecordItem, 0, len(req.Msg.GetRecords()))
	for _, r := range req.Msg.GetRecords() {
		items = append(items, PushRecordItem{
			RecordID:        r.GetRecordId(),
			ExpectedVersion: r.GetExpectedVersion(),
			Version:         r.GetVersion(),
			Ciphertext:      r.GetCiphertext(),
			Deleted:         r.GetDeleted(),
		})
	}

	res, err := h.svc.PushRecords(ctx, userID, items)
	if err != nil {
		return nil, h.mapError(ctx, "push encrypted records failed", err)
	}

	committed := make([]*reflectionreadv1.EncryptedRecord, 0, len(res.Committed))
	for i := range res.Committed {
		committed = append(committed, toProtoEncryptedRecord(&res.Committed[i]))
	}
	conflicts := make([]*reflectionreadv1.RecordConflict, 0, len(res.Conflicts))
	for i := range res.Conflicts {
		conflicts = append(conflicts, &reflectionreadv1.RecordConflict{
			RecordId:     res.Conflicts[i].RecordID,
			ServerRecord: toProtoEncryptedRecord(&res.Conflicts[i].ServerRecord),
		})
	}

	return connect.NewResponse(&reflectionreadv1.PushRecordsResponse{
		NextCursor: res.NextCursor,
		Committed:  committed,
		Conflicts:  conflicts,
		ServerTime: timestamppb.New(res.ServerTime),
	}), nil
}

func (h *connectHandler) PullRecords(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.PullRecordsRequest],
) (*connect.Response[reflectionreadv1.PullRecordsResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	res, err := h.svc.PullRecords(ctx, userID, req.Msg.GetCursor(), int(req.Msg.GetLimit()))
	if err != nil {
		return nil, h.mapError(ctx, "pull encrypted records failed", err)
	}

	records := make([]*reflectionreadv1.EncryptedRecord, 0, len(res.Records))
	for i := range res.Records {
		records = append(records, toProtoEncryptedRecord(&res.Records[i]))
	}

	protoProfile := auth.ToProtoUserProfile(res.Profile)
	return connect.NewResponse(&reflectionreadv1.PullRecordsResponse{
		NextCursor:  res.NextCursor,
		HasMore:     res.HasMore,
		ServerTime:  timestamppb.New(res.ServerTime),
		Records:     records,
		Profile:     protoProfile,
		Entitlement: protoProfile.GetEntitlement(),
	}), nil
}

func (h *connectHandler) InitBlobUpload(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.InitBlobUploadRequest],
) (*connect.Response[reflectionreadv1.InitBlobUploadResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	upload, err := h.svc.InitBlobUpload(ctx, userID, req.Msg.GetBlobId(), req.Msg.GetSizeBytes())
	if err != nil {
		return nil, h.mapError(ctx, "init encrypted blob upload failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.InitBlobUploadResponse{
		Upload: &reflectionreadv1.SignedUpload{
			ObjectKey:     upload.ObjectKey,
			UploadUrl:     upload.UploadURL,
			UploadHeaders: upload.UploadHeaders,
			ExpiresAt:     timestamppb.New(upload.ExpiresAt),
			MaxBytes:      upload.MaxBytes,
		},
	}), nil
}

func (h *connectHandler) GetBlobDownloadURL(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GetBlobDownloadURLRequest],
) (*connect.Response[reflectionreadv1.GetBlobDownloadURLResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	dl, err := h.svc.GetBlobDownloadURL(ctx, userID, req.Msg.GetBlobId())
	if err != nil {
		return nil, h.mapError(ctx, "get encrypted blob download url failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.GetBlobDownloadURLResponse{
		DownloadUrl: dl.DownloadURL,
		ExpiresAt:   timestamppb.New(dl.ExpiresAt),
	}), nil
}

func (h *connectHandler) DeleteBlob(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.DeleteBlobRequest],
) (*connect.Response[reflectionreadv1.DeleteBlobResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	if err := h.svc.DeleteBlob(ctx, userID, req.Msg.GetBlobId()); err != nil {
		return nil, h.mapError(ctx, "delete encrypted blob failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.DeleteBlobResponse{}), nil
}

func (h *connectHandler) mapError(ctx context.Context, msg string, err error) error {
	switch {
	case errors.Is(err, ErrInvalidInput):
		return connect.NewError(connect.CodeInvalidArgument, err)
	case errors.Is(err, ErrBlobNotFound):
		return connect.NewError(connect.CodeNotFound, err)
	case errors.Is(err, ErrBlobQuotaExceeded):
		return connect.NewError(connect.CodeResourceExhausted, err)
	case errors.Is(err, auth.ErrProRequired):
		return connect.NewError(connect.CodePermissionDenied, errors.New("pro_required"))
	case errors.Is(err, auth.ErrUserNotFound):
		return connect.NewError(connect.CodeNotFound, errors.New("user profile not found"))
	default:
		h.svc.logger.ErrorContext(ctx, msg, slog.String("error", err.Error()))
		return connect.NewError(connect.CodeUnavailable, errors.New("sync service is temporarily unavailable"))
	}
}

func toProtoEncryptedRecord(rec *EncryptedRecord) *reflectionreadv1.EncryptedRecord {
	if rec == nil {
		return nil
	}
	var deletedAt *timestamppb.Timestamp
	if rec.DeletedAt != nil {
		deletedAt = timestamppb.New(*rec.DeletedAt)
	}
	return &reflectionreadv1.EncryptedRecord{
		RecordId:   rec.RecordID,
		Version:    rec.Version,
		Ciphertext: rec.Ciphertext,
		UpdatedAt:  timestamppb.New(rec.UpdatedAt),
		DeletedAt:  deletedAt,
		SyncSeq:    rec.SyncSeq,
	}
}
