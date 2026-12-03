package books

import (
	"context"
	"errors"
	"log/slog"
	"net/http"

	"connectrpc.com/connect"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/me"
)

const maxRPCMessageBytes = 64 << 10

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.BookService with Bearer JWT auth
// and AI consent enforcement on SuggestSkills.
func RegisterConnectRoutes(
	mux *http.ServeMux,
	svc *Service,
	verifier auth.AccessTokenVerifier,
	consentChecker me.ConsentChecker,
	logger *slog.Logger,
) {
	path, handler := reflectionreadv1connect.NewBookServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(
			auth.NewAuthInterceptor(verifier),
			me.NewAIConsentInterceptor(consentChecker, logger),
		),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) SearchBooks(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.SearchBooksRequest],
) (*connect.Response[reflectionreadv1.SearchBooksResponse], error) {
	items, err := h.svc.SearchBooks(ctx, &SearchBooksInput{
		Query: req.Msg.GetQuery(),
		ISBN:  req.Msg.Isbn,
		Limit: int(req.Msg.GetLimit()),
	})
	if err != nil {
		return nil, h.mapError(ctx, "search books failed", err)
	}

	protoItems := make([]*reflectionreadv1.BookSearchItem, 0, len(items))
	for _, b := range items {
		protoItems = append(protoItems, &reflectionreadv1.BookSearchItem{
			CatalogBookId:   b.ID,
			Isbn13:          b.ISBN13,
			Isbn10:          b.ISBN10,
			Title:           b.Title,
			Author:          b.Author,
			PublishedYear:   b.PublishedYear,
			PageCount:       b.PageCount,
			CoverUrl:        b.CoverURL,
			SuggestedSkills: b.SuggestedSkills,
		})
	}

	return connect.NewResponse(&reflectionreadv1.SearchBooksResponse{
		Items: protoItems,
	}), nil
}

func (h *connectHandler) SuggestSkills(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.SuggestSkillsRequest],
) (*connect.Response[reflectionreadv1.SuggestSkillsResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	out, err := h.svc.SuggestSkills(ctx, userID, &SuggestSkillsInput{
		CatalogBookID: req.Msg.CatalogBookId,
		Title:         req.Msg.GetTitle(),
		Author:        req.Msg.GetAuthor(),
		Subjects:      req.Msg.GetSubjects(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "suggest skills failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.SuggestSkillsResponse{
		Skills: out.Skills,
		Cached: out.Cached,
	}), nil
}

func (h *connectHandler) mapError(ctx context.Context, msg string, err error) error {
	if errors.Is(err, ErrInvalidInput) {
		return connect.NewError(connect.CodeInvalidArgument, err)
	}
	if errors.Is(err, ErrCatalogBookNotFound) {
		return connect.NewError(connect.CodeNotFound, errors.New("catalog book not found"))
	}
	if errors.Is(err, ErrRateLimited) {
		return connect.NewError(connect.CodeResourceExhausted, errors.New("book search rate limit exceeded"))
	}
	if errors.Is(err, db.ErrDailyAICostLimitExceeded) {
		h.svc.logger.WarnContext(ctx, "daily global ai cost limit tripped", slog.String("operation", "suggest_skills"))
		return connect.NewError(connect.CodeUnavailable, errors.New("ai service is temporarily unavailable"))
	}

	h.svc.logger.ErrorContext(ctx, msg, slog.String("error", err.Error()))
	return connect.NewError(connect.CodeUnavailable, errors.New("book catalog service is temporarily unavailable"))
}
