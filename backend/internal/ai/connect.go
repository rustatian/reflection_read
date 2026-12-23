// Package ai implements stateless, RAM-only EU Vertex AI RPCs with zero user-content storage.
package ai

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
	"github.com/rustatian/reflection_read/backend/internal/me"
)

// Allow up to 4 MiB on TranscribeAudio for inline <= 2 MiB audio plus framing; cap text-only RPCs at 1 MiB.
const (
	maxRPCMessageBytes     = 4 << 20
	maxTextRPCMessageBytes = 1 << 20
)

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.AiService behind Bearer JWT and AI consent interceptors.
func RegisterConnectRoutes(
	mux *http.ServeMux,
	svc *Service,
	verifier auth.AccessTokenVerifier,
	consentChecker me.ConsentChecker,
	logger *slog.Logger,
) {
	impl := &connectHandler{svc: svc}
	interceptors := connect.WithInterceptors(
		auth.NewAuthInterceptor(verifier),
		me.NewAIConsentInterceptor(consentChecker, logger),
	)
	path, textHandler := reflectionreadv1connect.NewAiServiceHandler(
		impl,
		interceptors,
		connect.WithReadMaxBytes(maxTextRPCMessageBytes),
	)
	_, transcribeHandler := reflectionreadv1connect.NewAiServiceHandler(
		impl,
		interceptors,
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == reflectionreadv1connect.AiServiceTranscribeAudioProcedure {
			transcribeHandler.ServeHTTP(w, r)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, maxTextRPCMessageBytes)
		textHandler.ServeHTTP(w, r)
	}))
}

func (h *connectHandler) TranscribeAudio(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.TranscribeAudioRequest],
) (*connect.Response[reflectionreadv1.TranscribeAudioResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	res, err := h.svc.TranscribeAudio(ctx, userID, &TranscribeInput{
		AudioData:       req.Msg.GetAudioData(),
		ContentType:     req.Msg.GetContentType(),
		DurationSeconds: req.Msg.GetDurationSeconds(),
		BookTitle:       req.Msg.GetBookTitle(),
		BookAuthor:      req.Msg.GetBookAuthor(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "transcribe audio", err)
	}
	return connect.NewResponse(&reflectionreadv1.TranscribeAudioResponse{
		Transcript: res.Transcript,
	}), nil
}

func (h *connectHandler) GenerateReflection(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GenerateReflectionRequest],
) (*connect.Response[reflectionreadv1.GenerateReflectionResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	notes, err := fromProtoStatelessNotes(req.Msg.GetNotes())
	if err != nil {
		return nil, h.mapError(ctx, "generate reflection", err)
	}

	rawPriors := req.Msg.GetPriorReflections()
	priorsCap := min(len(rawPriors), maxPriorReflections)
	priors := make([]PriorReflectionInput, 0, priorsCap)
	for _, pr := range rawPriors[:priorsCap] {
		priors = append(priors, PriorReflectionInput{
			BookTitle:    pr.GetBookTitle(),
			BookAuthor:   pr.GetBookAuthor(),
			SummaryShort: pr.GetSummaryShort(),
		})
	}

	rawExistingThemes := req.Msg.GetExistingThemes()
	if len(rawExistingThemes) > maxExistingThemes {
		return nil, h.mapError(ctx, "generate reflection", fmt.Errorf("%w: existing_themes must contain at most %d items", ErrInvalidInput, maxExistingThemes))
	}
	existingThemes := make([]ExistingThemeInput, 0, len(rawExistingThemes))
	for _, th := range rawExistingThemes {
		existingThemes = append(existingThemes, ExistingThemeInput{
			ID:            th.GetId(),
			Title:         th.GetTitle(),
			Headline:      th.GetHeadline(),
			Explanation:   th.GetExplanation(),
			SourceNoteIDs: th.GetSourceNoteIds(),
			Affected:      th.GetAffected(),
		})
	}

	reflectAnswers, err := fromProtoReflectAnswers(req.Msg.GetReflectAnswers())
	if err != nil {
		return nil, h.mapError(ctx, "generate reflection", err)
	}

	prof := req.Msg.GetProfile()
	res, err := h.svc.GenerateReflection(ctx, userID, &ReflectInput{
		Profile:              fromProtoReaderProfile(prof),
		BookTitle:            req.Msg.GetBookTitle(),
		BookAuthor:           req.Msg.GetBookAuthor(),
		BookSkills:           req.Msg.GetBookSkills(),
		Notes:                notes,
		PriorReflections:     priors,
		ExistingActions:      req.Msg.GetExistingActions(),
		ExistingThemes:       existingThemes,
		ReflectAnswers:       reflectAnswers,
		SkipSuggestedActions: req.Msg.GetSkipSuggestedActions(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "generate reflection", err)
	}

	themes := make([]*reflectionreadv1.ReflectionTheme, 0, len(res.Themes))
	for _, th := range res.Themes {
		themes = append(themes, &reflectionreadv1.ReflectionTheme{
			Id:            th.ID,
			Title:         th.Title,
			Headline:      th.Headline,
			Explanation:   th.Explanation,
			SourceNoteIds: th.SourceNoteIDs,
		})
	}

	return connect.NewResponse(&reflectionreadv1.GenerateReflectionResponse{
		WhatStayed:                  res.WhatStayed,
		WhereStuck:                  res.WhereStuck,
		AhaMoments:                  res.AhaMoments,
		PersonalConnections:         res.PersonalConnections,
		SuggestedActions:            res.SuggestedActions,
		SummaryShort:                res.SummaryShort,
		Themes:                      themes,
		PersonalConnectionsAnswerId: res.PersonalConnectionsAnswerID,
	}), nil
}

func (h *connectHandler) GenerateInsight(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GenerateInsightRequest],
) (*connect.Response[reflectionreadv1.GenerateInsightResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	rawThemes := req.Msg.GetThemes()
	themesCap := min(len(rawThemes), maxThemes)
	themes := make([]ThemeShareInput, 0, themesCap)
	for _, th := range rawThemes[:themesCap] {
		themes = append(themes, ThemeShareInput{
			Name:       th.GetName(),
			Percentage: th.GetPercentage(),
			BookCount:  th.GetBookCount(),
		})
	}

	rawReflections := req.Msg.GetReflections()
	reflectionsCap := min(len(rawReflections), maxPriorReflections)
	reflections := make([]PriorReflectionInput, 0, reflectionsCap)
	for _, r := range rawReflections[:reflectionsCap] {
		reflections = append(reflections, PriorReflectionInput{
			BookTitle:    r.GetBookTitle(),
			BookAuthor:   r.GetBookAuthor(),
			SummaryShort: r.GetSummaryShort(),
		})
	}

	res, err := h.svc.GenerateInsight(ctx, userID, &InsightInput{
		Period:           fromProtoPeriod(req.Msg.GetPeriod()),
		RoleHeadline:     req.Msg.GetRoleHeadline(),
		FocusSkills:      req.Msg.GetFocusSkills(),
		BooksRead:        req.Msg.GetBooksRead(),
		PagesRead:        req.Msg.GetPagesRead(),
		ActionsCompleted: req.Msg.GetActionsCompleted(),
		Themes:           themes,
		RecentBooks:      req.Msg.GetRecentBooks(),
		Reflections:      reflections,
	})
	if err != nil {
		return nil, h.mapError(ctx, "generate insight", err)
	}
	return connect.NewResponse(&reflectionreadv1.GenerateInsightResponse{
		KeyInsight: res.KeyInsight,
	}), nil
}

func (h *connectHandler) SuggestBookSkills(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.SuggestBookSkillsRequest],
) (*connect.Response[reflectionreadv1.SuggestBookSkillsResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	res, err := h.svc.SuggestBookSkills(ctx, userID, &SkillsInput{
		Title:    req.Msg.GetTitle(),
		Author:   req.Msg.GetAuthor(),
		Subjects: req.Msg.GetSubjects(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "suggest book skills", err)
	}
	return connect.NewResponse(&reflectionreadv1.SuggestBookSkillsResponse{
		Skills: res.Skills,
	}), nil
}

func (h *connectHandler) SummarizeNote(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.SummarizeNoteRequest],
) (*connect.Response[reflectionreadv1.SummarizeNoteResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	res, err := h.svc.SummarizeNote(ctx, userID, &SummarizeNoteInput{
		Content:    req.Msg.GetContent(),
		BookTitle:  req.Msg.GetBookTitle(),
		BookAuthor: req.Msg.GetBookAuthor(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "summarize note", err)
	}
	return connect.NewResponse(&reflectionreadv1.SummarizeNoteResponse{
		Summary: res.Summary,
	}), nil
}

func (h *connectHandler) AskBookNotes(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.AskBookNotesRequest],
) (*connect.Response[reflectionreadv1.AskBookNotesResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	rawNotes := req.Msg.GetNotes()
	if len(rawNotes) > maxNotesPerRequest {
		return nil, h.mapError(ctx, "ask book notes", fmt.Errorf("%w: notes must contain 1 to %d items", ErrInvalidInput, maxNotesPerRequest))
	}
	notes := make([]AskBookNoteInput, 0, len(rawNotes))
	for _, n := range rawNotes {
		notes = append(notes, AskBookNoteInput{
			ID:        n.GetId(),
			Kind:      fromProtoNoteKind(n.GetKind()),
			Content:   n.GetContent(),
			CreatedAt: fromProtoTimestamp(n.GetCreatedAt()),
		})
	}

	rawHistory := req.Msg.GetHistory()
	if len(rawHistory) > maxChatHistoryTurns {
		return nil, h.mapError(ctx, "ask book notes", fmt.Errorf("%w: history exceeds %d turns", ErrInvalidInput, maxChatHistoryTurns))
	}
	history := make([]ChatTurnInput, 0, len(rawHistory))
	for _, turn := range rawHistory {
		history = append(history, ChatTurnInput{
			Role:    fromProtoChatRole(turn.GetRole()),
			Content: turn.GetContent(),
		})
	}

	res, err := h.svc.AskBookNotes(ctx, userID, &AskBookNotesInput{
		BookTitle:  req.Msg.GetBookTitle(),
		BookAuthor: req.Msg.GetBookAuthor(),
		Question:   req.Msg.GetQuestion(),
		Notes:      notes,
		History:    history,
	})
	if err != nil {
		return nil, h.mapError(ctx, "ask book notes", err)
	}

	quotes := make([]*reflectionreadv1.AskBookNotesQuote, 0, len(res.DirectQuotes))
	for _, q := range res.DirectQuotes {
		quotes = append(quotes, &reflectionreadv1.AskBookNotesQuote{
			NoteId: q.NoteID,
			Quote:  q.Quote,
		})
	}

	return connect.NewResponse(&reflectionreadv1.AskBookNotesResponse{
		Answer:            res.Answer,
		DirectQuotes:      quotes,
		RelatedNoteIds:    res.RelatedNoteIDs,
		InsufficientNotes: res.InsufficientNotes,
	}), nil
}

func (h *connectHandler) GenerateReflectQuestion(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.GenerateReflectQuestionRequest],
) (*connect.Response[reflectionreadv1.GenerateReflectQuestionResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	notes, err := fromProtoStatelessNotes(req.Msg.GetNotes())
	if err != nil {
		return nil, h.mapError(ctx, "generate reflect question", err)
	}
	if len(req.Msg.GetPreviousQuestions()) > maxPreviousQuestions {
		return nil, h.mapError(ctx, "generate reflect question", fmt.Errorf("%w: previous_questions must contain at most %d items", ErrInvalidInput, maxPreviousQuestions))
	}
	priorAnswers, err := fromProtoReflectAnswers(req.Msg.GetPriorAnswers())
	if err != nil {
		return nil, h.mapError(ctx, "generate reflect question", err)
	}

	res, err := h.svc.GenerateReflectQuestion(ctx, userID, &ReflectQuestionInput{
		BookTitle:         req.Msg.GetBookTitle(),
		BookAuthor:        req.Msg.GetBookAuthor(),
		Notes:             notes,
		PreviousQuestions: req.Msg.GetPreviousQuestions(),
		PriorAnswers:      priorAnswers,
	})
	if err != nil {
		return nil, h.mapError(ctx, "generate reflect question", err)
	}
	return connect.NewResponse(&reflectionreadv1.GenerateReflectQuestionResponse{
		Question:          res.Question,
		RelatedNoteIds:    res.RelatedNoteIDs,
		InsufficientNotes: res.InsufficientNotes,
	}), nil
}

func (h *connectHandler) SuggestActionOptions(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.SuggestActionOptionsRequest],
) (*connect.Response[reflectionreadv1.SuggestActionOptionsResponse], error) {
	userID, ok := auth.UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}

	notes, err := fromProtoStatelessNotes(req.Msg.GetNotes())
	if err != nil {
		return nil, h.mapError(ctx, "suggest action options", err)
	}
	reflectAnswers, err := fromProtoReflectAnswers(req.Msg.GetReflectAnswers())
	if err != nil {
		return nil, h.mapError(ctx, "suggest action options", err)
	}

	res, err := h.svc.SuggestActionOptions(ctx, userID, &ActionOptionsInput{
		Profile:         fromProtoReaderProfile(req.Msg.GetProfile()),
		BookTitle:       req.Msg.GetBookTitle(),
		BookAuthor:      req.Msg.GetBookAuthor(),
		Notes:           notes,
		ReflectAnswers:  reflectAnswers,
		ExistingActions: req.Msg.GetExistingActions(),
	})
	if err != nil {
		return nil, h.mapError(ctx, "suggest action options", err)
	}
	return connect.NewResponse(&reflectionreadv1.SuggestActionOptionsResponse{
		Options:           res.Options,
		InsufficientNotes: res.InsufficientNotes,
	}), nil
}

func fromProtoReaderProfile(prof *reflectionreadv1.StatelessReaderProfile) ReaderProfileInput {
	return ReaderProfileInput{
		DisplayName:  prof.GetDisplayName(),
		RoleHeadline: prof.GetRoleHeadline(),
		Bio:          prof.GetBio(),
		FocusSkills:  prof.GetFocusSkills(),
	}
}

func fromProtoNoteKind(kind reflectionreadv1.NoteKind) string {
	if kind == reflectionreadv1.NoteKind_NOTE_KIND_VOICE {
		return "voice"
	}
	return "text"
}

func fromProtoTimestamp(ts *timestamppb.Timestamp) time.Time {
	if ts != nil && ts.IsValid() {
		return ts.AsTime()
	}
	return time.Time{}
}

func fromProtoStatelessNotes(protoNotes []*reflectionreadv1.StatelessBookNote) ([]NoteInput, error) {
	if len(protoNotes) > maxNotesPerRequest {
		return nil, fmt.Errorf("%w: notes must contain at most %d items", ErrInvalidInput, maxNotesPerRequest)
	}
	notes := make([]NoteInput, 0, len(protoNotes))
	for _, n := range protoNotes {
		notes = append(notes, NoteInput{
			ID:        n.GetId(),
			Kind:      fromProtoNoteKind(n.GetKind()),
			Content:   n.GetContent(),
			CreatedAt: fromProtoTimestamp(n.GetCreatedAt()),
		})
	}
	return notes, nil
}

func fromProtoReflectAnswers(protoAnswers []*reflectionreadv1.StatelessReflectAnswer) ([]ReflectAnswerInput, error) {
	if len(protoAnswers) > maxReflectAnswersPerRequest {
		return nil, fmt.Errorf("%w: reflect_answers must contain at most %d items", ErrInvalidInput, maxReflectAnswersPerRequest)
	}
	answers := make([]ReflectAnswerInput, 0, len(protoAnswers))
	for _, a := range protoAnswers {
		answers = append(answers, ReflectAnswerInput{
			ID:         a.GetId(),
			Question:   a.GetQuestion(),
			Answer:     a.GetAnswer(),
			AnsweredAt: fromProtoTimestamp(a.GetAnsweredAt()),
		})
	}
	return answers, nil
}

func (h *connectHandler) mapError(ctx context.Context, op string, err error) error {
	switch {
	case errors.Is(err, ErrInvalidInput):
		return connect.NewError(connect.CodeInvalidArgument, err)
	case errors.Is(err, ErrQuotaExceeded):
		return connect.NewError(connect.CodeResourceExhausted, err)
	case errors.Is(err, db.ErrDailyAICostLimitExceeded):
		h.svc.logger.WarnContext(ctx, "daily global ai cost limit tripped", slog.String("operation", op))
		return connect.NewError(connect.CodeUnavailable, errors.New("ai service is temporarily unavailable"))
	default:
		// Log only the operation name and error class, never request or response user content.
		h.svc.logger.ErrorContext(ctx, op+" failed", slog.String("error", err.Error()))
		return connect.NewError(connect.CodeUnavailable, errors.New("ai service is temporarily unavailable"))
	}
}

func fromProtoPeriod(p reflectionreadv1.InsightsPeriod) string {
	switch p {
	case reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_THREE_MONTHS:
		return "3m"
	case reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_YEAR:
		return "year"
	case reflectionreadv1.InsightsPeriod_INSIGHTS_PERIOD_ALL:
		return "all"
	default:
		return ""
	}
}

func fromProtoChatRole(role reflectionreadv1.ChatRole) string {
	switch role {
	case reflectionreadv1.ChatRole_CHAT_ROLE_USER:
		return "user"
	case reflectionreadv1.ChatRole_CHAT_ROLE_ASSISTANT:
		return "assistant"
	default:
		return ""
	}
}
