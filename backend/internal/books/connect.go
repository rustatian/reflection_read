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
)

const maxRPCMessageBytes = 64 << 10

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.BookService with Bearer JWT auth.
func RegisterConnectRoutes(mux *http.ServeMux, svc *Service, verifier auth.AccessTokenVerifier) {
	path, handler := reflectionreadv1connect.NewBookServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(auth.NewAuthInterceptor(verifier)),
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

func (h *connectHandler) mapError(ctx context.Context, msg string, err error) error {
	if errors.Is(err, ErrInvalidInput) {
		return connect.NewError(connect.CodeInvalidArgument, err)
	}
	if errors.Is(err, ErrRateLimited) {
		return connect.NewError(connect.CodeResourceExhausted, errors.New("book search rate limit exceeded"))
	}

	h.svc.logger.ErrorContext(ctx, msg, slog.String("error", err.Error()))
	return connect.NewError(connect.CodeUnavailable, errors.New("book catalog service is temporarily unavailable"))
}
