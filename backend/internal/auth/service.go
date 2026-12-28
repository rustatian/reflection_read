package auth

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

const (
	// DefaultAccessTTL is the lifetime of issued JWT access tokens (15 minutes).
	DefaultAccessTTL = 15 * time.Minute
	// DefaultRefreshTTL is the lifetime of opaque rotating refresh tokens (60 days).
	DefaultRefreshTTL = 60 * 24 * time.Hour
	// ActiveAIConsentVersion is the required AI processing consent policy version.
	ActiveAIConsentVersion = "2026-12-v2"

	providerApple  = "apple"
	providerGoogle = "google"

	freeVoiceMinutesLimit     = 5
	freeReflectionsLimit      = 2
	freeInsightsLimit         = 2
	freeNoteSummariesLimit    = 60
	freeNoteQuestionsLimit    = 15
	freeReflectQuestionsLimit = 15
	freeActionOptionsLimit    = 10
	proVoiceMinutesLimit      = 120
	proReflectionsLimit       = 30
	proInsightsLimit          = 30
	proNoteSummariesLimit     = 600
	proNoteQuestionsLimit     = 200
	proReflectQuestionsLimit  = 200
	proActionOptionsLimit     = 100

	pgUniqueViolationCode = "23505"
)

// QuotaLimits holds configurable monthly AI caps for Free and Pro subscription tiers.
type QuotaLimits struct {
	FreeVoiceMinutes     int
	ProVoiceMinutes      int
	FreeReflections      int
	ProReflections       int
	FreeInsights         int
	ProInsights          int
	FreeNoteSummaries    int
	ProNoteSummaries     int
	FreeNoteQuestions    int
	ProNoteQuestions     int
	FreeReflectQuestions int
	ProReflectQuestions  int
	FreeActionOptions    int
	ProActionOptions     int
}

// DefaultQuotaLimits returns the default monthly Free and Pro AI feature limits.
func DefaultQuotaLimits() QuotaLimits {
	return QuotaLimits{
		FreeVoiceMinutes:     freeVoiceMinutesLimit,
		ProVoiceMinutes:      proVoiceMinutesLimit,
		FreeReflections:      freeReflectionsLimit,
		ProReflections:       proReflectionsLimit,
		FreeInsights:         freeInsightsLimit,
		ProInsights:          proInsightsLimit,
		FreeNoteSummaries:    freeNoteSummariesLimit,
		ProNoteSummaries:     proNoteSummariesLimit,
		FreeNoteQuestions:    freeNoteQuestionsLimit,
		ProNoteQuestions:     proNoteQuestionsLimit,
		FreeReflectQuestions: freeReflectQuestionsLimit,
		ProReflectQuestions:  proReflectQuestionsLimit,
		FreeActionOptions:    freeActionOptionsLimit,
		ProActionOptions:     proActionOptionsLimit,
	}
}

// Normalize replaces any non-positive limit with its default value.
func (q QuotaLimits) Normalize() QuotaLimits {
	return QuotaLimits{
		FreeVoiceMinutes:     cmp.Or(max(q.FreeVoiceMinutes, 0), freeVoiceMinutesLimit),
		ProVoiceMinutes:      cmp.Or(max(q.ProVoiceMinutes, 0), proVoiceMinutesLimit),
		FreeReflections:      cmp.Or(max(q.FreeReflections, 0), freeReflectionsLimit),
		ProReflections:       cmp.Or(max(q.ProReflections, 0), proReflectionsLimit),
		FreeInsights:         cmp.Or(max(q.FreeInsights, 0), freeInsightsLimit),
		ProInsights:          cmp.Or(max(q.ProInsights, 0), proInsightsLimit),
		FreeNoteSummaries:    cmp.Or(max(q.FreeNoteSummaries, 0), freeNoteSummariesLimit),
		ProNoteSummaries:     cmp.Or(max(q.ProNoteSummaries, 0), proNoteSummariesLimit),
		FreeNoteQuestions:    cmp.Or(max(q.FreeNoteQuestions, 0), freeNoteQuestionsLimit),
		ProNoteQuestions:     cmp.Or(max(q.ProNoteQuestions, 0), proNoteQuestionsLimit),
		FreeReflectQuestions: cmp.Or(max(q.FreeReflectQuestions, 0), freeReflectQuestionsLimit),
		ProReflectQuestions:  cmp.Or(max(q.ProReflectQuestions, 0), proReflectQuestionsLimit),
		FreeActionOptions:    cmp.Or(max(q.FreeActionOptions, 0), freeActionOptionsLimit),
		ProActionOptions:     cmp.Or(max(q.ProActionOptions, 0), proActionOptionsLimit),
	}
}

// HasActiveProEntitlement reports whether an entitlement unlocks Pro caps and E2EE sync writes at now.
func HasActiveProEntitlement(tier, status string, expiresAt *time.Time, now time.Time) bool {
	if tier != "pro" {
		return false
	}
	if status != "active" && status != "grace_period" {
		return false
	}
	if expiresAt != nil && !expiresAt.After(now) {
		return false
	}
	return true
}

// HasActiveProTx queries the authenticated tenant's entitlements row and checks whether Pro is active at now.
func HasActiveProTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, now time.Time) (bool, error) {
	var (
		tier      string
		status    string
		expiresAt *time.Time
	)
	err := tx.QueryRow(ctx,
		`SELECT tier, status, expires_at
		 FROM entitlements
		 WHERE user_id = $1`,
		userID.String(),
	).Scan(&tier, &status, &expiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("load entitlement: %w", err)
	}
	return HasActiveProEntitlement(tier, status, expiresAt, now), nil
}

// RequireActiveProTx verifies in one query that userID exists and holds an active Pro entitlement at now.
func RequireActiveProTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, now time.Time) error {
	var (
		tier      *string
		status    *string
		expiresAt *time.Time
	)
	err := tx.QueryRow(ctx,
		`SELECT e.tier, e.status, e.expires_at
		 FROM users u
		 LEFT JOIN entitlements e ON e.user_id = u.id
		 WHERE u.id = $1`,
		userID.String(),
	).Scan(&tier, &status, &expiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrUserNotFound
	}
	if err != nil {
		return fmt.Errorf("verify active pro entitlement: %w", err)
	}
	if tier == nil || status == nil || !HasActiveProEntitlement(*tier, *status, expiresAt, now) {
		return ErrProRequired
	}
	return nil
}

var (
	// ErrUserNotFound indicates that no users row exists for the authenticated user ID.
	ErrUserNotFound = errors.New("user not found")
	// ErrProRequired indicates the operation requires an active Pro subscription entitlement.
	ErrProRequired = errors.New("pro subscription required")
)

// Response holds issued access and refresh tokens with non-content account metadata.
type Response struct {
	AccessToken  string
	TokenType    string
	ExpiresIn    int
	RefreshToken string
	User         MeResponse
}

// MeResponse holds non-content account metadata, entitlement summary, and monthly quota usage.
type MeResponse struct {
	ID          string
	AIConsentAt *time.Time
	Entitlement EntitlementSummary
	Quota       QuotaSummary
	UpdatedAt   time.Time
}

// EntitlementSummary describes a user's current subscription tier and status.
type EntitlementSummary struct {
	Tier      string
	Status    string
	ExpiresAt *time.Time
	WillRenew bool
	UpdatedAt time.Time
}

// QuotaSummary reports monthly AI usage against tier caps.
type QuotaSummary struct {
	VoiceMinutesUsed  float64
	VoiceMinutesLimit int
	ReflectionsUsed   int
	ReflectionsLimit  int
	InsightsUsed      int
	InsightsLimit     int
	PeriodResetsAt    time.Time
}

// ServiceConfig wires dependencies for the authentication service.
type ServiceConfig struct {
	Pool           *pgxpool.Pool
	AppleVerifier  OIDCVerifier
	GoogleVerifier OIDCVerifier
	AppleClient    *AppleClient
	TokenSigner    *TokenSigner
	TokenCipher    *TokenCipher
	QuotaLimits    QuotaLimits
	RefreshTTL     time.Duration
	Now            func() time.Time
	Logger         *slog.Logger
}

// Service handles Direct OIDC sign-in, session issuance, refresh rotation, and logout.
type Service struct {
	pool           *pgxpool.Pool
	appleVerifier  OIDCVerifier
	googleVerifier OIDCVerifier
	appleClient    *AppleClient
	tokenSigner    *TokenSigner
	tokenCipher    *TokenCipher
	quotaLimits    QuotaLimits
	refreshTTL     time.Duration
	now            func() time.Time
	logger         *slog.Logger
}

// NewService constructs an authentication Service with sensible defaults.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
	}
	refreshTTL := cfg.RefreshTTL
	if refreshTTL <= 0 {
		refreshTTL = DefaultRefreshTTL
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	return &Service{
		pool:           cfg.Pool,
		appleVerifier:  cfg.AppleVerifier,
		googleVerifier: cfg.GoogleVerifier,
		appleClient:    cfg.AppleClient,
		tokenSigner:    cfg.TokenSigner,
		tokenCipher:    cfg.TokenCipher,
		quotaLimits:    cfg.QuotaLimits.Normalize(),
		refreshTTL:     refreshTTL,
		now:            nowFn,
		logger:         cmp.Or(cfg.Logger, slog.Default()),
	}
}

// SignInWithApple verifies an Apple ID token, exchanges the authorization code for a refresh token,
// encrypts and stores it, and returns a new access and rotating refresh token pair.
func (s *Service) SignInWithApple(ctx context.Context, idToken, authorizationCode, nonce string) (*Response, error) {
	if s.appleVerifier == nil || s.appleClient == nil || s.tokenCipher == nil || s.tokenSigner == nil || s.pool == nil {
		return nil, errors.New("apple authentication is not configured")
	}

	claims, err := s.appleVerifier.Verify(ctx, idToken, nonce)
	if err != nil {
		return nil, err
	}

	appleRefreshToken, err := s.appleClient.ExchangeAuthorizationCode(ctx, authorizationCode)
	if err != nil {
		return nil, err
	}

	encryptedRefresh, err := s.tokenCipher.Encrypt(appleRefreshToken)
	if err != nil {
		return nil, fmt.Errorf("encrypt apple refresh token: %w", err)
	}

	return s.signInOIDC(ctx, providerApple, claims, encryptedRefresh)
}

// SignInWithGoogle verifies a Google ID token and returns a new access and rotating refresh token pair.
func (s *Service) SignInWithGoogle(ctx context.Context, idToken, nonce string) (*Response, error) {
	if s.googleVerifier == nil || s.tokenSigner == nil || s.pool == nil {
		return nil, errors.New("google authentication is not configured")
	}

	claims, err := s.googleVerifier.Verify(ctx, idToken, nonce)
	if err != nil {
		return nil, err
	}

	return s.signInOIDC(ctx, providerGoogle, claims, nil)
}

type oidcSignInParams struct {
	provider              string
	claims                OIDCClaims
	encryptedAppleRefresh []byte
	familyID              uuid.UUID
	refreshHash           []byte
	now                   time.Time
	expiresAt             time.Time
}

func (s *Service) signInOIDC(ctx context.Context, provider string, claims OIDCClaims, encryptedAppleRefresh []byte) (*Response, error) {
	rawRefresh, refreshHash, err := GenerateRefreshToken()
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	params := &oidcSignInParams{
		provider:              provider,
		claims:                claims,
		encryptedAppleRefresh: encryptedAppleRefresh,
		familyID:              uuid.NewV7(),
		refreshHash:           refreshHash,
		now:                   now,
		expiresAt:             now.Add(s.refreshTTL),
	}

	userID, found, err := db.LookupIdentityUser(ctx, s.pool, provider, claims.Subject)
	if err != nil {
		return nil, fmt.Errorf("lookup identity: %w", err)
	}

	if !found {
		candidateID := uuid.NewV7()
		me, provErr := s.provisionNewUserTx(ctx, candidateID, params)
		if provErr == nil {
			return s.buildResponse(candidateID, rawRefresh, me)
		}

		// Handle concurrent first sign-in for the same provider subject by falling through to returning-user path.
		pgErr, isPgErr := errors.AsType[*pgconn.PgError](provErr)
		if !isPgErr || pgErr.Code != pgUniqueViolationCode {
			return nil, provErr
		}

		userID, found, err = db.LookupIdentityUser(ctx, s.pool, provider, claims.Subject)
		if err != nil {
			return nil, fmt.Errorf("retry lookup identity: %w", err)
		}
		if !found {
			return nil, errors.New("identity missing after unique constraint conflict")
		}
	}

	me, err := s.signInReturningUserTx(ctx, userID, params)
	if err != nil {
		return nil, err
	}

	return s.buildResponse(userID, rawRefresh, me)
}

func (s *Service) provisionNewUserTx(ctx context.Context, userID uuid.UUID, p *oidcSignInParams) (*MeResponse, error) {
	var me *MeResponse
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, "INSERT INTO users (id) VALUES ($1)", userID.String()); err != nil {
			return fmt.Errorf("insert user: %w", err)
		}

		if _, err := tx.Exec(ctx, "INSERT INTO entitlements (user_id) VALUES ($1)", userID.String()); err != nil {
			return fmt.Errorf("insert default entitlement: %w", err)
		}

		if _, err := tx.Exec(ctx,
			`INSERT INTO user_identities (user_id, provider, provider_sub, encrypted_apple_refresh_token)
			 VALUES ($1, $2, $3, $4)`,
			userID.String(), p.provider, p.claims.Subject, p.encryptedAppleRefresh,
		); err != nil {
			return fmt.Errorf("insert user identity: %w", err)
		}

		var err error
		me, err = s.insertSessionAndLoadProfileTx(ctx, tx, userID, p)
		return err
	})
	if err != nil {
		return nil, err
	}
	return me, nil
}

func (s *Service) signInReturningUserTx(ctx context.Context, userID uuid.UUID, p *oidcSignInParams) (*MeResponse, error) {
	var me *MeResponse
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if len(p.encryptedAppleRefresh) > 0 {
			if _, err := tx.Exec(ctx,
				`UPDATE user_identities
				 SET encrypted_apple_refresh_token = $3
				 WHERE user_id = $1 AND provider = $2 AND provider_sub = $4`,
				userID.String(), p.provider, p.encryptedAppleRefresh, p.claims.Subject,
			); err != nil {
				return fmt.Errorf("update user identity: %w", err)
			}
		}

		if _, err := tx.Exec(ctx,
			"INSERT INTO entitlements (user_id) VALUES ($1) ON CONFLICT (user_id) DO NOTHING",
			userID.String(),
		); err != nil {
			return fmt.Errorf("ensure entitlement: %w", err)
		}

		var err error
		me, err = s.insertSessionAndLoadProfileTx(ctx, tx, userID, p)
		return err
	})
	if err != nil {
		return nil, err
	}
	return me, nil
}

func (s *Service) insertSessionAndLoadProfileTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, p *oidcSignInParams) (*MeResponse, error) {
	if _, err := tx.Exec(ctx,
		`INSERT INTO user_sessions (user_id, family_id, refresh_token_hash, expires_at)
		 VALUES ($1, $2, $3, $4)`,
		userID.String(), p.familyID.String(), p.refreshHash, p.expiresAt,
	); err != nil {
		return nil, fmt.Errorf("insert user session: %w", err)
	}
	return LoadProfileTx(ctx, tx, userID, p.now, s.quotaLimits)
}

// Refresh atomically rotates a valid refresh token inside its family.
// Replaying a rotated or revoked refresh token immediately revokes the entire session family.
func (s *Service) Refresh(ctx context.Context, rawRefreshToken string) (*Response, error) {
	if s.tokenSigner == nil || s.pool == nil {
		return nil, errors.New("authentication service is not configured")
	}

	tokenHash := HashRefreshToken(rawRefreshToken)
	userID, found, err := db.LookupSessionUser(ctx, s.pool, tokenHash)
	if err != nil {
		return nil, fmt.Errorf("lookup session: %w", err)
	}
	if !found {
		return nil, ErrInvalidToken
	}

	newRaw, newHash, err := GenerateRefreshToken()
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	newExpiresAt := now.Add(s.refreshTTL)

	var (
		invalidToken bool
		me           *MeResponse
	)

	err = db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var (
			sessionID  string
			familyID   string
			replacedBy *string
			expiresAt  time.Time
			revokedAt  *time.Time
		)

		err := tx.QueryRow(ctx,
			`SELECT id::text, family_id::text, replaced_by_session_id::text, expires_at, revoked_at
			 FROM user_sessions
			 WHERE user_id = $1 AND refresh_token_hash = $2
			 FOR UPDATE`,
			userID.String(), tokenHash,
		).Scan(&sessionID, &familyID, &replacedBy, &expiresAt, &revokedAt)
		if errors.Is(err, pgx.ErrNoRows) {
			invalidToken = true
			return nil
		}
		if err != nil {
			return fmt.Errorf("lock session row: %w", err)
		}

		if replacedBy != nil || revokedAt != nil {
			// Commit full family revocation before returning ErrInvalidToken outside the transaction.
			if _, err := tx.Exec(ctx,
				`UPDATE user_sessions
				 SET revoked_at = $2
				 WHERE user_id = $1 AND family_id = $3 AND revoked_at IS NULL`,
				userID.String(), now, familyID,
			); err != nil {
				return fmt.Errorf("revoke reused session family: %w", err)
			}
			invalidToken = true
			return nil
		}

		if !expiresAt.After(now) {
			if _, err := tx.Exec(ctx,
				`UPDATE user_sessions
				 SET revoked_at = $2
				 WHERE user_id = $1 AND id = $3 AND revoked_at IS NULL`,
				userID.String(), now, sessionID,
			); err != nil {
				return fmt.Errorf("revoke expired session: %w", err)
			}
			invalidToken = true
			return nil
		}

		var newSessionID string
		if err := tx.QueryRow(ctx,
			`INSERT INTO user_sessions (user_id, family_id, refresh_token_hash, expires_at)
			 VALUES ($1, $2, $3, $4)
			 RETURNING id::text`,
			userID.String(), familyID, newHash, newExpiresAt,
		).Scan(&newSessionID); err != nil {
			return fmt.Errorf("insert rotated session: %w", err)
		}

		if _, err := tx.Exec(ctx,
			`UPDATE user_sessions
			 SET replaced_by_session_id = $3, revoked_at = $4
			 WHERE user_id = $1 AND id = $2`,
			userID.String(), sessionID, newSessionID, now,
		); err != nil {
			return fmt.Errorf("mark old session rotated: %w", err)
		}

		me, err = LoadProfileTx(ctx, tx, userID, now, s.quotaLimits)
		return err
	})
	if err != nil {
		return nil, err
	}
	if invalidToken {
		return nil, ErrInvalidToken
	}

	return s.buildResponse(userID, newRaw, me)
}

// Logout revokes the refresh token family belonging to the authenticated user.
func (s *Service) Logout(ctx context.Context, userID uuid.UUID, rawRefreshToken string) error {
	if s.pool == nil {
		return errors.New("authentication service is not configured")
	}

	tokenHash := HashRefreshToken(rawRefreshToken)
	now := s.now().UTC()

	return db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx,
			`UPDATE user_sessions
			 SET revoked_at = $2
			 WHERE user_id = $1
			   AND revoked_at IS NULL
			   AND family_id = (
			       SELECT family_id
			       FROM user_sessions
			       WHERE user_id = $1 AND refresh_token_hash = $3
			   )`,
			userID.String(), now, tokenHash,
		)
		if err != nil {
			return fmt.Errorf("revoke logout session family: %w", err)
		}
		return nil
	})
}

func (s *Service) buildResponse(userID uuid.UUID, rawRefresh string, me *MeResponse) (*Response, error) {
	accessToken, err := s.tokenSigner.Issue(userID)
	if err != nil {
		return nil, err
	}

	return &Response{
		AccessToken:  accessToken,
		TokenType:    "Bearer",
		ExpiresIn:    int(s.tokenSigner.TTL().Seconds()),
		RefreshToken: rawRefresh,
		User:         *me,
	}, nil
}

// LoadProfileTx loads non-content account metadata, entitlement summary, and monthly quota usage.
func LoadProfileTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, now time.Time, limits QuotaLimits) (*MeResponse, error) {
	me := new(MeResponse)

	var consentVersion *string
	err := tx.QueryRow(ctx,
		`SELECT id::text, ai_consent_at, ai_consent_version, updated_at
		 FROM users
		 WHERE id = $1`,
		userID.String(),
	).Scan(&me.ID, &me.AIConsentAt, &consentVersion, &me.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrUserNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("load user profile: %w", err)
	}
	me.UpdatedAt = me.UpdatedAt.UTC()
	if me.AIConsentAt != nil {
		if consentVersion == nil || *consentVersion != ActiveAIConsentVersion {
			me.AIConsentAt = nil
		} else {
			me.AIConsentAt = new(me.AIConsentAt.UTC())
		}
	}

	err = tx.QueryRow(ctx,
		`SELECT tier, status, expires_at, will_renew, updated_at
		 FROM entitlements
		 WHERE user_id = $1`,
		userID.String(),
	).Scan(&me.Entitlement.Tier, &me.Entitlement.Status, &me.Entitlement.ExpiresAt, &me.Entitlement.WillRenew, &me.Entitlement.UpdatedAt)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		me.Entitlement = EntitlementSummary{
			Tier:      "free",
			Status:    "active",
			WillRenew: false,
			UpdatedAt: me.UpdatedAt,
		}
	case err != nil:
		return nil, fmt.Errorf("load entitlement: %w", err)
	default:
		me.Entitlement.UpdatedAt = me.Entitlement.UpdatedAt.UTC()
		if me.Entitlement.ExpiresAt != nil {
			me.Entitlement.ExpiresAt = new(me.Entitlement.ExpiresAt.UTC())
		}
	}

	now = now.UTC()
	monthStart := time.Date(now.Year(), now.Month(), 1, 0, 0, 0, 0, time.UTC)
	periodResetsAt := monthStart.AddDate(0, 1, 0)

	var (
		audioSeconds    int64
		reflectionsUsed int
		insightsUsed    int
	)
	if err := tx.QueryRow(ctx,
		`SELECT
		     COALESCE(SUM(CASE WHEN operation = 'transcribe' THEN audio_seconds ELSE 0 END), 0),
		     COALESCE(COUNT(*) FILTER (WHERE operation = 'reflect'), 0),
		     COALESCE(COUNT(*) FILTER (WHERE operation = 'insight'), 0)
		 FROM usage_ledger
		 WHERE user_id = $1 AND created_at >= $2 AND created_at < $3`,
		userID.String(), monthStart, periodResetsAt,
	).Scan(&audioSeconds, &reflectionsUsed, &insightsUsed); err != nil {
		return nil, fmt.Errorf("load monthly usage: %w", err)
	}

	normalizedLimits := limits.Normalize()
	voiceLimit := normalizedLimits.FreeVoiceMinutes
	reflectionsLimit := normalizedLimits.FreeReflections
	insightsLimit := normalizedLimits.FreeInsights
	if HasActiveProEntitlement(me.Entitlement.Tier, me.Entitlement.Status, me.Entitlement.ExpiresAt, now) {
		voiceLimit = normalizedLimits.ProVoiceMinutes
		reflectionsLimit = normalizedLimits.ProReflections
		insightsLimit = normalizedLimits.ProInsights
	}

	me.Quota = QuotaSummary{
		VoiceMinutesUsed:  float64(audioSeconds) / 60.0,
		VoiceMinutesLimit: voiceLimit,
		ReflectionsUsed:   reflectionsUsed,
		ReflectionsLimit:  reflectionsLimit,
		InsightsUsed:      insightsUsed,
		InsightsLimit:     insightsLimit,
		PeriodResetsAt:    periodResetsAt,
	}

	return me, nil
}
