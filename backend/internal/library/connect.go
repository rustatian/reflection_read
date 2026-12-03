package library

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/me"
)

const (
	// Allow up to 256 KiB so 20,000-rune multibyte UTF-8 notes fit safely.
	maxRPCMessageBytes = 256 << 10
	idempotencyHeader  = "Idempotency-Key"
)

type connectHandler struct {
	reflectionreadv1connect.UnimplementedLibraryServiceHandler
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.LibraryService with Bearer JWT auth
// and AI consent enforcement on AI-backed RPCs.
func RegisterConnectRoutes(
	mux *http.ServeMux,
	svc *Service,
	verifier auth.AccessTokenVerifier,
	consentChecker me.ConsentChecker,
	logger *slog.Logger,
) {
	path, handler := reflectionreadv1connect.NewLibraryServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(
			auth.NewAuthInterceptor(verifier),
			me.NewAIConsentInterceptor(consentChecker, logger),
		),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) ListBooks(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.ListBooksRequest],
) (*connect.Response[reflectionreadv1.ListBooksResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}

	status, err := parseOptionalReadingStatus(req.Msg.GetStatus())
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	out, err := h.svc.ListBooks(ctx, userID, &ListBooksInput{
		Status: status,
		Cursor: req.Msg.Cursor,
		Limit:  int(req.Msg.GetLimit()),
	})
	if err != nil {
		return nil, h.mapError(ctx, "list books failed", err)
	}

	items := make([]*reflectionreadv1.UserBook, 0, len(out.Items))
	for _, b := range out.Items {
		items = append(items, ToProtoUserBook(b))
	}

	return connect.NewResponse(&reflectionreadv1.ListBooksResponse{
		Counts: &reflectionreadv1.LibraryCounts{
			Reading:    out.Counts.Reading,
			Read:       out.Counts.Read,
			WantToRead: out.Counts.WantToRead,
			All:        out.Counts.All,
		},
		Items:      items,
		NextCursor: out.NextCursor,
	}), nil
}

func (h *connectHandler) AddBook(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.AddBookRequest],
) (*connect.Response[reflectionreadv1.AddBookResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	status, err := parseRequiredReadingStatus(req.Msg.GetStatus())
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	book, err := h.svc.AddBook(ctx, userID, &AddBookInput{
		ID:            req.Msg.GetId(),
		CatalogBookID: req.Msg.CatalogBookId,
		Title:         req.Msg.GetTitle(),
		Author:        req.Msg.GetAuthor(),
		PublishedYear: req.Msg.PublishedYear,
		PageCount:     req.Msg.PageCount,
		CurrentPage:   req.Msg.GetCurrentPage(),
		Status:        status,
		Skills:        req.Msg.GetSkills(),
		StartedAt:     fromProtoOptionalTime(req.Msg.GetStartedAt()),
		FinishedAt:    fromProtoOptionalTime(req.Msg.GetFinishedAt()),
	}, idem)
	if err != nil {
		return nil, h.mapError(ctx, "add book failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.AddBookResponse{
		Book: ToProtoUserBook(book),
	}), nil
}

func (h *connectHandler) GetBook(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GetBookRequest],
) (*connect.Response[reflectionreadv1.GetBookResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}

	book, err := h.svc.GetBook(ctx, userID, req.Msg.GetId())
	if err != nil {
		return nil, h.mapError(ctx, "get book failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.GetBookResponse{
		Book: ToProtoUserBook(book),
	}), nil
}

func (h *connectHandler) UpdateBook(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.UpdateBookRequest],
) (*connect.Response[reflectionreadv1.UpdateBookResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	input, err := parseUpdateBookRequest(req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	book, err := h.svc.UpdateBook(ctx, userID, input, idem)
	if err != nil {
		return nil, h.mapError(ctx, "update book failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.UpdateBookResponse{
		Book: ToProtoUserBook(book),
	}), nil
}

func (h *connectHandler) DeleteBook(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.DeleteBookRequest],
) (*connect.Response[reflectionreadv1.DeleteBookResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	if err := h.svc.DeleteBook(ctx, userID, req.Msg.GetId(), idem); err != nil {
		return nil, h.mapError(ctx, "delete book failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.DeleteBookResponse{}), nil
}

func (h *connectHandler) InitBookCoverUpload(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.InitBookCoverUploadRequest],
) (*connect.Response[reflectionreadv1.InitBookCoverUploadResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	upload, err := h.svc.InitBookCoverUpload(
		ctx,
		userID,
		req.Msg.GetUserBookId(),
		req.Msg.GetContentType(),
		req.Msg.GetSizeBytes(),
		idem,
	)
	if err != nil {
		return nil, h.mapError(ctx, "init book cover upload failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.InitBookCoverUploadResponse{
		Upload: toProtoSignedUpload(upload),
	}), nil
}

func (h *connectHandler) ListBookNotes(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.ListBookNotesRequest],
) (*connect.Response[reflectionreadv1.ListBookNotesResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}

	kind, err := parseOptionalNoteKind(req.Msg.GetKind())
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	out, err := h.svc.ListBookNotes(ctx, userID, &ListBookNotesInput{
		UserBookID: req.Msg.GetUserBookId(),
		Kind:       kind,
		Cursor:     req.Msg.Cursor,
		Limit:      int(req.Msg.GetLimit()),
	})
	if err != nil {
		return nil, h.mapError(ctx, "list book notes failed", err)
	}

	items := make([]*reflectionreadv1.Note, 0, len(out.Items))
	for _, n := range out.Items {
		items = append(items, ToProtoNote(n))
	}

	return connect.NewResponse(&reflectionreadv1.ListBookNotesResponse{
		Items:      items,
		NextCursor: out.NextCursor,
	}), nil
}

func (h *connectHandler) CreateTextNote(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.CreateTextNoteRequest],
) (*connect.Response[reflectionreadv1.CreateTextNoteResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	note, err := h.svc.CreateTextNote(ctx, userID, &CreateTextNoteInput{
		ID:         req.Msg.GetId(),
		UserBookID: req.Msg.GetUserBookId(),
		Content:    req.Msg.GetContent(),
		CreatedAt:  fromProtoOptionalTime(req.Msg.GetCreatedAt()),
	}, idem)
	if err != nil {
		return nil, h.mapError(ctx, "create text note failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.CreateTextNoteResponse{
		Note: ToProtoNote(note),
	}), nil
}

func (h *connectHandler) InitVoiceNote(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.InitVoiceNoteRequest],
) (*connect.Response[reflectionreadv1.InitVoiceNoteResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	out, err := h.svc.InitVoiceNote(ctx, userID, &InitVoiceNoteInput{
		ID:               req.Msg.GetId(),
		UserBookID:       req.Msg.GetUserBookId(),
		AudioDurationSec: req.Msg.GetAudioDurationSec(),
		AudioSizeBytes:   req.Msg.GetAudioSizeBytes(),
		WaveformPeaks:    req.Msg.GetWaveformPeaks(),
		CreatedAt:        fromProtoOptionalTime(req.Msg.GetCreatedAt()),
	}, idem)
	if err != nil {
		return nil, h.mapError(ctx, "init voice note failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.InitVoiceNoteResponse{
		Note:   ToProtoNote(out.Note),
		Upload: toProtoSignedUpload(out.Upload),
	}), nil
}

func (h *connectHandler) UpdateNote(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.UpdateNoteRequest],
) (*connect.Response[reflectionreadv1.UpdateNoteResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	note, err := h.svc.UpdateNote(ctx, userID, req.Msg.GetId(), req.Msg.GetContent(), idem)
	if err != nil {
		return nil, h.mapError(ctx, "update note failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.UpdateNoteResponse{
		Note: ToProtoNote(note),
	}), nil
}

func (h *connectHandler) DeleteNote(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.DeleteNoteRequest],
) (*connect.Response[reflectionreadv1.DeleteNoteResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	if err := h.svc.DeleteNote(ctx, userID, req.Msg.GetId(), idem); err != nil {
		return nil, h.mapError(ctx, "delete note failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.DeleteNoteResponse{}), nil
}

func (h *connectHandler) EnqueueNoteTranscription(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.EnqueueNoteTranscriptionRequest],
) (*connect.Response[reflectionreadv1.EnqueueNoteTranscriptionResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	note, err := h.svc.EnqueueNoteTranscription(ctx, userID, req.Msg.GetNoteId(), idem)
	if err != nil {
		return nil, h.mapError(ctx, "enqueue note transcription failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.EnqueueNoteTranscriptionResponse{
		Note: ToProtoNote(note),
	}), nil
}

//nolint:revive // Method name matches generated ConnectRPC LibraryServiceHandler interface.
func (h *connectHandler) GetNoteAudioUrl(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GetNoteAudioUrlRequest],
) (*connect.Response[reflectionreadv1.GetNoteAudioUrlResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}

	out, err := h.svc.GetNoteAudioURL(ctx, userID, req.Msg.GetNoteId())
	if err != nil {
		return nil, h.mapError(ctx, "get note audio url failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.GetNoteAudioUrlResponse{
		AudioUrl:  out.AudioURL,
		ExpiresAt: timestamppb.New(out.ExpiresAt),
	}), nil
}

func (h *connectHandler) GenerateBookReflection(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GenerateBookReflectionRequest],
) (*connect.Response[reflectionreadv1.GenerateBookReflectionResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	out, err := h.svc.GenerateBookReflection(ctx, userID, req.Msg.GetUserBookId(), idem)
	if err != nil {
		return nil, h.mapError(ctx, "generate book reflection failed", err)
	}

	actions := make([]*reflectionreadv1.ReflectionAction, 0, len(out.Actions))
	for _, a := range out.Actions {
		actions = append(actions, ToProtoReflectionAction(a))
	}

	return connect.NewResponse(&reflectionreadv1.GenerateBookReflectionResponse{
		Reflection: ToProtoReflection(out.Reflection),
		Actions:    actions,
		Queued:     out.Queued,
	}), nil
}

func (h *connectHandler) GetLatestBookReflection(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GetLatestBookReflectionRequest],
) (*connect.Response[reflectionreadv1.GetLatestBookReflectionResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}

	out, err := h.svc.GetLatestBookReflection(ctx, userID, req.Msg.GetUserBookId())
	if err != nil {
		return nil, h.mapError(ctx, "get latest book reflection failed", err)
	}

	actions := make([]*reflectionreadv1.ReflectionAction, 0, len(out.Actions))
	for _, a := range out.Actions {
		actions = append(actions, ToProtoReflectionAction(a))
	}

	return connect.NewResponse(&reflectionreadv1.GetLatestBookReflectionResponse{
		Reflection: ToProtoReflection(out.Reflection),
		Actions:    actions,
	}), nil
}

func (h *connectHandler) CreateBookAction(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.CreateBookActionRequest],
) (*connect.Response[reflectionreadv1.CreateBookActionResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	action, err := h.svc.CreateBookAction(ctx, userID, &CreateActionInput{
		ID:           req.Msg.GetId(),
		UserBookID:   req.Msg.GetUserBookId(),
		ReflectionID: req.Msg.ReflectionId,
		Text:         req.Msg.GetText(),
		SortOrder:    req.Msg.GetSortOrder(),
	}, idem)
	if err != nil {
		return nil, h.mapError(ctx, "create book action failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.CreateBookActionResponse{
		Action: ToProtoReflectionAction(action),
	}), nil
}

func (h *connectHandler) UpdateAction(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.UpdateActionRequest],
) (*connect.Response[reflectionreadv1.UpdateActionResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	input, err := parseUpdateActionRequest(req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	action, err := h.svc.UpdateAction(ctx, userID, input, idem)
	if err != nil {
		return nil, h.mapError(ctx, "update action failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.UpdateActionResponse{
		Action: ToProtoReflectionAction(action),
	}), nil
}

func (h *connectHandler) DeleteAction(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.DeleteActionRequest],
) (*connect.Response[reflectionreadv1.DeleteActionResponse], error) {
	userID, err := requireAuthUser(ctx)
	if err != nil {
		return nil, err
	}
	idem, err := buildIdempotencyMeta(req.Header(), req.Spec().Procedure, req.Msg)
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	if err := h.svc.DeleteAction(ctx, userID, req.Msg.GetId(), idem); err != nil {
		return nil, h.mapError(ctx, "delete action failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.DeleteActionResponse{}), nil
}

func (h *connectHandler) mapError(ctx context.Context, msg string, err error) error {
	if errors.Is(err, ErrInvalidInput) {
		return connect.NewError(connect.CodeInvalidArgument, err)
	}
	if errors.Is(err, ErrNotFound) {
		return connect.NewError(connect.CodeNotFound, errors.New("resource not found"))
	}
	if errors.Is(err, ErrAlreadyExists) || errors.Is(err, ErrIdempotencyConflict) {
		return connect.NewError(connect.CodeAlreadyExists, err)
	}
	if errors.Is(err, ErrQuotaExceeded) || errors.Is(err, ErrCooldownActive) {
		return connect.NewError(connect.CodeResourceExhausted, err)
	}
	if errors.Is(err, db.ErrDailyAICostLimitExceeded) {
		h.svc.logger.WarnContext(ctx, "daily global ai cost limit tripped", slog.String("context", msg))
		return connect.NewError(connect.CodeUnavailable, errors.New("ai service is temporarily unavailable"))
	}

	h.svc.logger.ErrorContext(ctx, msg, slog.String("error", err.Error()))
	return connect.NewError(connect.CodeUnavailable, errors.New("library service is temporarily unavailable"))
}

func requireAuthUser(ctx context.Context) (uuid.UUID, error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return uuid.Nil(), connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}
	return userID, nil
}

func buildIdempotencyMeta(header http.Header, procedure string, msg proto.Message) (*IdempotencyMeta, error) {
	key := header.Get(idempotencyHeader)
	if key == "" {
		return nil, nil
	}
	meta := &IdempotencyMeta{
		Key:       key,
		Procedure: procedure,
	}
	if err := validateIdempotencyMeta(meta); err != nil {
		return nil, err
	}
	hash, err := hashProtoRequest(msg)
	if err != nil {
		return nil, fmt.Errorf("hash request payload: %w", err)
	}
	meta.RequestHash = hash
	return meta, nil
}

func parseUpdateBookRequest(msg *reflectionreadv1.UpdateBookRequest) (*UpdateBookInput, error) {
	mask := msg.GetUpdateMask()
	if mask == nil || len(mask.GetPaths()) == 0 {
		return nil, errors.New("update_mask with at least one field path is required")
	}

	input := &UpdateBookInput{ID: msg.GetId()}
	for _, path := range mask.GetPaths() {
		switch path {
		case "title":
			input.SetTitle = true
			input.Title = msg.Title
		case "author":
			input.SetAuthor = true
			input.Author = msg.Author
		case "published_year":
			input.SetPublishedYear = true
			input.PublishedYear = msg.PublishedYear
		case "page_count":
			input.SetPageCount = true
			input.PageCount = msg.PageCount
		case "current_page":
			input.SetCurrentPage = true
			input.CurrentPage = msg.CurrentPage
		case "status":
			input.SetStatus = true
			if msg.Status != nil {
				st, err := parseRequiredReadingStatus(*msg.Status)
				if err != nil {
					return nil, err
				}
				input.Status = new(st)
			}
		case "custom_cover_gcs_key":
			input.SetCustomCoverGCSKey = true
			input.CustomCoverGCSKey = msg.CustomCoverGcsKey
		case "skills":
			input.SetSkills = true
			input.Skills = msg.GetSkills()
		case "started_at":
			input.SetStartedAt = true
			input.StartedAt = fromProtoOptionalTime(msg.GetStartedAt())
		case "finished_at":
			input.SetFinishedAt = true
			input.FinishedAt = fromProtoOptionalTime(msg.GetFinishedAt())
		default:
			return nil, fmt.Errorf("unsupported update_mask path %q", path)
		}
	}
	return input, nil
}

func parseUpdateActionRequest(msg *reflectionreadv1.UpdateActionRequest) (*UpdateActionInput, error) {
	mask := msg.GetUpdateMask()
	if mask == nil || len(mask.GetPaths()) == 0 {
		return nil, errors.New("update_mask with at least one field path is required")
	}

	input := &UpdateActionInput{ID: msg.GetId()}
	for _, path := range mask.GetPaths() {
		switch path {
		case "text":
			input.SetText = true
			input.Text = msg.Text
		case "is_completed":
			input.SetIsCompleted = true
			input.IsCompleted = msg.IsCompleted
		case "completed_at":
			input.SetCompletedAt = true
			input.CompletedAt = fromProtoOptionalTime(msg.GetCompletedAt())
		case "is_user_edited":
			input.SetIsUserEdited = true
			input.IsUserEdited = msg.IsUserEdited
		case "sort_order":
			input.SetSortOrder = true
			input.SortOrder = msg.SortOrder
		default:
			return nil, fmt.Errorf("unsupported update_mask path %q", path)
		}
	}
	return input, nil
}

func parseOptionalReadingStatus(st reflectionreadv1.ReadingStatus) (string, error) {
	switch st {
	case reflectionreadv1.ReadingStatus_READING_STATUS_UNSPECIFIED:
		return "", nil
	case reflectionreadv1.ReadingStatus_READING_STATUS_READING:
		return "reading", nil
	case reflectionreadv1.ReadingStatus_READING_STATUS_READ:
		return "read", nil
	case reflectionreadv1.ReadingStatus_READING_STATUS_WANT_TO_READ:
		return "want_to_read", nil
	default:
		return "", fmt.Errorf("unsupported reading status %v", st)
	}
}

func parseRequiredReadingStatus(st reflectionreadv1.ReadingStatus) (string, error) {
	s, err := parseOptionalReadingStatus(st)
	if err != nil {
		return "", err
	}
	if s == "" {
		return "", errors.New("reading status is required")
	}
	return s, nil
}

func parseOptionalNoteKind(k reflectionreadv1.NoteKind) (string, error) {
	switch k {
	case reflectionreadv1.NoteKind_NOTE_KIND_UNSPECIFIED:
		return "", nil
	case reflectionreadv1.NoteKind_NOTE_KIND_TEXT:
		return "text", nil
	case reflectionreadv1.NoteKind_NOTE_KIND_VOICE:
		return "voice", nil
	default:
		return "", fmt.Errorf("unsupported note kind %v", k)
	}
}

// ToProtoReadingStatus converts a SQL reading status string into the Protobuf enum.
func ToProtoReadingStatus(status string) reflectionreadv1.ReadingStatus {
	switch status {
	case "reading":
		return reflectionreadv1.ReadingStatus_READING_STATUS_READING
	case "read":
		return reflectionreadv1.ReadingStatus_READING_STATUS_READ
	case "want_to_read":
		return reflectionreadv1.ReadingStatus_READING_STATUS_WANT_TO_READ
	default:
		return reflectionreadv1.ReadingStatus_READING_STATUS_UNSPECIFIED
	}
}

// ToProtoUserSkill converts a domain UserSkill into its Protobuf message.
func ToProtoUserSkill(s *auth.UserSkill) *reflectionreadv1.UserSkill {
	if s == nil {
		return nil
	}
	return &reflectionreadv1.UserSkill{
		Id:        s.ID,
		Name:      s.Name,
		UpdatedAt: timestamppb.New(s.UpdatedAt),
		DeletedAt: toProtoOptionalTime(s.DeletedAt),
		SyncSeq:   s.SyncSeq,
	}
}

// ToProtoUserBook converts a domain UserBook into its Protobuf message.
func ToProtoUserBook(b *UserBook) *reflectionreadv1.UserBook {
	if b == nil {
		return nil
	}
	skills := make([]*reflectionreadv1.UserSkill, 0, len(b.Skills))
	for i := range b.Skills {
		skills = append(skills, ToProtoUserSkill(&b.Skills[i]))
	}
	return &reflectionreadv1.UserBook{
		Id:              b.ID,
		CatalogBookId:   b.CatalogBookID,
		Title:           b.Title,
		Author:          b.Author,
		PublishedYear:   b.PublishedYear,
		PageCount:       b.PageCount,
		CurrentPage:     b.CurrentPage,
		ProgressPercent: b.ProgressPercent,
		Status:          ToProtoReadingStatus(b.Status),
		CoverUrl:        b.CoverURL,
		Skills:          skills,
		NotesCount:      b.NotesCount,
		StartedAt:       toProtoOptionalTime(b.StartedAt),
		FinishedAt:      toProtoOptionalTime(b.FinishedAt),
		CreatedAt:       timestamppb.New(b.CreatedAt),
		UpdatedAt:       timestamppb.New(b.UpdatedAt),
		DeletedAt:       toProtoOptionalTime(b.DeletedAt),
		SyncSeq:         b.SyncSeq,
	}
}

// ToProtoNote converts a domain Note into its Protobuf message.
func ToProtoNote(n *Note) *reflectionreadv1.Note {
	if n == nil {
		return nil
	}
	return &reflectionreadv1.Note{
		Id:                  n.ID,
		UserBookId:          n.UserBookID,
		Kind:                toProtoNoteKind(n.Kind),
		Content:             n.Content,
		WaveformPeaks:       n.WaveformPeaks,
		AudioDurationSec:    n.AudioDurationSec,
		AudioSizeBytes:      n.AudioSizeBytes,
		TranscriptionStatus: toProtoTranscriptionStatus(n.TranscriptionStatus),
		TranscriptionError:  n.TranscriptionError,
		CreatedAt:           timestamppb.New(n.CreatedAt),
		UpdatedAt:           timestamppb.New(n.UpdatedAt),
		DeletedAt:           toProtoOptionalTime(n.DeletedAt),
		SyncSeq:             n.SyncSeq,
	}
}

// ToProtoReflection converts a domain Reflection into its Protobuf message.
func ToProtoReflection(r *Reflection) *reflectionreadv1.Reflection {
	if r == nil {
		return nil
	}
	return &reflectionreadv1.Reflection{
		Id:                   r.ID,
		UserBookId:           r.UserBookID,
		Version:              r.Version,
		Status:               toProtoReflectionStatus(r.Status),
		WhatStayed:           r.WhatStayed,
		WhereStuck:           r.WhereStuck,
		AhaMoments:           r.AhaMoments,
		PersonalConnections:  r.PersonalConnections,
		SummaryShort:         r.SummaryShort,
		SourceNotesWatermark: r.SourceNotesWatermark,
		GeneratedAt:          toProtoOptionalTime(r.GeneratedAt),
		Stale:                r.Stale,
		UpdatedAt:            timestamppb.New(r.UpdatedAt),
		DeletedAt:            toProtoOptionalTime(r.DeletedAt),
		SyncSeq:              r.SyncSeq,
	}
}

// ToProtoReflectionAction converts a domain ReflectionAction into its Protobuf message.
func ToProtoReflectionAction(a *ReflectionAction) *reflectionreadv1.ReflectionAction {
	if a == nil {
		return nil
	}
	return &reflectionreadv1.ReflectionAction{
		Id:           a.ID,
		UserBookId:   a.UserBookID,
		ReflectionId: a.ReflectionID,
		Text:         a.Text,
		IsCompleted:  a.IsCompleted,
		CompletedAt:  toProtoOptionalTime(a.CompletedAt),
		IsUserEdited: a.IsUserEdited,
		SortOrder:    a.SortOrder,
		UpdatedAt:    timestamppb.New(a.UpdatedAt),
		DeletedAt:    toProtoOptionalTime(a.DeletedAt),
		SyncSeq:      a.SyncSeq,
	}
}

func toProtoSignedUpload(u *SignedUpload) *reflectionreadv1.SignedUpload {
	if u == nil {
		return nil
	}
	return &reflectionreadv1.SignedUpload{
		ObjectKey:     u.ObjectKey,
		UploadUrl:     u.UploadURL,
		UploadHeaders: u.UploadHeaders,
		ExpiresAt:     timestamppb.New(u.ExpiresAt),
		MaxBytes:      u.MaxBytes,
	}
}

func toProtoNoteKind(kind string) reflectionreadv1.NoteKind {
	switch kind {
	case "text":
		return reflectionreadv1.NoteKind_NOTE_KIND_TEXT
	case "voice":
		return reflectionreadv1.NoteKind_NOTE_KIND_VOICE
	default:
		return reflectionreadv1.NoteKind_NOTE_KIND_UNSPECIFIED
	}
}

func toProtoTranscriptionStatus(status *string) reflectionreadv1.TranscriptionStatus {
	if status == nil {
		return reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_UNSPECIFIED
	}
	switch *status {
	case "pending_upload":
		return reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_PENDING_UPLOAD
	case "processing":
		return reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_PROCESSING
	case "ready":
		return reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_READY
	case "failed":
		return reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_FAILED
	default:
		return reflectionreadv1.TranscriptionStatus_TRANSCRIPTION_STATUS_UNSPECIFIED
	}
}

func toProtoReflectionStatus(status string) reflectionreadv1.ReflectionStatus {
	switch status {
	case "queued":
		return reflectionreadv1.ReflectionStatus_REFLECTION_STATUS_QUEUED
	case "processing":
		return reflectionreadv1.ReflectionStatus_REFLECTION_STATUS_PROCESSING
	case "ready":
		return reflectionreadv1.ReflectionStatus_REFLECTION_STATUS_READY
	case "failed":
		return reflectionreadv1.ReflectionStatus_REFLECTION_STATUS_FAILED
	default:
		return reflectionreadv1.ReflectionStatus_REFLECTION_STATUS_UNSPECIFIED
	}
}

func fromProtoOptionalTime(ts *timestamppb.Timestamp) *time.Time {
	if ts == nil {
		return nil
	}
	return new(ts.AsTime().UTC())
}

func toProtoOptionalTime(t *time.Time) *timestamppb.Timestamp {
	if t == nil {
		return nil
	}
	return timestamppb.New(*t)
}
