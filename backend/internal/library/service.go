// Package library implements tenant book library, notes, voice uploads, reflection reads, and actions.
package library

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json/v2"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/protobuf/proto"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

const (
	// DefaultCoverUploadTTL is the lifetime of V4 Signed PUT URLs for private custom book covers.
	DefaultCoverUploadTTL = 5 * time.Minute
	// DefaultVoiceUploadTTL is the lifetime of V4 Signed PUT URLs for voice note audio uploads.
	DefaultVoiceUploadTTL = 5 * time.Minute
	// DefaultMediaDownloadTTL is the lifetime of V4 Signed GET URLs for private covers and voice playback.
	DefaultMediaDownloadTTL = 15 * time.Minute
	// MaxCoverSizeBytes is the maximum allowed custom book cover upload size (5 MiB).
	MaxCoverSizeBytes int64 = 5 * 1024 * 1024
	// MaxVoiceSizeBytes is the maximum allowed voice note audio upload size (2 MiB).
	MaxVoiceSizeBytes int64 = 2 * 1024 * 1024
	// DefaultIdempotencyTTL is the retention period for stored mutating RPC idempotency records.
	DefaultIdempotencyTTL = 24 * time.Hour
	// DefaultFreeVoiceMinutesLimit is the monthly transcription cap in minutes for free-tier readers.
	DefaultFreeVoiceMinutesLimit = 10
	// DefaultProVoiceMinutesLimit is the monthly transcription cap in minutes for active pro-tier readers.
	DefaultProVoiceMinutesLimit = 300
	// DefaultFreeReflectionsLimit is the monthly book reflection cap for free-tier readers.
	DefaultFreeReflectionsLimit = 2
	// DefaultProReflectionsLimit is the monthly book reflection cap for active pro-tier readers.
	DefaultProReflectionsLimit = 150
	// DefaultReflectionCooldown is the minimum delay between reflection generations for one user.
	DefaultReflectionCooldown = 60 * time.Second

	defaultPageLimit     = 50
	maxPageLimit         = 100
	maxBookTitleLength   = 300
	maxBookAuthorLength  = 200
	minPublishedYear     = 1000
	maxPublishedYear     = 2100
	maxBookSkills        = 15
	maxSkillNameLength   = 60
	maxCoverGCSKeyLength = 512
	maxNoteContentLength = 20000
	maxVoiceDurationSec  = 300
	maxWaveformPeaks     = 64
	maxActionTextLength  = 500
	minIdempotencyKeyLen = 8
	maxIdempotencyKeyLen = 128

	pgUniqueViolationCode     = "23505"
	pgForeignKeyViolationCode = "23503"
)

var (
	// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
	ErrInvalidInput = errors.New("invalid input")
	// ErrNotFound marks missing or soft-deleted tenant resources mapped to CodeNotFound.
	ErrNotFound = errors.New("resource not found")
	// ErrAlreadyExists marks duplicate client IDs mapped to CodeAlreadyExists.
	ErrAlreadyExists = errors.New("resource already exists")
	// ErrIdempotencyConflict marks an idempotency-key reused for a different procedure or payload.
	ErrIdempotencyConflict = errors.New("idempotency key conflict")
	// ErrQuotaExceeded marks a monthly AI usage cap breach mapped to CodeResourceExhausted.
	ErrQuotaExceeded = errors.New("monthly ai quota exceeded")
	// ErrCooldownActive marks a per-user reflection cooldown rejection mapped to CodeResourceExhausted.
	ErrCooldownActive = errors.New("please wait before generating another reflection")
)

// MediaStore signs private user media upload and download URLs.
type MediaStore interface {
	SignPutURL(ctx context.Context, objectKey, contentType string, maxBytes int64, expiresAt time.Time) (string, map[string]string, error)
	SignGetURL(ctx context.Context, objectKey string, expiresAt time.Time) (string, error)
}

// MediaSigner signs private user media download URLs.
type MediaSigner interface {
	SignGetURL(ctx context.Context, objectKey string, expiresAt time.Time) (string, error)
}

// CatalogCoverURLer formats public HTTPS URLs for normalized catalog cover objects.
type CatalogCoverURLer interface {
	PublicURL(objectKey string) string
}

// CatalogCoverEnsurer caches normalized catalog covers on first library add.
type CatalogCoverEnsurer interface {
	EnsureCatalogCover(ctx context.Context, catalogBookID uuid.UUID) (string, error)
}

// AudioObjectInspector verifies uploaded private voice objects and their stored byte size via GCS gRPC Attrs.
type AudioObjectInspector interface {
	ObjectSize(ctx context.Context, objectKey string) (int64, error)
}

// TranscriptionEnqueuer enqueues asynchronous voice transcription jobs in Cloud Tasks.
type TranscriptionEnqueuer interface {
	EnqueueTranscribe(ctx context.Context, userID, noteID uuid.UUID, idempotencyKey string) error
}

// ReflectionEnqueuer enqueues asynchronous structured book reflection jobs in Cloud Tasks.
type ReflectionEnqueuer interface {
	EnqueueReflect(ctx context.Context, userID, userBookID, reflectionID uuid.UUID, idempotencyKey string) error
}

// IdempotencyMeta carries validated request metadata for mutating RPC idempotency.
type IdempotencyMeta struct {
	Key         string
	Procedure   string
	RequestHash []byte
}

// SignedUpload holds a short-lived V4 Signed PUT URL and required HTTP headers.
type SignedUpload struct {
	ObjectKey     string            `json:"object_key"`
	UploadURL     string            `json:"upload_url"`
	UploadHeaders map[string]string `json:"upload_headers"`
	ExpiresAt     time.Time         `json:"expires_at"`
	MaxBytes      int64             `json:"max_bytes"`
}

// Counts reports active book counts across reading statuses.
type Counts struct {
	Reading    int32
	Read       int32
	WantToRead int32
	All        int32
}

// UserBook represents a tenant library book with computed progress, skills, cover URL, and note count.
type UserBook struct {
	ID                 string           `json:"id"`
	CatalogBookID      *string          `json:"catalog_book_id,omitzero"`
	Title              string           `json:"title"`
	Author             string           `json:"author"`
	PublishedYear      *int32           `json:"published_year,omitzero"`
	PageCount          *int32           `json:"page_count,omitzero"`
	CurrentPage        int32            `json:"current_page"`
	ProgressPercent    int32            `json:"progress_percent"`
	Status             string           `json:"status"`
	CustomCoverGCSKey  *string          `json:"custom_cover_gcs_key,omitzero"`
	CatalogCoverGCSKey *string          `json:"catalog_cover_gcs_key,omitzero"`
	SourceCoverURL     *string          `json:"source_cover_url,omitzero"`
	CoverURL           *string          `json:"cover_url,omitzero"`
	Skills             []auth.UserSkill `json:"skills"`
	NotesCount         int32            `json:"notes_count"`
	StartedAt          *time.Time       `json:"started_at,omitzero"`
	FinishedAt         *time.Time       `json:"finished_at,omitzero"`
	CreatedAt          time.Time        `json:"created_at"`
	UpdatedAt          time.Time        `json:"updated_at"`
	DeletedAt          *time.Time       `json:"deleted_at,omitzero"`
	SyncSeq            int64            `json:"sync_seq"`
}

// Note represents a text or voice reading note on a library book.
type Note struct {
	ID                  string     `json:"id"`
	UserBookID          string     `json:"user_book_id"`
	Kind                string     `json:"kind"`
	Content             string     `json:"content"`
	AudioGCSKey         *string    `json:"audio_gcs_key,omitzero"`
	WaveformPeaks       []float32  `json:"waveform_peaks,omitempty"`
	AudioDurationSec    *int32     `json:"audio_duration_sec,omitzero"`
	AudioSizeBytes      *int32     `json:"audio_size_bytes,omitzero"`
	TranscriptionStatus *string    `json:"transcription_status,omitzero"`
	TranscriptionError  *string    `json:"transcription_error,omitzero"`
	CreatedAt           time.Time  `json:"created_at"`
	UpdatedAt           time.Time  `json:"updated_at"`
	DeletedAt           *time.Time `json:"deleted_at,omitzero"`
	SyncSeq             int64      `json:"sync_seq"`
}

// Reflection represents a versioned AI reflection with computed staleness.
type Reflection struct {
	ID                   string     `json:"id"`
	UserBookID           string     `json:"user_book_id"`
	Version              int32      `json:"version"`
	Status               string     `json:"status"`
	WhatStayed           *string    `json:"what_stayed,omitzero"`
	WhereStuck           *string    `json:"where_stuck,omitzero"`
	AhaMoments           *string    `json:"aha_moments,omitzero"`
	PersonalConnections  *string    `json:"personal_connections,omitzero"`
	SummaryShort         *string    `json:"summary_short,omitzero"`
	SourceNotesWatermark int64      `json:"source_notes_watermark"`
	GeneratedAt          *time.Time `json:"generated_at,omitzero"`
	Stale                bool       `json:"stale"`
	UpdatedAt            time.Time  `json:"updated_at"`
	DeletedAt            *time.Time `json:"deleted_at,omitzero"`
	SyncSeq              int64      `json:"sync_seq"`
}

// ReflectionAction represents an action item attached to a library book.
type ReflectionAction struct {
	ID           string     `json:"id"`
	UserBookID   string     `json:"user_book_id"`
	ReflectionID *string    `json:"reflection_id,omitzero"`
	Text         string     `json:"text"`
	IsCompleted  bool       `json:"is_completed"`
	CompletedAt  *time.Time `json:"completed_at,omitzero"`
	IsUserEdited bool       `json:"is_user_edited"`
	SortOrder    int32      `json:"sort_order"`
	UpdatedAt    time.Time  `json:"updated_at"`
	DeletedAt    *time.Time `json:"deleted_at,omitzero"`
	SyncSeq      int64      `json:"sync_seq"`
}

// ServiceConfig wires dependencies for LibraryService.
type ServiceConfig struct {
	Pool                   *pgxpool.Pool
	Media                  MediaStore
	AudioObjects           AudioObjectInspector
	TranscribeEnqueuer     TranscriptionEnqueuer
	ReflectEnqueuer        ReflectionEnqueuer
	CatalogCovers          CatalogCoverURLer
	CoverEnsurer           CatalogCoverEnsurer
	EnvelopeCipher         *envelope.Cipher
	IdempotencyTTL         time.Duration
	FreeVoiceMinutesLimit  int
	ProVoiceMinutesLimit   int
	FreeReflectionsLimit   int
	ProReflectionsLimit    int
	ReflectionCooldown     time.Duration
	DailyAICostLimitMicros int64
	Now                    func() time.Time
	Logger                 *slog.Logger
}

// Service implements tenant library books, notes, reflection reads, and actions.
type Service struct {
	pool                  *pgxpool.Pool
	media                 MediaStore
	audioObjects          AudioObjectInspector
	transcribeEnqueuer    TranscriptionEnqueuer
	reflectEnqueuer       ReflectionEnqueuer
	catalogCovers         CatalogCoverURLer
	coverEnsurer          CatalogCoverEnsurer
	envelopeCipher        *envelope.Cipher
	idempotencyTTL        time.Duration
	freeVoiceMinutesLimit int
	proVoiceMinutesLimit  int
	freeReflectionsLimit  int
	proReflectionsLimit   int
	reflectionCooldown    time.Duration
	dailyCostLimitMicros  int64
	now                   func() time.Time
	logger                *slog.Logger
}

// NewService constructs a LibraryService with safe defaults.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
	}
	idemTTL := cfg.IdempotencyTTL
	if idemTTL <= 0 {
		idemTTL = DefaultIdempotencyTTL
	}
	freeVoiceLimit := cfg.FreeVoiceMinutesLimit
	if freeVoiceLimit <= 0 {
		freeVoiceLimit = DefaultFreeVoiceMinutesLimit
	}
	proVoiceLimit := cfg.ProVoiceMinutesLimit
	if proVoiceLimit <= 0 {
		proVoiceLimit = DefaultProVoiceMinutesLimit
	}
	freeReflectLimit := cfg.FreeReflectionsLimit
	if freeReflectLimit <= 0 {
		freeReflectLimit = DefaultFreeReflectionsLimit
	}
	proReflectLimit := cfg.ProReflectionsLimit
	if proReflectLimit <= 0 {
		proReflectLimit = DefaultProReflectionsLimit
	}
	cooldown := cfg.ReflectionCooldown
	if cooldown <= 0 {
		cooldown = DefaultReflectionCooldown
	}
	dailyLimit := cfg.DailyAICostLimitMicros
	if dailyLimit <= 0 {
		dailyLimit = db.DefaultDailyAICostLimitMicros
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
		pool:                  cfg.Pool,
		media:                 cfg.Media,
		audioObjects:          cfg.AudioObjects,
		transcribeEnqueuer:    cfg.TranscribeEnqueuer,
		reflectEnqueuer:       cfg.ReflectEnqueuer,
		catalogCovers:         cfg.CatalogCovers,
		coverEnsurer:          cfg.CoverEnsurer,
		envelopeCipher:        cfg.EnvelopeCipher,
		idempotencyTTL:        idemTTL,
		freeVoiceMinutesLimit: freeVoiceLimit,
		proVoiceMinutesLimit:  proVoiceLimit,
		freeReflectionsLimit:  freeReflectLimit,
		proReflectionsLimit:   proReflectLimit,
		reflectionCooldown:    cooldown,
		dailyCostLimitMicros:  dailyLimit,
		now:                   nowFn,
		logger:                logger,
	}
}

// ResolveBookCoverURL resolves cover_url using precedence: custom signed cover, cached catalog GCS URL, then source_cover_url.
func ResolveBookCoverURL(
	ctx context.Context,
	media MediaSigner,
	catalogCovers CatalogCoverURLer,
	customKey, catalogKey, sourceURL *string,
	expiresAt time.Time,
	logger *slog.Logger,
) *string {
	if customKey != nil && *customKey != "" {
		if media == nil {
			return nil
		}
		signed, err := media.SignGetURL(ctx, *customKey, expiresAt)
		if err != nil {
			if logger != nil {
				logger.WarnContext(ctx, "failed to sign custom book cover url", slog.String("error", err.Error()))
			}
			return nil
		}
		return new(signed)
	}
	if catalogKey != nil && *catalogKey != "" && catalogCovers != nil {
		return new(catalogCovers.PublicURL(*catalogKey))
	}
	if sourceURL != nil && *sourceURL != "" {
		return new(*sourceURL)
	}
	return nil
}

func (s *Service) signBookCoverIfPresent(ctx context.Context, book *UserBook, now time.Time) {
	if book == nil || book.DeletedAt != nil {
		return
	}
	book.CoverURL = ResolveBookCoverURL(
		ctx,
		s.media,
		s.catalogCovers,
		book.CustomCoverGCSKey,
		book.CatalogCoverGCSKey,
		book.SourceCoverURL,
		now.Add(DefaultMediaDownloadTTL),
		s.logger,
	)
}

func computeProgressPercent(status string, pageCount *int32, currentPage int32) int32 {
	if status == "read" {
		return 100
	}
	if pageCount == nil || *pageCount <= 0 || currentPage <= 0 {
		return 0
	}
	if currentPage >= *pageCount {
		return 100
	}
	return int32(math.Round(float64(currentPage) * 100 / float64(*pageCount)))
}

// parseUUIDv7 validates a lowercase RFC 9562 Section 5.7 UUIDv7 string (https://www.rfc-editor.org/rfc/rfc9562#section-5.7).
func parseUUIDv7(field, raw string) (uuid.UUID, error) {
	uid, err := uuid.Parse(raw)
	if err != nil || uid == uuid.Nil() {
		return uuid.Nil(), fmt.Errorf("%w: %s must be a lowercase RFC 9562 UUIDv7", ErrInvalidInput, field)
	}
	if raw != uid.String() || (uid[6]>>4) != 7 || (uid[8]>>6) != 2 {
		return uuid.Nil(), fmt.Errorf("%w: %s must be a lowercase RFC 9562 UUIDv7", ErrInvalidInput, field)
	}
	return uid, nil
}

type timeIDCursor struct {
	ts time.Time
	id string
}

func encodeTimeIDCursor(ts time.Time, id string) string {
	return base64.RawURLEncoding.EncodeToString(fmt.Appendf(nil, "%d:%s", ts.UTC().UnixMicro(), id))
}

func decodeOptionalCursor(encoded *string) (*timeIDCursor, error) {
	if encoded == nil || *encoded == "" {
		return nil, nil
	}
	raw, err := base64.RawURLEncoding.DecodeString(*encoded)
	if err != nil {
		return nil, fmt.Errorf("%w: invalid cursor", ErrInvalidInput)
	}
	microsStr, idStr, ok := strings.Cut(string(raw), ":")
	if !ok {
		return nil, fmt.Errorf("%w: invalid cursor", ErrInvalidInput)
	}
	micros, err := strconv.ParseInt(microsStr, 10, 64)
	if err != nil {
		return nil, fmt.Errorf("%w: invalid cursor", ErrInvalidInput)
	}
	uid, err := parseUUIDv7("cursor", idStr)
	if err != nil {
		return nil, fmt.Errorf("%w: invalid cursor", ErrInvalidInput)
	}
	return &timeIDCursor{
		ts: time.UnixMicro(micros).UTC(),
		id: uid.String(),
	}, nil
}

func validateIdempotencyMeta(idem *IdempotencyMeta) error {
	if idem == nil || idem.Key == "" {
		return nil
	}
	if strings.TrimSpace(idem.Key) != idem.Key {
		return fmt.Errorf("%w: idempotency-key must not have leading or trailing whitespace", ErrInvalidInput)
	}
	n := utf8.RuneCountInString(idem.Key)
	if n < minIdempotencyKeyLen || n > maxIdempotencyKeyLen {
		return fmt.Errorf("%w: idempotency-key must be between %d and %d characters", ErrInvalidInput, minIdempotencyKeyLen, maxIdempotencyKeyLen)
	}
	for _, r := range idem.Key {
		if r < 0x20 || r == 0x7f {
			return fmt.Errorf("%w: idempotency-key contains invalid control characters", ErrInvalidInput)
		}
	}
	return nil
}

func hashProtoRequest(msg proto.Message) ([]byte, error) {
	opts := proto.MarshalOptions{Deterministic: true}
	raw, err := opts.Marshal(msg)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(raw)
	return sum[:], nil
}

func (s *Service) peekIdempotency[T any](
	ctx context.Context,
	userID uuid.UUID,
	idem *IdempotencyMeta,
	now time.Time,
) (*T, bool, error) {
	if idem == nil || idem.Key == "" {
		return nil, false, nil
	}
	var (
		cached *T
		hit    bool
	)
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var lookupErr error
		cached, hit, lookupErr = lookupIdempotencyTx[T](ctx, tx, userID, idem, now, s.envelopeCipher)
		return lookupErr
	})
	if err != nil {
		return nil, false, err
	}
	return cached, hit, nil
}

func (s *Service) runIdempotentTx[T any](
	ctx context.Context,
	userID uuid.UUID,
	idem *IdempotencyMeta,
	now time.Time,
	mutate func(tx pgx.Tx) (*T, error),
) (*T, error) {
	var out *T

	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if idem != nil && idem.Key != "" {
			cached, hit, lookupErr := lookupIdempotencyTx[T](ctx, tx, userID, idem, now, s.envelopeCipher)
			if lookupErr != nil {
				return lookupErr
			}
			if hit {
				out = cached
				return nil
			}
		}

		res, mutErr := mutate(tx)
		if mutErr != nil {
			return mutErr
		}
		out = res

		if idem != nil && idem.Key != "" {
			return saveIdempotencyTx(ctx, tx, userID, idem, res, now.Add(s.idempotencyTTL), s.envelopeCipher)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func (s *Service) runIdempotentVoidTx(
	ctx context.Context,
	userID uuid.UUID,
	idem *IdempotencyMeta,
	now time.Time,
	mutate func(tx pgx.Tx) error,
) error {
	_, err := s.runIdempotentTx(ctx, userID, idem, now, func(tx pgx.Tx) (*struct{}, error) {
		if err := mutate(tx); err != nil {
			return nil, err
		}
		return &struct{}{}, nil
	})
	return err
}

func lookupIdempotencyTx[T any](
	ctx context.Context,
	tx pgx.Tx,
	userID uuid.UUID,
	idem *IdempotencyMeta,
	now time.Time,
	cipher *envelope.Cipher,
) (*T, bool, error) {
	var (
		storedProc    string
		storedHash    []byte
		storedPayload []byte
		expiresAt     time.Time
	)
	err := tx.QueryRow(ctx,
		`SELECT procedure, request_hash, response_payload, expires_at
		 FROM idempotency_keys
		 WHERE idempotency_key = $1`,
		idem.Key,
	).Scan(&storedProc, &storedHash, &storedPayload, &expiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, fmt.Errorf("lookup idempotency key: %w", err)
	}
	if !expiresAt.After(now) {
		return nil, false, nil
	}
	if storedProc != idem.Procedure || !bytes.Equal(storedHash, idem.RequestHash) {
		return nil, false, ErrIdempotencyConflict
	}

	decryptedPayload, err := cipher.DecryptBytesTx(ctx, tx, userID, envelope.FieldAAD(userID, "idempotency_keys", idem.Key, "response_payload"), storedPayload)
	if err != nil {
		return nil, false, fmt.Errorf("decrypt idempotency response: %w", err)
	}

	val := new(T)
	if err := json.Unmarshal(decryptedPayload, val); err != nil {
		return nil, false, fmt.Errorf("decode idempotency response: %w", err)
	}
	return val, true, nil
}

func saveIdempotencyTx[T any](
	ctx context.Context,
	tx pgx.Tx,
	userID uuid.UUID,
	idem *IdempotencyMeta,
	resp *T,
	expiresAt time.Time,
	cipher *envelope.Cipher,
) error {
	payload, err := json.Marshal(resp)
	if err != nil {
		return fmt.Errorf("encode idempotency response: %w", err)
	}
	if cipher != nil {
		key, err := cipher.WriteKeyTx(ctx, tx, userID)
		if err != nil {
			return fmt.Errorf("load user encryption key for idempotency: %w", err)
		}
		payload, err = key.EncryptBytes(envelope.FieldAAD(userID, "idempotency_keys", idem.Key, "response_payload"), payload)
		if err != nil {
			return fmt.Errorf("encrypt idempotency response: %w", err)
		}
	}
	if _, err := tx.Exec(ctx,
		`INSERT INTO idempotency_keys (user_id, idempotency_key, procedure, request_hash, response_payload, expires_at)
		 VALUES ($1, $2, $3, $4, $5, $6)
		 ON CONFLICT (user_id, idempotency_key) DO UPDATE
		 SET procedure = EXCLUDED.procedure,
		     request_hash = EXCLUDED.request_hash,
		     response_payload = EXCLUDED.response_payload,
		     created_at = now(),
		     expires_at = EXCLUDED.expires_at`,
		userID.String(), idem.Key, idem.Procedure, idem.RequestHash, payload, expiresAt,
	); err != nil {
		return fmt.Errorf("save idempotency key: %w", err)
	}
	return nil
}

func (s *Service) saveIdempotencyBestEffort[T any](ctx context.Context, userID uuid.UUID, idem *IdempotencyMeta, resp *T, now time.Time) {
	if idem == nil || idem.Key == "" {
		return
	}
	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		return saveIdempotencyTx(ctx, tx, userID, idem, resp, now.Add(s.idempotencyTTL), s.envelopeCipher)
	})
	if err != nil {
		s.logger.WarnContext(ctx, "failed to save idempotency record", slog.String("error", err.Error()))
	}
}

func isPGCode(err error, code string) bool {
	pgErr, ok := errors.AsType[*pgconn.PgError](err)
	return ok && pgErr.Code == code
}

func requireActiveBookTx(ctx context.Context, tx pgx.Tx, bookID string) error {
	var exists int
	err := tx.QueryRow(ctx, "SELECT 1 FROM user_books WHERE id = $1 AND deleted_at IS NULL", bookID).Scan(&exists)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return fmt.Errorf("check library book exists: %w", err)
	}
	return nil
}
