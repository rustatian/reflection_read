package auth

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/timestamppb"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
)

const (
	minNonceLength        = 8
	maxNonceLength        = 256
	maxDisplayNameLength  = 120
	minRefreshTokenLength = 16
	maxRPCMessageBytes    = 64 << 10
)

type connectHandler struct {
	svc *Service
}

// RegisterConnectRoutes mounts reflectionread.v1.AuthService on mux with Bearer auth enforcement on Logout.
func RegisterConnectRoutes(mux *http.ServeMux, svc *Service, verifier AccessTokenVerifier) {
	interceptor := NewAuthInterceptor(
		verifier,
		reflectionreadv1connect.AuthServiceSignInWithAppleProcedure,
		reflectionreadv1connect.AuthServiceSignInWithGoogleProcedure,
		reflectionreadv1connect.AuthServiceRefreshSessionProcedure,
	)

	path, handler := reflectionreadv1connect.NewAuthServiceHandler(
		&connectHandler{svc: svc},
		connect.WithInterceptors(interceptor),
		connect.WithReadMaxBytes(maxRPCMessageBytes),
	)
	mux.Handle(path, handler)
}

func (h *connectHandler) SignInWithApple(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.SignInWithAppleRequest],
) (*connect.Response[reflectionreadv1.SignInWithAppleResponse], error) {
	msg := req.Msg
	if strings.TrimSpace(msg.GetIdToken()) == "" || strings.TrimSpace(msg.GetAuthorizationCode()) == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("id_token and authorization_code are required"))
	}
	if !validNonce(msg.GetNonce()) {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("nonce must be between 8 and 256 characters"))
	}

	displayName := msg.GetDisplayName()
	if utf8.RuneCountInString(displayName) > maxDisplayNameLength {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("display_name must be at most 120 characters"))
	}

	resp, err := h.svc.SignInWithApple(ctx, msg.GetIdToken(), msg.GetAuthorizationCode(), msg.GetNonce(), displayName)
	if err != nil {
		return nil, h.mapError(ctx, "apple sign-in failed", err)
	}

	res := connect.NewResponse(&reflectionreadv1.SignInWithAppleResponse{
		Session: toProtoAuthSession(resp),
	})
	res.Header().Set("Cache-Control", "no-store")
	return res, nil
}

func (h *connectHandler) SignInWithGoogle(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.SignInWithGoogleRequest],
) (*connect.Response[reflectionreadv1.SignInWithGoogleResponse], error) {
	msg := req.Msg
	if strings.TrimSpace(msg.GetIdToken()) == "" {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("id_token is required"))
	}
	if !validNonce(msg.GetNonce()) {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("nonce must be between 8 and 256 characters"))
	}

	resp, err := h.svc.SignInWithGoogle(ctx, msg.GetIdToken(), msg.GetNonce())
	if err != nil {
		return nil, h.mapError(ctx, "google sign-in failed", err)
	}

	res := connect.NewResponse(&reflectionreadv1.SignInWithGoogleResponse{
		Session: toProtoAuthSession(resp),
	})
	res.Header().Set("Cache-Control", "no-store")
	return res, nil
}

func (h *connectHandler) RefreshSession(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.RefreshSessionRequest],
) (*connect.Response[reflectionreadv1.RefreshSessionResponse], error) {
	msg := req.Msg
	if utf8.RuneCountInString(msg.GetRefreshToken()) < minRefreshTokenLength {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("refresh_token must be at least 16 characters"))
	}

	resp, err := h.svc.Refresh(ctx, msg.GetRefreshToken())
	if err != nil {
		return nil, h.mapError(ctx, "refresh session failed", err)
	}

	res := connect.NewResponse(&reflectionreadv1.RefreshSessionResponse{
		Session: toProtoAuthSession(resp),
	})
	res.Header().Set("Cache-Control", "no-store")
	return res, nil
}

func (h *connectHandler) Logout(
	ctx context.Context,
	req *connect.Request[reflectionreadv1.LogoutRequest],
) (*connect.Response[reflectionreadv1.LogoutResponse], error) {
	userID, ok := UserIDFromContext(ctx)
	if !ok {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("authentication required"))
	}
	if utf8.RuneCountInString(req.Msg.GetRefreshToken()) < minRefreshTokenLength {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("refresh_token must be at least 16 characters"))
	}

	if err := h.svc.Logout(ctx, userID, req.Msg.GetRefreshToken()); err != nil {
		return nil, h.mapError(ctx, "logout failed", err)
	}

	return connect.NewResponse(&reflectionreadv1.LogoutResponse{}), nil
}

func (h *connectHandler) mapError(ctx context.Context, msg string, err error) error {
	if errors.Is(err, ErrInvalidToken) {
		return connect.NewError(connect.CodeUnauthenticated, errors.New("authentication failed"))
	}

	h.svc.logger.ErrorContext(ctx, msg, slog.String("error", err.Error()))
	return connect.NewError(connect.CodeUnavailable, errors.New("authentication service is temporarily unavailable"))
}

func validNonce(nonce string) bool {
	if strings.TrimSpace(nonce) == "" {
		return false
	}
	n := utf8.RuneCountInString(nonce)
	return n >= minNonceLength && n <= maxNonceLength
}

func toProtoAuthSession(resp Response) *reflectionreadv1.AuthSession {
	return &reflectionreadv1.AuthSession{
		AccessToken:  resp.AccessToken,
		TokenType:    resp.TokenType,
		ExpiresIn:    int32(resp.ExpiresIn),
		RefreshToken: resp.RefreshToken,
		User:         ToProtoUserProfile(&resp.User),
	}
}

// ToProtoUserProfile converts a domain MeResponse into the Protobuf UserProfile message.
func ToProtoUserProfile(me *MeResponse) *reflectionreadv1.UserProfile {
	if me == nil {
		return nil
	}
	skills := make([]*reflectionreadv1.UserSkill, 0, len(me.FocusSkills))
	for _, s := range me.FocusSkills {
		skills = append(skills, &reflectionreadv1.UserSkill{
			Id:        s.ID,
			Name:      s.Name,
			UpdatedAt: timestamppb.New(s.UpdatedAt),
			DeletedAt: toProtoOptionalTime(s.DeletedAt),
			SyncSeq:   s.SyncSeq,
		})
	}

	return &reflectionreadv1.UserProfile{
		Id:           me.ID,
		DisplayName:  me.DisplayName,
		RoleHeadline: me.RoleHeadline,
		Bio:          me.Bio,
		AvatarUrl:    me.AvatarURL,
		FocusSkills:  skills,
		AiConsentAt:  toProtoOptionalTime(me.AIConsentAt),
		Entitlement:  ToProtoEntitlementSummary(&me.Entitlement),
		Quota:        ToProtoQuotaSummary(&me.Quota),
		UpdatedAt:    timestamppb.New(me.UpdatedAt),
	}
}

// ToProtoEntitlementSummary converts a domain EntitlementSummary into its Protobuf message.
func ToProtoEntitlementSummary(e *EntitlementSummary) *reflectionreadv1.EntitlementSummary {
	if e == nil {
		return nil
	}
	return &reflectionreadv1.EntitlementSummary{
		Tier:      toProtoSubscriptionTier(e.Tier),
		Status:    toProtoEntitlementStatus(e.Status),
		ExpiresAt: toProtoOptionalTime(e.ExpiresAt),
		WillRenew: e.WillRenew,
		UpdatedAt: timestamppb.New(e.UpdatedAt),
	}
}

// ToProtoQuotaSummary converts a domain QuotaSummary into its Protobuf message.
func ToProtoQuotaSummary(q *QuotaSummary) *reflectionreadv1.QuotaSummary {
	if q == nil {
		return nil
	}
	return &reflectionreadv1.QuotaSummary{
		VoiceMinutesUsed:  q.VoiceMinutesUsed,
		VoiceMinutesLimit: int32(q.VoiceMinutesLimit),
		ReflectionsUsed:   int32(q.ReflectionsUsed),
		ReflectionsLimit:  int32(q.ReflectionsLimit),
		PeriodResetsAt:    timestamppb.New(q.PeriodResetsAt),
	}
}

func toProtoOptionalTime(t *time.Time) *timestamppb.Timestamp {
	if t == nil {
		return nil
	}
	return timestamppb.New(*t)
}

func toProtoSubscriptionTier(tier string) reflectionreadv1.SubscriptionTier {
	switch tier {
	case "free":
		return reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_FREE
	case "pro":
		return reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_PRO
	default:
		return reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_UNSPECIFIED
	}
}

func toProtoEntitlementStatus(status string) reflectionreadv1.EntitlementStatus {
	switch status {
	case "active":
		return reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE
	case "grace_period":
		return reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_GRACE_PERIOD
	case "expired":
		return reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_EXPIRED
	case "revoked":
		return reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_REVOKED
	default:
		return reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_UNSPECIFIED
	}
}
