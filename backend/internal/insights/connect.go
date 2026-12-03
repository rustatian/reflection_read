package insights

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/me"
)

const maxRPCMessageBytes = 64 << 10

type connectHandler struct {
	reflectionreadv1connect.UnimplementedInsightServiceHandler
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.InsightService with Bearer JWT auth
// and AI consent enforcement on RefreshInsights.
func RegisterConnectRoutes(
	mux *http.ServeMux,
	svc *Service,
	verifier auth.AccessTokenVerifier,
	consentChecker me.ConsentChecker,
	logger *slog.Logger,
) {
	path, handler := reflectionreadv1connect.NewInsightServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(
			auth.NewAuthInterceptor(verifier),
			me.NewAIConsentInterceptor(consentChecker, logger),
		),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) GetInsights(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GetInsightsRequest],
) (*connect.Response[reflectionreadv1.GetInsightsResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	period, err := parseInsightsPeriod(req.Msg.GetPeriod())
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	resp, err := h.svc.GetInsights(ctx, userID, period, req.Msg.Year)
	if err != nil {
		return nil, h.mapError(ctx, "get insights failed", err)
	}

	themes := make([]*reflectionreadv1.ThemeShare, 0, len(resp.Themes))
	for _, th := range resp.Themes {
		themes = append(themes, &reflectionreadv1.ThemeShare{
			SkillId:    th.SkillID,
			Name:       th.Name,
			Percentage: th.Percentage,
			BookCount:  th.BookCount,
		})
	}

	timeline := make([]*reflectionreadv1.TimelineEntry, 0, len(resp.Timeline))
	for _, entry := range resp.Timeline {
		timeline = append(timeline, &reflectionreadv1.TimelineEntry{
			Year:       entry.Year,
			Month:      entry.Month,
			UserBookId: entry.UserBookID,
			Title:      entry.Title,
			Author:     entry.Author,
			CoverUrl:   entry.CoverURL,
			Skills:     entry.Skills,
			Status:     library.ToProtoReadingStatus(entry.Status),
			FinishedAt: toProtoOptionalTime(entry.FinishedAt),
		})
	}

	return connect.NewResponse(&reflectionreadv1.GetInsightsResponse{
		Period: toProtoInsightsPeriod(resp.Period),
		Year:   resp.Year,
		Totals: &reflectionreadv1.InsightsTotals{
			Books:            resp.Totals.Books,
			Pages:            resp.Totals.Pages,
			ActionsCompleted: resp.Totals.ActionsCompleted,
		},
		Themes:   themes,
		Timeline: timeline,
		Snapshot: ToProtoSnapshot(resp.Snapshot),
	}), nil
}

func (h *connectHandler) RefreshInsights(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.RefreshInsightsRequest],
) (*connect.Response[reflectionreadv1.RefreshInsightsResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	period, err := parseInsightsPeriod(req.Msg.GetPeriod())
	if err != nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, err)
	}

	out, err := h.svc.RefreshInsights(ctx, userID, period)
	if err != nil {
		return nil, h.mapError(ctx, "refresh insights failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.RefreshInsightsResponse{
		Snapshot: ToProtoSnapshot(out.Snapshot),
		Queued:   out.Queued,
	}), nil
}

func (h *connectHandler) mapError(ctx context.Context, msg string, err error) error {
	if errors.Is(err, ErrInvalidInput) {
		return connect.NewError(connect.CodeInvalidArgument, err)
	}
	if errors.Is(err, ErrCooldownActive) {
		return connect.NewError(connect.CodeResourceExhausted, err)
	}
	if errors.Is(err, db.ErrDailyAICostLimitExceeded) {
		h.svc.logger.WarnContext(ctx, "daily global ai cost limit tripped", slog.String("context", msg))
		return connect.NewError(connect.CodeUnavailable, errors.New("ai service is temporarily unavailable"))
	}

	h.svc.logger.ErrorContext(ctx, msg, slog.String("error", err.Error()))
	return connect.NewError(connect.CodeUnavailable, errors.New("insights service is temporarily unavailable"))
}

// ToProtoSnapshot converts a domain insight snapshot into its Protobuf message.
func ToProtoSnapshot(s *Snapshot) *reflectionreadv1.InsightSnapshot {
	if s == nil {
		return nil
	}
	return &reflectionreadv1.InsightSnapshot{
		Id:          s.ID,
		Period:      toProtoInsightsPeriod(s.Period),
		Status:      toProtoSnapshotStatus(s.Status),
		KeyInsight:  s.KeyInsight,
		GeneratedAt: toProtoOptionalTime(s.GeneratedAt),
		UpdatedAt:   timestamppb.New(s.UpdatedAt),
		DeletedAt:   toProtoOptionalTime(s.DeletedAt),
		SyncSeq:     s.SyncSeq,
	}
}

func parseInsightsPeriod(p reflectionreadv1.InsightsPeriod) (string, error) {
	switch p {
	case reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_UNSPECIFIED:
		return "year", nil
	case reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_THREE_MONTHS:
		return "3m", nil
	case reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR:
		return "year", nil
	case reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_ALL:
		return "all", nil
	default:
		return "", fmt.Errorf("unsupported insights period %v", p)
	}
}

func toProtoInsightsPeriod(period string) reflectionreadv1.InsightsPeriod {
	switch period {
	case "3m":
		return reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_THREE_MONTHS
	case "year":
		return reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR
	case "all":
		return reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_ALL
	default:
		return reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_UNSPECIFIED
	}
}

func toProtoSnapshotStatus(status string) reflectionreadv1.InsightSnapshotStatus {
	switch status {
	case "queued":
		return reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_QUEUED
	case "processing":
		return reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_PROCESSING
	case "ready":
		return reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_READY
	case "insufficient_data":
		return reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_INSUFFICIENT_DATA
	case "failed":
		return reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_FAILED
	default:
		return reflectionreadv1.InsightSnapshotStatus_INSIGHT_SNAPSHOT_STATUS_UNSPECIFIED
	}
}

func toProtoOptionalTime(t *time.Time) *timestamppb.Timestamp {
	if t == nil {
		return nil
	}
	return timestamppb.New(*t)
}
