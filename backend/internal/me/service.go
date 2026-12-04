// Package me implements reader profile management, avatar upload URLs, AI consent gating, and account deletion.
package me

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

const (
	// DefaultAvatarUploadTTL is the lifetime of V4 Signed PUT URLs for profile avatar uploads.
	DefaultAvatarUploadTTL = 5 * time.Minute
	// DefaultAvatarDownloadTTL is the lifetime of V4 Signed GET URLs for profile avatar downloads.
	DefaultAvatarDownloadTTL = 15 * time.Minute
	// MaxAvatarSizeBytes is the maximum allowed avatar upload size (5 MiB).
	MaxAvatarSizeBytes int64 = 5 * 1024 * 1024

	maxDisplayNameLength    = 120
	maxRoleHeadlineLength   = 160
	maxBioLength            = 1000
	maxAvatarGCSKeyLength   = 512
	maxFocusSkills          = 20
	maxSkillNameLength      = 60
	maxConsentVersionLength = 32
)

// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
var ErrInvalidInput = errors.New("invalid input")

// MediaStore signs private user media URLs and purges tenant GCS object prefixes.
type MediaStore interface {
	SignPutURL(ctx context.Context, objectKey, contentType string, maxBytes int64, expiresAt time.Time) (string, map[string]string, error)
	SignGetURL(ctx context.Context, objectKey string, expiresAt time.Time) (string, error)
	DeletePrefix(ctx context.Context, prefix string) error
}

// AppleRevoker revokes a Sign in with Apple refresh token during account deletion.
type AppleRevoker interface {
	RevokeRefreshToken(ctx context.Context, refreshToken string) error
}

// BillingCustomerDeleter deletes a user's customer record from the billing provider during account deletion.
type BillingCustomerDeleter interface {
	DeleteCustomer(ctx context.Context, appUserID string) error
}

// ConsentChecker checks whether a user has recorded cloud AI processing consent.
type ConsentChecker interface {
	HasAIConsent(ctx context.Context, userID uuid.UUID) (bool, error)
}

// SignedUpload holds a short-lived signed upload URL and required HTTP headers.
type SignedUpload struct {
	ObjectKey     string
	UploadURL     string
	UploadHeaders map[string]string
	ExpiresAt     time.Time
	MaxBytes      int64
}

// UpdateProfileInput describes a FieldMask-scoped partial profile update.
type UpdateProfileInput struct {
	SetDisplayName  bool
	DisplayName     *string
	SetRoleHeadline bool
	RoleHeadline    *string
	SetBio          bool
	Bio             *string
	SetAvatarGCSKey bool
	AvatarGCSKey    *string
	SetFocusSkills  bool
	FocusSkills     []string
}

// ServiceConfig wires dependencies for the reader profile and compliance service.
type ServiceConfig struct {
	Pool           *pgxpool.Pool
	Media          MediaStore
	AppleRevoker   AppleRevoker
	BillingDeleter BillingCustomerDeleter
	TokenCipher    *auth.TokenCipher
	EnvelopeCipher *envelope.Cipher
	QuotaLimits    auth.QuotaLimits
	Now            func() time.Time
	Logger         *slog.Logger
}

// Service implements MeService business logic and AI consent verification.
type Service struct {
	pool           *pgxpool.Pool
	media          MediaStore
	appleRevoker   AppleRevoker
	billingDeleter BillingCustomerDeleter
	tokenCipher    *auth.TokenCipher
	envelopeCipher *envelope.Cipher
	quotaLimits    auth.QuotaLimits
	now            func() time.Time
	logger         *slog.Logger
}

// NewService constructs a MeService with default clock and logger fallbacks.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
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
		media:          cfg.Media,
		appleRevoker:   cfg.AppleRevoker,
		billingDeleter: cfg.BillingDeleter,
		tokenCipher:    cfg.TokenCipher,
		envelopeCipher: cfg.EnvelopeCipher,
		quotaLimits:    cfg.QuotaLimits.Normalize(),
		now:            nowFn,
		logger:         logger,
	}
}

// GetMe loads the authenticated user's profile, entitlement, quota, and signed avatar URL.
func (s *Service) GetMe(ctx context.Context, userID uuid.UUID) (*auth.MeResponse, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	now := s.now().UTC()
	var profile *auth.MeResponse
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var loadErr error
		profile, loadErr = auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		return loadErr
	})
	if err != nil {
		return nil, err
	}

	s.signAvatarIfPresent(ctx, profile, now)
	return profile, nil
}

// UpdateMe applies a validated FieldMask update to the user's profile and reading focus skills.
func (s *Service) UpdateMe(ctx context.Context, userID uuid.UUID, input *UpdateProfileInput) (*auth.MeResponse, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	validated, err := validateUpdateInput(userID, input)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	var profile *auth.MeResponse

	err = db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if err := applyUserColumnUpdatesTx(ctx, tx, userID, validated, s.envelopeCipher); err != nil {
			return err
		}
		if validated.SetFocusSkills {
			if err := replaceFocusSkillsTx(ctx, tx, userID, validated.focusSkills, now); err != nil {
				return err
			}
		}

		var loadErr error
		profile, loadErr = auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		return loadErr
	})
	if err != nil {
		return nil, err
	}

	s.signAvatarIfPresent(ctx, profile, now)
	return profile, nil
}

// InitAvatarUpload validates image upload parameters and mints a 5-minute V4 Signed PUT URL.
func (s *Service) InitAvatarUpload(ctx context.Context, userID uuid.UUID, contentType string, sizeBytes int64) (*SignedUpload, error) {
	if s.pool == nil || s.media == nil {
		return nil, errors.New("avatar upload storage is not configured")
	}

	normalizedType := strings.ToLower(strings.TrimSpace(contentType))
	ext, ok := avatarExtension(normalizedType)
	if !ok {
		return nil, fmt.Errorf("%w: content_type must be image/jpeg, image/png, or image/webp", ErrInvalidInput)
	}
	if sizeBytes < 1 || sizeBytes > MaxAvatarSizeBytes {
		return nil, fmt.Errorf("%w: size_bytes must be between 1 and %d", ErrInvalidInput, MaxAvatarSizeBytes)
	}

	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var exists int
		if err := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id = $1", userID.String()).Scan(&exists); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return auth.ErrUserNotFound
			}
			return fmt.Errorf("check user exists: %w", err)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	expiresAt := now.Add(DefaultAvatarUploadTTL)
	objectKey := fmt.Sprintf("users/%s/avatars/%s%s", userID.String(), uuid.NewV7().String(), ext)

	uploadURL, headers, err := s.media.SignPutURL(ctx, objectKey, normalizedType, MaxAvatarSizeBytes, expiresAt)
	if err != nil {
		return nil, fmt.Errorf("sign avatar upload url: %w", err)
	}

	return &SignedUpload{
		ObjectKey:     objectKey,
		UploadURL:     uploadURL,
		UploadHeaders: headers,
		ExpiresAt:     expiresAt,
		MaxBytes:      MaxAvatarSizeBytes,
	}, nil
}

// RecordAIConsent records the user's cloud AI processing consent timestamp, version, and audit event.
func (s *Service) RecordAIConsent(ctx context.Context, userID uuid.UUID, consentVersion string) (*auth.MeResponse, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	trimmed := strings.TrimSpace(consentVersion)
	runeCount := utf8.RuneCountInString(trimmed)
	if runeCount < 1 || runeCount > maxConsentVersionLength {
		return nil, fmt.Errorf("%w: consent_version must be between 1 and %d characters", ErrInvalidInput, maxConsentVersionLength)
	}

	var (
		profile  *auth.MeResponse
		now      time.Time
		recorded bool
	)

	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		now = s.now().UTC()
		var (
			currentAt      *time.Time
			currentVersion *string
		)
		err := tx.QueryRow(ctx,
			`SELECT ai_consent_at, ai_consent_version
			 FROM users
			 WHERE id = $1
			 FOR UPDATE`,
			userID.String(),
		).Scan(&currentAt, &currentVersion)
		if errors.Is(err, pgx.ErrNoRows) {
			return auth.ErrUserNotFound
		}
		if err != nil {
			return fmt.Errorf("load ai consent for grant: %w", err)
		}

		// Keep retries with the active consent version idempotent without duplicating audit events.
		alreadyCurrent := currentAt != nil && currentVersion != nil && *currentVersion == trimmed
		if !alreadyCurrent {
			if _, err := tx.Exec(ctx,
				`UPDATE users
				 SET ai_consent_at = $2, ai_consent_version = $3
				 WHERE id = $1`,
				userID.String(), now, trimmed,
			); err != nil {
				return fmt.Errorf("record ai consent: %w", err)
			}

			if _, err := tx.Exec(ctx,
				`INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version, created_at)
				 VALUES ($1, $2, 'ai_processing', 'granted', $3, $4)`,
				uuid.NewV7().String(), userID.String(), trimmed, now,
			); err != nil {
				return fmt.Errorf("record ai consent audit event: %w", err)
			}
			recorded = true
		}

		var loadErr error
		profile, loadErr = auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		return loadErr
	})
	if err != nil {
		return nil, err
	}

	s.signAvatarIfPresent(ctx, profile, now)
	if recorded {
		s.logger.InfoContext(ctx, "ai consent granted",
			slog.String("user_id", userID.String()),
			slog.String("consent_version", trimmed),
		)
	}
	return profile, nil
}

// RevokeAIConsent withdraws cloud AI processing consent (GDPR Art. 7(3)), records an audit event,
// and marks in-flight AI jobs failed so clients do not poll indefinitely.
func (s *Service) RevokeAIConsent(ctx context.Context, userID uuid.UUID) (*auth.MeResponse, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	var (
		profile      *auth.MeResponse
		now          time.Time
		wasConsented bool
		prevVersion  *string
	)

	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		now = s.now().UTC()
		var currentConsentAt *time.Time
		err := tx.QueryRow(ctx,
			`SELECT ai_consent_at, ai_consent_version
			 FROM users
			 WHERE id = $1
			 FOR UPDATE`,
			userID.String(),
		).Scan(&currentConsentAt, &prevVersion)
		if errors.Is(err, pgx.ErrNoRows) {
			return auth.ErrUserNotFound
		}
		if err != nil {
			return fmt.Errorf("load ai consent for revocation: %w", err)
		}
		wasConsented = currentConsentAt != nil

		if wasConsented || prevVersion != nil {
			if _, err := tx.Exec(ctx,
				`UPDATE users
				 SET ai_consent_at = NULL, ai_consent_version = NULL
				 WHERE id = $1`,
				userID.String(),
			); err != nil {
				return fmt.Errorf("clear ai consent: %w", err)
			}
		}

		if wasConsented {
			if _, err := tx.Exec(ctx,
				`INSERT INTO user_consent_events (id, user_id, consent_type, action, consent_version, created_at)
				 VALUES ($1, $2, 'ai_processing', 'revoked', $3, $4)`,
				uuid.NewV7().String(), userID.String(), prevVersion, now,
			); err != nil {
				return fmt.Errorf("record ai consent revocation audit event: %w", err)
			}
		}

		if _, err := tx.Exec(ctx,
			`UPDATE notes
			 SET transcription_status = 'failed', transcription_error = 'AI consent withdrawn'
			 WHERE user_id = $1 AND kind = 'voice' AND transcription_status = 'processing' AND deleted_at IS NULL`,
			userID.String(),
		); err != nil {
			return fmt.Errorf("fail in-flight voice transcriptions on consent revoke: %w", err)
		}
		if _, err := tx.Exec(ctx,
			`UPDATE reflections
			 SET status = 'failed'
			 WHERE user_id = $1 AND status IN ('queued', 'processing') AND deleted_at IS NULL`,
			userID.String(),
		); err != nil {
			return fmt.Errorf("fail in-flight reflections on consent revoke: %w", err)
		}
		if _, err := tx.Exec(ctx,
			`UPDATE insight_snapshots
			 SET status = 'failed'
			 WHERE user_id = $1 AND status IN ('queued', 'processing') AND deleted_at IS NULL`,
			userID.String(),
		); err != nil {
			return fmt.Errorf("fail in-flight insights on consent revoke: %w", err)
		}

		var loadErr error
		profile, loadErr = auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		return loadErr
	})
	if err != nil {
		return nil, err
	}

	s.signAvatarIfPresent(ctx, profile, now)
	if wasConsented {
		s.logger.InfoContext(ctx, "ai consent revoked", slog.String("user_id", userID.String()))
	}
	return profile, nil
}

// HasAIConsent reports whether userID has a non-null users.ai_consent_at timestamp.
func (s *Service) HasAIConsent(ctx context.Context, userID uuid.UUID) (bool, error) {
	if s.pool == nil {
		return false, errors.New("me service database pool is not configured")
	}

	var consented bool
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx,
			"SELECT ai_consent_at IS NOT NULL FROM users WHERE id = $1",
			userID.String(),
		).Scan(&consented)
		if errors.Is(err, pgx.ErrNoRows) {
			return auth.ErrUserNotFound
		}
		if err != nil {
			return fmt.Errorf("check ai consent: %w", err)
		}
		return nil
	})
	if err != nil {
		return false, err
	}
	return consented, nil
}

// DeleteMe revokes sessions and Sign in with Apple refresh tokens (App Store Guideline 5.1.1(v) / TN3194),
// deletes the RevenueCat customer record and all GCS objects under users/{user_id}/, shreds user_keys,
// and hard-deletes the users row cascading all tenant data.
func (s *Service) DeleteMe(ctx context.Context, userID uuid.UUID) error {
	if s.pool == nil || s.media == nil {
		return errors.New("account deletion dependencies are not configured")
	}

	now := s.now().UTC()
	var (
		userExists         bool
		encryptedTokens    [][]byte
		missingAppleTokens int
	)

	// Commit session revocation before making outbound Apple or GCS calls so tokens cannot refresh during deletion.
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var exists int
		err := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id = $1", userID.String()).Scan(&exists)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("check user for deletion: %w", err)
		}
		userExists = true

		if _, err := tx.Exec(ctx,
			`UPDATE user_sessions
			 SET revoked_at = $2
			 WHERE user_id = $1 AND revoked_at IS NULL`,
			userID.String(), now,
		); err != nil {
			return fmt.Errorf("revoke user sessions: %w", err)
		}

		rows, err := tx.Query(ctx,
			`SELECT encrypted_apple_refresh_token
			 FROM user_identities
			 WHERE user_id = $1 AND provider = 'apple'`,
			userID.String(),
		)
		if err != nil {
			return fmt.Errorf("load apple identities: %w", err)
		}
		defer rows.Close()

		for rows.Next() {
			var encrypted []byte
			if err := rows.Scan(&encrypted); err != nil {
				return fmt.Errorf("scan apple refresh token: %w", err)
			}
			if len(encrypted) == 0 {
				missingAppleTokens++
				continue
			}
			encryptedTokens = append(encryptedTokens, encrypted)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	if !userExists {
		return nil
	}

	if missingAppleTokens > 0 {
		s.logger.WarnContext(ctx, "apple identity missing refresh token during account deletion", slog.Int("count", missingAppleTokens))
	}

	if len(encryptedTokens) > 0 {
		if s.tokenCipher == nil || s.appleRevoker == nil {
			return errors.New("apple token revocation is not configured")
		}
		for _, ciphertext := range encryptedTokens {
			refreshToken, err := s.tokenCipher.Decrypt(ciphertext)
			if err != nil {
				return fmt.Errorf("decrypt apple refresh token: %w", err)
			}
			if err := s.appleRevoker.RevokeRefreshToken(ctx, refreshToken); err != nil {
				return fmt.Errorf("revoke apple refresh token: %w", err)
			}
		}
	}

	if s.billingDeleter != nil {
		if err := s.billingDeleter.DeleteCustomer(ctx, userID.String()); err != nil {
			return fmt.Errorf("delete billing customer: %w", err)
		}
	}

	if err := s.media.DeletePrefix(ctx, "users/"+userID.String()+"/"); err != nil {
		return fmt.Errorf("delete user media objects: %w", err)
	}

	err = db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if s.envelopeCipher != nil {
			if err := s.envelopeCipher.DeleteUserKeyTx(ctx, tx, userID); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, "DELETE FROM users WHERE id = $1", userID.String()); err != nil {
			return fmt.Errorf("hard-delete user: %w", err)
		}
		return nil
	})
	if err != nil {
		return err
	}
	s.envelopeCipher.Evict(userID)
	return nil
}

func (s *Service) signAvatarIfPresent(ctx context.Context, profile *auth.MeResponse, now time.Time) {
	if s.media == nil || profile == nil || profile.AvatarGCSKey == nil || *profile.AvatarGCSKey == "" {
		return
	}
	signed, err := s.media.SignGetURL(ctx, *profile.AvatarGCSKey, now.Add(DefaultAvatarDownloadTTL))
	if err != nil {
		s.logger.WarnContext(ctx, "failed to sign avatar url", slog.String("error", err.Error()))
		return
	}
	profile.AvatarURL = new(signed)
}

type validatedUpdate struct {
	SetDisplayName  bool
	displayName     string
	SetRoleHeadline bool
	roleHeadline    *string
	SetBio          bool
	bio             *string
	SetAvatarGCSKey bool
	avatarGCSKey    *string
	SetFocusSkills  bool
	focusSkills     []string
}

func validateUpdateInput(userID uuid.UUID, input *UpdateProfileInput) (*validatedUpdate, error) {
	if input == nil || (!input.SetDisplayName && !input.SetRoleHeadline && !input.SetBio && !input.SetAvatarGCSKey && !input.SetFocusSkills) {
		return nil, fmt.Errorf("%w: update_mask must include at least one field", ErrInvalidInput)
	}

	out := &validatedUpdate{
		SetDisplayName:  input.SetDisplayName,
		SetRoleHeadline: input.SetRoleHeadline,
		SetBio:          input.SetBio,
		SetAvatarGCSKey: input.SetAvatarGCSKey,
		SetFocusSkills:  input.SetFocusSkills,
	}

	if input.SetDisplayName {
		if input.DisplayName == nil {
			return nil, fmt.Errorf("%w: display_name cannot be cleared", ErrInvalidInput)
		}
		trimmed := strings.TrimSpace(*input.DisplayName)
		n := utf8.RuneCountInString(trimmed)
		if n < 1 || n > maxDisplayNameLength {
			return nil, fmt.Errorf("%w: display_name must be between 1 and %d characters", ErrInvalidInput, maxDisplayNameLength)
		}
		out.displayName = trimmed
	}

	if input.SetRoleHeadline && input.RoleHeadline != nil {
		trimmed := strings.TrimSpace(*input.RoleHeadline)
		if utf8.RuneCountInString(trimmed) > maxRoleHeadlineLength {
			return nil, fmt.Errorf("%w: role_headline must be at most %d characters", ErrInvalidInput, maxRoleHeadlineLength)
		}
		if trimmed != "" {
			out.roleHeadline = new(trimmed)
		}
	}

	if input.SetBio && input.Bio != nil {
		trimmed := strings.TrimSpace(*input.Bio)
		if utf8.RuneCountInString(trimmed) > maxBioLength {
			return nil, fmt.Errorf("%w: bio must be at most %d characters", ErrInvalidInput, maxBioLength)
		}
		if trimmed != "" {
			out.bio = new(trimmed)
		}
	}

	if input.SetAvatarGCSKey && input.AvatarGCSKey != nil {
		key := *input.AvatarGCSKey
		if !isValidAvatarKey(userID, key) {
			return nil, fmt.Errorf("%w: avatar_gcs_key must belong to this user's avatars prefix", ErrInvalidInput)
		}
		out.avatarGCSKey = new(key)
	}

	if input.SetFocusSkills {
		if len(input.FocusSkills) > maxFocusSkills {
			return nil, fmt.Errorf("%w: focus_skills must contain at most %d items", ErrInvalidInput, maxFocusSkills)
		}
		seen := make(map[string]struct{}, len(input.FocusSkills))
		normalized := make([]string, 0, len(input.FocusSkills))
		for _, raw := range input.FocusSkills {
			trimmed := strings.TrimSpace(raw)
			n := utf8.RuneCountInString(trimmed)
			if n < 1 || n > maxSkillNameLength {
				return nil, fmt.Errorf("%w: each focus skill must be between 1 and %d characters", ErrInvalidInput, maxSkillNameLength)
			}
			lower := strings.ToLower(trimmed)
			if _, dup := seen[lower]; dup {
				continue
			}
			seen[lower] = struct{}{}
			normalized = append(normalized, trimmed)
		}
		out.focusSkills = normalized
	}

	return out, nil
}

func applyUserColumnUpdatesTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, u *validatedUpdate, cipher *envelope.Cipher) error {
	setClauses := make([]string, 0, 4)
	args := []any{userID.String()}

	var key *envelope.UserKey
	needsEncryption := cipher != nil && (u.SetDisplayName || (u.SetRoleHeadline && u.roleHeadline != nil) || (u.SetBio && u.bio != nil))
	if needsEncryption {
		var err error
		key, err = cipher.WriteKeyTx(ctx, tx, userID)
		if err != nil {
			return fmt.Errorf("load user encryption key: %w", err)
		}
	}

	if u.SetDisplayName {
		displayName := u.displayName
		if key != nil {
			var err error
			displayName, err = key.EncryptString(envelope.FieldAAD(userID, "users", userID.String(), "display_name"), displayName)
			if err != nil {
				return fmt.Errorf("encrypt display name: %w", err)
			}
		}
		args = append(args, displayName)
		setClauses = append(setClauses, fmt.Sprintf("display_name = $%d", len(args)))
	}
	if u.SetRoleHeadline {
		roleHeadline := u.roleHeadline
		if key != nil {
			var err error
			roleHeadline, err = key.EncryptOptionalString(envelope.FieldAAD(userID, "users", userID.String(), "role_headline"), roleHeadline)
			if err != nil {
				return fmt.Errorf("encrypt role headline: %w", err)
			}
		}
		args = append(args, roleHeadline)
		setClauses = append(setClauses, fmt.Sprintf("role_headline = $%d", len(args)))
	}
	if u.SetBio {
		bio := u.bio
		if key != nil {
			var err error
			bio, err = key.EncryptOptionalString(envelope.FieldAAD(userID, "users", userID.String(), "bio"), bio)
			if err != nil {
				return fmt.Errorf("encrypt bio: %w", err)
			}
		}
		args = append(args, bio)
		setClauses = append(setClauses, fmt.Sprintf("bio = $%d", len(args)))
	}
	if u.SetAvatarGCSKey {
		args = append(args, u.avatarGCSKey)
		setClauses = append(setClauses, fmt.Sprintf("avatar_gcs_key = $%d", len(args)))
	}
	if len(setClauses) == 0 {
		setClauses = append(setClauses, "updated_at = now()")
	}

	query := "UPDATE users SET " + strings.Join(setClauses, ", ") + " WHERE id = $1"
	tag, err := tx.Exec(ctx, query, args...)
	if err != nil {
		return fmt.Errorf("update user profile: %w", err)
	}
	if tag.RowsAffected() == 0 {
		return auth.ErrUserNotFound
	}
	return nil
}

func replaceFocusSkillsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, skillNames []string, now time.Time) error {
	skillIDs := make([]string, 0, len(skillNames))
	for _, name := range skillNames {
		skillID, err := ensureUserSkillTx(ctx, tx, userID, name)
		if err != nil {
			return err
		}
		skillIDs = append(skillIDs, skillID)
	}

	if _, err := tx.Exec(ctx, "DELETE FROM user_focus_skills WHERE user_id = $1", userID.String()); err != nil {
		return fmt.Errorf("clear focus skills: %w", err)
	}

	for i, skillID := range skillIDs {
		// Stagger created_at by 1 microsecond so ORDER BY created_at ASC preserves client-supplied order.
		createdAt := now.Add(time.Duration(i) * time.Microsecond)
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_focus_skills (user_id, user_skill_id, created_at)
			 VALUES ($1, $2, $3)`,
			userID.String(), skillID, createdAt,
		); err != nil {
			return fmt.Errorf("insert focus skill: %w", err)
		}
	}
	return nil
}

func ensureUserSkillTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, name string) (string, error) {
	var skillID string
	err := tx.QueryRow(ctx,
		`SELECT id::text
		 FROM user_skills
		 WHERE user_id = $1 AND lower(name) = lower($2) AND deleted_at IS NULL`,
		userID.String(), name,
	).Scan(&skillID)
	if err == nil {
		return skillID, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return "", fmt.Errorf("lookup user skill: %w", err)
	}

	newID := uuid.NewV7().String()
	err = tx.QueryRow(ctx,
		`INSERT INTO user_skills (id, user_id, name)
		 VALUES ($1, $2, $3)
		 ON CONFLICT (user_id, lower(name)) WHERE deleted_at IS NULL DO NOTHING
		 RETURNING id::text`,
		newID, userID.String(), name,
	).Scan(&skillID)
	if err == nil {
		return skillID, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return "", fmt.Errorf("insert user skill: %w", err)
	}

	if err := tx.QueryRow(ctx,
		`SELECT id::text
		 FROM user_skills
		 WHERE user_id = $1 AND lower(name) = lower($2) AND deleted_at IS NULL`,
		userID.String(), name,
	).Scan(&skillID); err != nil {
		return "", fmt.Errorf("reload user skill after conflict: %w", err)
	}
	return skillID, nil
}

func avatarExtension(contentType string) (string, bool) {
	switch contentType {
	case "image/jpeg":
		return ".jpg", true
	case "image/png":
		return ".png", true
	case "image/webp":
		return ".webp", true
	default:
		return "", false
	}
}

func isValidAvatarKey(userID uuid.UUID, key string) bool {
	if len(key) > maxAvatarGCSKeyLength {
		return false
	}
	prefix := "users/" + userID.String() + "/avatars/"
	fileName, ok := strings.CutPrefix(key, prefix)
	if !ok || fileName == "" || strings.Contains(fileName, "/") || strings.Contains(fileName, "..") {
		return false
	}
	if strings.ContainsAny(fileName, " \t\r\n\\") {
		return false
	}
	switch fileExtLower(fileName) {
	case ".jpg", ".png", ".webp":
		return true
	default:
		return false
	}
}

func fileExtLower(name string) string {
	stem, ext, found := strings.CutLast(name, ".")
	if !found || stem == "" || ext == "" {
		return ""
	}
	return "." + strings.ToLower(ext)
}
