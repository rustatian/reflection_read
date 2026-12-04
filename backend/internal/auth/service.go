package auth

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

const (
	// DefaultAccessTTL is the lifetime of issued JWT access tokens (15 minutes).
	DefaultAccessTTL = 15 * time.Minute
	// DefaultRefreshTTL is the lifetime of opaque rotating refresh tokens (60 days).
	DefaultRefreshTTL = 60 * 24 * time.Hour

	providerApple  = "apple"
	providerGoogle = "google"

	freeVoiceMinutesLimit = 10
	freeReflectionsLimit  = 2
	proVoiceMinutesLimit  = 300
	proReflectionsLimit   = 150

	pgUniqueViolationCode = "23505"
)

// QuotaLimits holds configurable monthly AI caps for Free and Pro subscription tiers.
type QuotaLimits struct {
	FreeVoiceMinutes int
	ProVoiceMinutes  int
	FreeReflections  int
	ProReflections   int
}

// DefaultQuotaLimits returns the default monthly Free and Pro voice and reflection limits.
func DefaultQuotaLimits() QuotaLimits {
	return QuotaLimits{
		FreeVoiceMinutes: freeVoiceMinutesLimit,
		ProVoiceMinutes:  proVoiceMinutesLimit,
		FreeReflections:  freeReflectionsLimit,
		ProReflections:   proReflectionsLimit,
	}
}

// Normalize replaces any non-positive limit with its default value.
func (q QuotaLimits) Normalize() QuotaLimits {
	if q.FreeVoiceMinutes <= 0 {
		q.FreeVoiceMinutes = freeVoiceMinutesLimit
	}
	if q.ProVoiceMinutes <= 0 {
		q.ProVoiceMinutes = proVoiceMinutesLimit
	}
	if q.FreeReflections <= 0 {
		q.FreeReflections = freeReflectionsLimit
	}
	if q.ProReflections <= 0 {
		q.ProReflections = proReflectionsLimit
	}
	return q
}

// HasActiveProEntitlement reports whether an entitlement unlocks Pro monthly caps at now.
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

// ErrUserNotFound indicates that no users row exists for the authenticated user ID.
var ErrUserNotFound = errors.New("user not found")

// Response holds issued access and refresh tokens with the reader profile.
type Response struct {
	AccessToken  string
	TokenType    string
	ExpiresIn    int
	RefreshToken string
	User         MeResponse
}

// MeResponse holds the reader profile, entitlement summary, and monthly quota usage.
type MeResponse struct {
	ID           string
	DisplayName  string
	RoleHeadline *string
	Bio          *string
	AvatarGCSKey *string
	AvatarURL    *string
	FocusSkills  []UserSkill
	AIConsentAt  *time.Time
	Entitlement  EntitlementSummary
	Quota        QuotaSummary
	UpdatedAt    time.Time
}

// UserSkill represents a reader skill tag.
type UserSkill struct {
	ID        string
	Name      string
	UpdatedAt time.Time
	DeletedAt *time.Time
	SyncSeq   int64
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
	EnvelopeCipher *envelope.Cipher
	SignAvatarURL  func(ctx context.Context, objectKey string) (string, error)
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
	envelopeCipher *envelope.Cipher
	signAvatarURL  func(ctx context.Context, objectKey string) (string, error)
	quotaLimits    QuotaLimits
	refreshTTL     time.Duration
	now            func() time.Time
	logger         *slog.Logger
}

// NewService constructs an authentication Service with sensible defaults.
func NewService(cfg ServiceConfig) *Service {
	refreshTTL := cfg.RefreshTTL
	if refreshTTL <= 0 {
		refreshTTL = DefaultRefreshTTL
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.Default()
	}

	return &Service{
		pool:           cfg.Pool,
		appleVerifier:  cfg.AppleVerifier,
		googleVerifier: cfg.GoogleVerifier,
		appleClient:    cfg.AppleClient,
		tokenSigner:    cfg.TokenSigner,
		tokenCipher:    cfg.TokenCipher,
		envelopeCipher: cfg.EnvelopeCipher,
		signAvatarURL:  cfg.SignAvatarURL,
		quotaLimits:    cfg.QuotaLimits.Normalize(),
		refreshTTL:     refreshTTL,
		now:            nowFn,
		logger:         logger,
	}
}

// SignInWithApple verifies an Apple ID token, exchanges the authorization code for a refresh token,
// encrypts and stores it, and returns a new access and rotating refresh token pair.
func (s *Service) SignInWithApple(ctx context.Context, idToken, authorizationCode, nonce, displayName string) (Response, error) {
	if s.appleVerifier == nil || s.appleClient == nil || s.tokenCipher == nil || s.tokenSigner == nil || s.pool == nil {
		return Response{}, errors.New("apple authentication is not configured")
	}

	claims, err := s.appleVerifier.Verify(ctx, idToken, nonce)
	if err != nil {
		return Response{}, err
	}

	appleRefreshToken, err := s.appleClient.ExchangeAuthorizationCode(ctx, authorizationCode)
	if err != nil {
		return Response{}, err
	}

	encryptedRefresh, err := s.tokenCipher.Encrypt(appleRefreshToken)
	if err != nil {
		return Response{}, fmt.Errorf("encrypt apple refresh token: %w", err)
	}

	resolvedName := truncateRunes(cmp.Or(strings.TrimSpace(displayName), strings.TrimSpace(claims.Name)), maxDisplayNameLength)
	return s.signInOIDC(ctx, providerApple, claims, resolvedName, encryptedRefresh)
}

// SignInWithGoogle verifies a Google ID token and returns a new access and rotating refresh token pair.
func (s *Service) SignInWithGoogle(ctx context.Context, idToken, nonce string) (Response, error) {
	if s.googleVerifier == nil || s.tokenSigner == nil || s.pool == nil {
		return Response{}, errors.New("google authentication is not configured")
	}

	claims, err := s.googleVerifier.Verify(ctx, idToken, nonce)
	if err != nil {
		return Response{}, err
	}

	return s.signInOIDC(ctx, providerGoogle, claims, truncateRunes(strings.TrimSpace(claims.Name), maxDisplayNameLength), nil)
}

type oidcSignInParams struct {
	provider              string
	claims                OIDCClaims
	displayName           string
	encryptedAppleRefresh []byte
	familyID              uuid.UUID
	refreshHash           []byte
	now                   time.Time
	expiresAt             time.Time
}

func (s *Service) signInOIDC(ctx context.Context, provider string, claims OIDCClaims, displayName string, encryptedAppleRefresh []byte) (Response, error) {
	rawRefresh, refreshHash, err := GenerateRefreshToken()
	if err != nil {
		return Response{}, err
	}

	now := s.now().UTC()
	params := &oidcSignInParams{
		provider:              provider,
		claims:                claims,
		displayName:           displayName,
		encryptedAppleRefresh: encryptedAppleRefresh,
		familyID:              uuid.NewV7(),
		refreshHash:           refreshHash,
		now:                   now,
		expiresAt:             now.Add(s.refreshTTL),
	}

	userID, found, err := db.LookupIdentityUser(ctx, s.pool, provider, claims.Subject)
	if err != nil {
		return Response{}, fmt.Errorf("lookup identity: %w", err)
	}

	if !found {
		candidateID := uuid.NewV7()
		me, provErr := s.provisionNewUserTx(ctx, candidateID, params)
		if provErr == nil {
			s.populateAvatarURL(ctx, me)
			return s.buildResponse(candidateID, rawRefresh, me)
		}

		// Handle concurrent first sign-in for the same provider subject by falling through to returning-user path.
		pgErr, isPgErr := errors.AsType[*pgconn.PgError](provErr)
		if !isPgErr || pgErr.Code != pgUniqueViolationCode {
			return Response{}, provErr
		}

		userID, found, err = db.LookupIdentityUser(ctx, s.pool, provider, claims.Subject)
		if err != nil {
			return Response{}, fmt.Errorf("retry lookup identity: %w", err)
		}
		if !found {
			return Response{}, errors.New("identity missing after unique constraint conflict")
		}
	}

	me, err := s.signInReturningUserTx(ctx, userID, params)
	if err != nil {
		return Response{}, err
	}

	s.populateAvatarURL(ctx, me)
	return s.buildResponse(userID, rawRefresh, me)
}

func (s *Service) provisionNewUserTx(ctx context.Context, userID uuid.UUID, p *oidcSignInParams) (*MeResponse, error) {
	var me *MeResponse
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx,
			"INSERT INTO users (id, display_name) VALUES ($1, '')",
			userID.String(),
		); err != nil {
			return fmt.Errorf("insert user: %w", err)
		}

		encDisplayName := p.displayName
		encEmail := p.claims.Email
		if s.envelopeCipher != nil {
			key, err := s.envelopeCipher.WriteKeyTx(ctx, tx, userID)
			if err != nil {
				return fmt.Errorf("create user encryption key: %w", err)
			}
			if p.displayName != "" {
				encDisplayName, err = key.EncryptString(envelope.FieldAAD(userID, "users", userID.String(), "display_name"), p.displayName)
				if err != nil {
					return fmt.Errorf("encrypt display name: %w", err)
				}
			}
			if p.claims.Email != "" {
				encEmail, err = key.EncryptString(envelope.FieldAAD(userID, "user_identities", p.provider+":"+p.claims.Subject, "email"), p.claims.Email)
				if err != nil {
					return fmt.Errorf("encrypt user email: %w", err)
				}
			}
		}

		if encDisplayName != "" {
			if _, err := tx.Exec(ctx,
				"UPDATE users SET display_name = $2 WHERE id = $1",
				userID.String(), encDisplayName,
			); err != nil {
				return fmt.Errorf("update display name: %w", err)
			}
		}

		if _, err := tx.Exec(ctx,
			"INSERT INTO entitlements (user_id) VALUES ($1)",
			userID.String(),
		); err != nil {
			return fmt.Errorf("insert default entitlement: %w", err)
		}

		if _, err := tx.Exec(ctx,
			`INSERT INTO user_identities (user_id, provider, provider_sub, email, encrypted_apple_refresh_token)
			 VALUES ($1, $2, $3, NULLIF($4, ''), $5)`,
			userID.String(), p.provider, p.claims.Subject, encEmail, p.encryptedAppleRefresh,
		); err != nil {
			return fmt.Errorf("insert user identity: %w", err)
		}

		if _, err := tx.Exec(ctx,
			`INSERT INTO user_sessions (user_id, family_id, refresh_token_hash, expires_at)
			 VALUES ($1, $2, $3, $4)`,
			userID.String(), p.familyID.String(), p.refreshHash, p.expiresAt,
		); err != nil {
			return fmt.Errorf("insert user session: %w", err)
		}

		var loadErr error
		me, loadErr = LoadProfileTx(ctx, tx, userID, p.now, s.quotaLimits, s.envelopeCipher)
		return loadErr
	})
	if err != nil {
		return nil, err
	}
	return me, nil
}

func (s *Service) signInReturningUserTx(ctx context.Context, userID uuid.UUID, p *oidcSignInParams) (*MeResponse, error) {
	var me *MeResponse
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		encEmail := p.claims.Email
		encDisplayName := p.displayName
		if s.envelopeCipher != nil && (p.claims.Email != "" || p.displayName != "") {
			key, err := s.envelopeCipher.WriteKeyTx(ctx, tx, userID)
			if err != nil {
				return fmt.Errorf("load user encryption key: %w", err)
			}
			if p.claims.Email != "" {
				encEmail, err = key.EncryptString(envelope.FieldAAD(userID, "user_identities", p.provider+":"+p.claims.Subject, "email"), p.claims.Email)
				if err != nil {
					return fmt.Errorf("encrypt user email: %w", err)
				}
			}
			if p.displayName != "" {
				encDisplayName, err = key.EncryptString(envelope.FieldAAD(userID, "users", userID.String(), "display_name"), p.displayName)
				if err != nil {
					return fmt.Errorf("encrypt display name: %w", err)
				}
			}
		}

		if _, err := tx.Exec(ctx,
			`UPDATE user_identities
			 SET email = COALESCE(NULLIF($3, ''), email),
			     encrypted_apple_refresh_token = COALESCE($4, encrypted_apple_refresh_token)
			 WHERE user_id = $1 AND provider = $2 AND provider_sub = $5`,
			userID.String(), p.provider, encEmail, p.encryptedAppleRefresh, p.claims.Subject,
		); err != nil {
			return fmt.Errorf("update user identity: %w", err)
		}

		if encDisplayName != "" {
			if _, err := tx.Exec(ctx,
				"UPDATE users SET display_name = $2 WHERE id = $1 AND display_name = ''",
				userID.String(), encDisplayName,
			); err != nil {
				return fmt.Errorf("backfill display name: %w", err)
			}
		}

		if _, err := tx.Exec(ctx,
			"INSERT INTO entitlements (user_id) VALUES ($1) ON CONFLICT (user_id) DO NOTHING",
			userID.String(),
		); err != nil {
			return fmt.Errorf("ensure entitlement: %w", err)
		}

		if _, err := tx.Exec(ctx,
			`INSERT INTO user_sessions (user_id, family_id, refresh_token_hash, expires_at)
			 VALUES ($1, $2, $3, $4)`,
			userID.String(), p.familyID.String(), p.refreshHash, p.expiresAt,
		); err != nil {
			return fmt.Errorf("insert returning session: %w", err)
		}

		var loadErr error
		me, loadErr = LoadProfileTx(ctx, tx, userID, p.now, s.quotaLimits, s.envelopeCipher)
		return loadErr
	})
	if err != nil {
		return nil, err
	}
	return me, nil
}

// Refresh atomically rotates a valid refresh token inside its family.
// Replaying a rotated or revoked refresh token immediately revokes the entire session family.
func (s *Service) Refresh(ctx context.Context, rawRefreshToken string) (Response, error) {
	if s.tokenSigner == nil || s.pool == nil {
		return Response{}, errors.New("authentication service is not configured")
	}

	tokenHash := HashRefreshToken(rawRefreshToken)
	userID, found, err := db.LookupSessionUser(ctx, s.pool, tokenHash)
	if err != nil {
		return Response{}, fmt.Errorf("lookup session: %w", err)
	}
	if !found {
		return Response{}, ErrInvalidToken
	}

	newRaw, newHash, err := GenerateRefreshToken()
	if err != nil {
		return Response{}, err
	}

	now := s.now().UTC()
	newExpiresAt := now.Add(s.refreshTTL)

	var (
		invalidToken bool
		me           *MeResponse
	)

	err = db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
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

		me, err = LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		return err
	})
	if err != nil {
		return Response{}, err
	}
	if invalidToken {
		return Response{}, ErrInvalidToken
	}

	s.populateAvatarURL(ctx, me)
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

func (s *Service) buildResponse(userID uuid.UUID, rawRefresh string, me *MeResponse) (Response, error) {
	accessToken, err := s.tokenSigner.Issue(userID)
	if err != nil {
		return Response{}, err
	}

	return Response{
		AccessToken:  accessToken,
		TokenType:    "Bearer",
		ExpiresIn:    int(s.tokenSigner.TTL().Seconds()),
		RefreshToken: rawRefresh,
		User:         *me,
	}, nil
}

func (s *Service) populateAvatarURL(ctx context.Context, me *MeResponse) {
	if s.signAvatarURL == nil || me == nil || me.AvatarGCSKey == nil || *me.AvatarGCSKey == "" {
		return
	}
	signed, err := s.signAvatarURL(ctx, *me.AvatarGCSKey)
	if err != nil {
		s.logger.WarnContext(ctx, "failed to sign avatar url", slog.String("error", err.Error()))
		return
	}
	me.AvatarURL = new(signed)
}

// LoadProfileTx loads the reader profile, focus skills, entitlement summary, and monthly quota usage.
func LoadProfileTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, now time.Time, limits QuotaLimits, cipher *envelope.Cipher) (*MeResponse, error) {
	me := new(MeResponse)

	err := tx.QueryRow(ctx,
		`SELECT id::text, display_name, role_headline, bio, avatar_gcs_key, ai_consent_at, updated_at
		 FROM users
		 WHERE id = $1`,
		userID.String(),
	).Scan(&me.ID, &me.DisplayName, &me.RoleHeadline, &me.Bio, &me.AvatarGCSKey, &me.AIConsentAt, &me.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrUserNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("load user profile: %w", err)
	}
	if me.DisplayName, err = cipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "users", userID.String(), "display_name"), me.DisplayName); err != nil {
		return nil, fmt.Errorf("decrypt display name: %w", err)
	}
	if me.RoleHeadline, err = cipher.DecryptOptionalStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "users", userID.String(), "role_headline"), me.RoleHeadline); err != nil {
		return nil, fmt.Errorf("decrypt role headline: %w", err)
	}
	if me.Bio, err = cipher.DecryptOptionalStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "users", userID.String(), "bio"), me.Bio); err != nil {
		return nil, fmt.Errorf("decrypt bio: %w", err)
	}
	me.UpdatedAt = me.UpdatedAt.UTC()
	if me.AIConsentAt != nil {
		me.AIConsentAt = new(me.AIConsentAt.UTC())
	}

	rows, err := tx.Query(ctx,
		`SELECT s.id::text, s.name, s.updated_at, s.deleted_at, s.sync_seq
		 FROM user_focus_skills ufs
		 JOIN user_skills s ON s.user_id = ufs.user_id AND s.id = ufs.user_skill_id
		 WHERE ufs.user_id = $1 AND s.deleted_at IS NULL
		 ORDER BY ufs.created_at ASC, s.name ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load focus skills: %w", err)
	}
	defer rows.Close()

	for rows.Next() {
		var skill UserSkill
		if err := rows.Scan(&skill.ID, &skill.Name, &skill.UpdatedAt, &skill.DeletedAt, &skill.SyncSeq); err != nil {
			return nil, fmt.Errorf("scan focus skill: %w", err)
		}
		skill.UpdatedAt = skill.UpdatedAt.UTC()
		if skill.DeletedAt != nil {
			skill.DeletedAt = new(skill.DeletedAt.UTC())
		}
		me.FocusSkills = append(me.FocusSkills, skill)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate focus skills: %w", err)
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
	)
	if err := tx.QueryRow(ctx,
		`SELECT
		     COALESCE(SUM(CASE WHEN operation = 'transcribe' THEN audio_seconds ELSE 0 END), 0),
		     COALESCE(COUNT(*) FILTER (WHERE operation = 'reflect'), 0)
		 FROM usage_ledger
		 WHERE user_id = $1 AND created_at >= $2 AND created_at < $3`,
		userID.String(), monthStart, periodResetsAt,
	).Scan(&audioSeconds, &reflectionsUsed); err != nil {
		return nil, fmt.Errorf("load monthly usage: %w", err)
	}

	normalizedLimits := limits.Normalize()
	voiceLimit := normalizedLimits.FreeVoiceMinutes
	reflectionsLimit := normalizedLimits.FreeReflections
	if HasActiveProEntitlement(me.Entitlement.Tier, me.Entitlement.Status, me.Entitlement.ExpiresAt, now) {
		voiceLimit = normalizedLimits.ProVoiceMinutes
		reflectionsLimit = normalizedLimits.ProReflections
	}

	me.Quota = QuotaSummary{
		VoiceMinutesUsed:  float64(audioSeconds) / 60.0,
		VoiceMinutesLimit: voiceLimit,
		ReflectionsUsed:   reflectionsUsed,
		ReflectionsLimit:  reflectionsLimit,
		PeriodResetsAt:    periodResetsAt,
	}

	return me, nil
}

func truncateRunes(s string, maxRunes int) string {
	count := 0
	for i := range s {
		if count == maxRunes {
			return s[:i]
		}
		count++
	}
	return s
}
