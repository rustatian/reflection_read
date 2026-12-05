package library

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
	"github.com/rustatian/reflection_read/backend/internal/media"
)

const voiceAudioContentType = "audio/mp4"

// ListBookNotesInput holds query parameters for ListBookNotes.
type ListBookNotesInput struct {
	UserBookID string
	Kind       string
	Cursor     *string
	Limit      int
}

// ListBookNotesOutput holds paginated notes for one book.
type ListBookNotesOutput struct {
	Items      []*Note
	NextCursor *string
}

// CreateTextNoteInput holds parameters for creating a text note.
type CreateTextNoteInput struct {
	ID         string
	UserBookID string
	Content    string
	CreatedAt  *time.Time
}

// InitVoiceNoteInput holds parameters for initializing a voice note and minting its upload URL.
type InitVoiceNoteInput struct {
	ID               string
	UserBookID       string
	AudioDurationSec int32
	AudioSizeBytes   int32
	WaveformPeaks    []float32
	CreatedAt        *time.Time
}

// InitVoiceNoteOutput holds the initialized voice note and its 5-minute V4 Signed PUT URL.
type InitVoiceNoteOutput struct {
	Note   *Note         `json:"note"`
	Upload *SignedUpload `json:"upload"`
}

// AudioURLOutput holds a 15-minute V4 Signed GET URL for playing a voice note.
type AudioURLOutput struct {
	AudioURL  string
	ExpiresAt time.Time
}

// ListBookNotes returns active notes for a book ordered newest-first with opaque keyset pagination.
func (s *Service) ListBookNotes(ctx context.Context, userID uuid.UUID, input *ListBookNotesInput) (*ListBookNotesOutput, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if input == nil {
		return nil, fmt.Errorf("%w: list book notes input is required", ErrInvalidInput)
	}
	bookID, err := parseUUIDv7("user_book_id", input.UserBookID)
	if err != nil {
		return nil, err
	}
	if input.Kind != "" && input.Kind != "text" && input.Kind != "voice" {
		return nil, fmt.Errorf("%w: unsupported note kind", ErrInvalidInput)
	}

	limit := cmp.Or(input.Limit, defaultPageLimit)
	if limit < 1 || limit > maxPageLimit {
		return nil, fmt.Errorf("%w: limit must be between 1 and %d", ErrInvalidInput, maxPageLimit)
	}

	cursor, err := decodeOptionalCursor(input.Cursor)
	if err != nil {
		return nil, err
	}

	var (
		items      []*Note
		nextCursor *string
	)
	err = db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if err := requireActiveBookTx(ctx, tx, bookID.String()); err != nil {
			return err
		}

		args := []any{bookID.String()}
		where := []string{"user_book_id = $1", "deleted_at IS NULL"}
		if input.Kind != "" {
			args = append(args, input.Kind)
			where = append(where, fmt.Sprintf("kind = $%d", len(args)))
		}
		if cursor != nil {
			args = append(args, cursor.ts, cursor.id)
			where = append(where, fmt.Sprintf("(created_at < $%d OR (created_at = $%d AND id < $%d::uuid))", len(args)-1, len(args)-1, len(args)))
		}
		args = append(args, limit+1)

		query := fmt.Sprintf(
			`SELECT id::text, user_book_id::text, kind, content, audio_gcs_key,
			        waveform_peaks, audio_duration_sec, audio_size_bytes,
			        transcription_status, transcription_error,
			        created_at, updated_at, deleted_at, sync_seq
			 FROM notes
			 WHERE %s
			 ORDER BY created_at DESC, id DESC
			 LIMIT $%d`,
			strings.Join(where, " AND "),
			len(args),
		)

		rows, err := tx.Query(ctx, query, args...)
		if err != nil {
			return fmt.Errorf("list book notes: %w", err)
		}
		defer rows.Close()

		loaded, err := scanNotes(rows)
		rows.Close()
		if err != nil {
			return err
		}
		if len(loaded) > limit {
			loaded = loaded[:limit]
			last := loaded[len(loaded)-1]
			nextCursor = new(encodeTimeIDCursor(last.CreatedAt, last.ID))
		}
		if err := decryptNotesTx(ctx, tx, userID, s.envelopeCipher, loaded); err != nil {
			return err
		}
		items = loaded
		return nil
	})
	if err != nil {
		return nil, err
	}

	return &ListBookNotesOutput{
		Items:      items,
		NextCursor: nextCursor,
	}, nil
}

// CreateTextNote inserts a text note with a client UUIDv7 ID and honors idempotency-key.
func (s *Service) CreateTextNote(ctx context.Context, userID uuid.UUID, input *CreateTextNoteInput, idem *IdempotencyMeta) (*Note, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}
	if input == nil {
		return nil, fmt.Errorf("%w: text note input is required", ErrInvalidInput)
	}

	noteID, err := parseUUIDv7("id", input.ID)
	if err != nil {
		return nil, err
	}
	bookID, err := parseUUIDv7("user_book_id", input.UserBookID)
	if err != nil {
		return nil, err
	}
	if err := validateNoteContent(input.Content); err != nil {
		return nil, err
	}

	now := s.now().UTC()
	createdAt := now
	if input.CreatedAt != nil {
		createdAt = input.CreatedAt.UTC()
	}

	note, err := s.runIdempotentTx(ctx, userID, idem, now, func(tx pgx.Tx) (*Note, error) {
		if err := requireActiveBookTx(ctx, tx, bookID.String()); err != nil {
			return nil, err
		}

		storedContent := input.Content
		if s.envelopeCipher != nil {
			key, keyErr := s.envelopeCipher.WriteKeyTx(ctx, tx, userID)
			if keyErr != nil {
				return nil, fmt.Errorf("load user encryption key for note: %w", keyErr)
			}
			storedContent, keyErr = key.EncryptString(envelope.FieldAAD(userID, "notes", noteID.String(), "content"), input.Content)
			if keyErr != nil {
				return nil, fmt.Errorf("encrypt note content: %w", keyErr)
			}
		}

		row := tx.QueryRow(ctx,
			`INSERT INTO notes (id, user_id, user_book_id, kind, content, created_at)
			 VALUES ($1, $2, $3, 'text', $4, $5)
			 RETURNING id::text, user_book_id::text, kind, content, audio_gcs_key,
			           waveform_peaks, audio_duration_sec, audio_size_bytes,
			           transcription_status, transcription_error,
			           created_at, updated_at, deleted_at, sync_seq`,
			noteID.String(), userID.String(), bookID.String(), storedContent, createdAt,
		)
		n, err := scanNoteRow(row)
		if err != nil {
			if isPGCode(err, pgUniqueViolationCode) {
				return nil, ErrAlreadyExists
			}
			return nil, fmt.Errorf("insert text note: %w", err)
		}
		n.Content = input.Content
		return n, nil
	})
	if err != nil {
		return nil, err
	}
	return note, nil
}

// InitVoiceNote creates a pending_upload voice note with normalized waveform peaks and mints a 5-minute V4 Signed PUT URL locked to audio/mp4.
func (s *Service) InitVoiceNote(ctx context.Context, userID uuid.UUID, input *InitVoiceNoteInput, idem *IdempotencyMeta) (*InitVoiceNoteOutput, error) {
	if s.pool == nil || s.media == nil {
		return nil, errors.New("voice note upload storage is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}
	if input == nil {
		return nil, fmt.Errorf("%w: voice note input is required", ErrInvalidInput)
	}

	noteID, err := parseUUIDv7("id", input.ID)
	if err != nil {
		return nil, err
	}
	bookID, err := parseUUIDv7("user_book_id", input.UserBookID)
	if err != nil {
		return nil, err
	}
	if input.AudioDurationSec < 1 || input.AudioDurationSec > maxVoiceDurationSec {
		return nil, fmt.Errorf("%w: audio_duration_sec must be between 1 and %d", ErrInvalidInput, maxVoiceDurationSec)
	}
	if input.AudioSizeBytes < 1 || int64(input.AudioSizeBytes) > MaxVoiceSizeBytes {
		return nil, fmt.Errorf("%w: audio_size_bytes must be between 1 and %d", ErrInvalidInput, MaxVoiceSizeBytes)
	}
	if err := validateWaveformPeaks(input.WaveformPeaks); err != nil {
		return nil, err
	}

	now := s.now().UTC()
	cached, hit, err := s.peekIdempotency[InitVoiceNoteOutput](ctx, userID, idem, now)
	if err != nil {
		return nil, err
	}
	if hit {
		return s.refreshVoiceUploadURL(ctx, cached, now)
	}

	if err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		return requireActiveBookTx(ctx, tx, bookID.String())
	}); err != nil {
		return nil, err
	}

	objectKey := fmt.Sprintf("users/%s/audio/%s.m4a", userID.String(), noteID.String())
	expiresAt := now.Add(DefaultVoiceUploadTTL)

	// Mint the signed URL outside the DB transaction so IAM signing never holds tenant write locks.
	uploadURL, headers, err := s.media.SignPutURL(ctx, objectKey, voiceAudioContentType, MaxVoiceSizeBytes, expiresAt)
	if err != nil {
		return nil, fmt.Errorf("sign voice note upload url: %w", err)
	}

	createdAt := now
	if input.CreatedAt != nil {
		createdAt = input.CreatedAt.UTC()
	}

	signedUpload := &SignedUpload{
		ObjectKey:     objectKey,
		UploadURL:     uploadURL,
		UploadHeaders: headers,
		ExpiresAt:     expiresAt,
		MaxBytes:      MaxVoiceSizeBytes,
	}

	out, err := s.runIdempotentTx(ctx, userID, idem, now, func(tx pgx.Tx) (*InitVoiceNoteOutput, error) {
		if err := requireActiveBookTx(ctx, tx, bookID.String()); err != nil {
			return nil, err
		}

		row := tx.QueryRow(ctx,
			`INSERT INTO notes (
			     id, user_id, user_book_id, kind, content,
			     audio_gcs_key, audio_duration_sec, audio_size_bytes,
			     waveform_peaks, transcription_status, created_at
			 ) VALUES ($1, $2, $3, 'voice', '', $4, $5, $6, $7, 'pending_upload', $8)
			 RETURNING id::text, user_book_id::text, kind, content, audio_gcs_key,
			           waveform_peaks, audio_duration_sec, audio_size_bytes,
			           transcription_status, transcription_error,
			           created_at, updated_at, deleted_at, sync_seq`,
			noteID.String(),
			userID.String(),
			bookID.String(),
			objectKey,
			input.AudioDurationSec,
			input.AudioSizeBytes,
			input.WaveformPeaks,
			createdAt,
		)
		note, err := scanNoteRow(row)
		if err != nil {
			if isPGCode(err, pgUniqueViolationCode) {
				return nil, ErrAlreadyExists
			}
			return nil, fmt.Errorf("insert voice note: %w", err)
		}

		return &InitVoiceNoteOutput{
			Note:   note,
			Upload: signedUpload,
		}, nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

const voiceUploadResignLeeway = 30 * time.Second

func (s *Service) refreshVoiceUploadURL(ctx context.Context, cached *InitVoiceNoteOutput, now time.Time) (*InitVoiceNoteOutput, error) {
	if cached == nil || cached.Upload == nil || cached.Upload.ExpiresAt.After(now.Add(voiceUploadResignLeeway)) {
		return cached, nil
	}

	expiresAt := now.Add(DefaultVoiceUploadTTL)
	uploadURL, headers, err := s.media.SignPutURL(ctx, cached.Upload.ObjectKey, voiceAudioContentType, MaxVoiceSizeBytes, expiresAt)
	if err != nil {
		return nil, fmt.Errorf("resign voice note upload url: %w", err)
	}

	refreshed := *cached
	upload := *cached.Upload
	upload.UploadURL = uploadURL
	upload.UploadHeaders = headers
	upload.ExpiresAt = expiresAt
	refreshed.Upload = &upload
	return &refreshed, nil
}

// UpdateNote updates the content of an active text or voice note and advances sync_seq.
func (s *Service) UpdateNote(ctx context.Context, userID uuid.UUID, rawNoteID, content string, idem *IdempotencyMeta) (*Note, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}
	noteID, err := parseUUIDv7("id", rawNoteID)
	if err != nil {
		return nil, err
	}
	if err := validateNoteContent(content); err != nil {
		return nil, err
	}

	now := s.now().UTC()
	note, err := s.runIdempotentTx(ctx, userID, idem, now, func(tx pgx.Tx) (*Note, error) {
		storedContent := content
		if s.envelopeCipher != nil {
			key, keyErr := s.envelopeCipher.WriteKeyTx(ctx, tx, userID)
			if keyErr != nil {
				return nil, fmt.Errorf("load user encryption key for note update: %w", keyErr)
			}
			storedContent, keyErr = key.EncryptString(envelope.FieldAAD(userID, "notes", noteID.String(), "content"), content)
			if keyErr != nil {
				return nil, fmt.Errorf("encrypt note content: %w", keyErr)
			}
		}

		row := tx.QueryRow(ctx,
			`UPDATE notes
			 SET content = $2,
			     transcription_status = CASE WHEN kind = 'voice' THEN 'ready' ELSE transcription_status END,
			     transcription_error = CASE WHEN kind = 'voice' THEN NULL ELSE transcription_error END
			 WHERE id = $1 AND deleted_at IS NULL
			 RETURNING id::text, user_book_id::text, kind, content, audio_gcs_key,
			           waveform_peaks, audio_duration_sec, audio_size_bytes,
			           transcription_status, transcription_error,
			           created_at, updated_at, deleted_at, sync_seq`,
			noteID.String(), storedContent,
		)
		n, err := scanNoteRow(row)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, ErrNotFound
		}
		if err != nil {
			return nil, fmt.Errorf("update note: %w", err)
		}
		n.Content = content
		return n, nil
	})
	if err != nil {
		return nil, err
	}
	return note, nil
}

// DeleteNote soft-deletes an active note and advances sync_seq.
func (s *Service) DeleteNote(ctx context.Context, userID uuid.UUID, rawNoteID string, idem *IdempotencyMeta) error {
	if s.pool == nil {
		return errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return err
	}
	noteID, err := parseUUIDv7("id", rawNoteID)
	if err != nil {
		return err
	}

	now := s.now().UTC()
	return s.runIdempotentVoidTx(ctx, userID, idem, now, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx,
			`UPDATE notes
			 SET deleted_at = $2
			 WHERE id = $1 AND deleted_at IS NULL`,
			noteID.String(), now,
		)
		if err != nil {
			return fmt.Errorf("soft-delete note: %w", err)
		}
		if tag.RowsAffected() == 0 {
			return ErrNotFound
		}
		return nil
	})
}

// GetNoteAudioURL mints a 15-minute V4 Signed GET URL for an active voice note.
func (s *Service) GetNoteAudioURL(ctx context.Context, userID uuid.UUID, rawNoteID string) (*AudioURLOutput, error) {
	if s.pool == nil || s.media == nil {
		return nil, errors.New("voice note audio playback storage is not configured")
	}
	noteID, err := parseUUIDv7("note_id", rawNoteID)
	if err != nil {
		return nil, err
	}

	var audioKey string
	err = db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var (
			kind string
			key  *string
		)
		rowErr := tx.QueryRow(ctx,
			`SELECT kind, audio_gcs_key
			 FROM notes
			 WHERE id = $1 AND deleted_at IS NULL`,
			noteID.String(),
		).Scan(&kind, &key)
		if errors.Is(rowErr, pgx.ErrNoRows) {
			return ErrNotFound
		}
		if rowErr != nil {
			return fmt.Errorf("load note audio key: %w", rowErr)
		}
		if kind != "voice" || key == nil || *key == "" {
			return ErrNotFound
		}
		audioKey = *key
		return nil
	})
	if err != nil {
		return nil, err
	}

	expiresAt := s.now().UTC().Add(DefaultMediaDownloadTTL)
	signedURL, err := s.media.SignGetURL(ctx, audioKey, expiresAt)
	if err != nil {
		return nil, fmt.Errorf("sign note audio url: %w", err)
	}

	return &AudioURLOutput{
		AudioURL:  signedURL,
		ExpiresAt: expiresAt,
	}, nil
}

type transcribePreflight struct {
	audioKey string
	existing *Note
}

type markProcessingResult struct {
	note       *Note
	shouldSend bool
	prevStatus *string
	prevErr    *string
}

// EnqueueNoteTranscription verifies the uploaded GCS object size (<= 2 MiB), enforces the monthly
// voice-minute quota, marks transcription_status as processing, and enqueues a Cloud Tasks job.
func (s *Service) EnqueueNoteTranscription(ctx context.Context, userID uuid.UUID, rawNoteID string, idem *IdempotencyMeta) (*Note, error) {
	if s.pool == nil || s.audioObjects == nil || s.transcribeEnqueuer == nil {
		return nil, errors.New("voice transcription dependencies are not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}
	noteID, err := parseUUIDv7("note_id", rawNoteID)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	cached, hit, err := s.peekIdempotency[Note](ctx, userID, idem, now)
	if err != nil {
		return nil, err
	}
	if hit {
		return cached, nil
	}

	preflight, err := s.preflightTranscribeNote(ctx, userID, noteID, idem, now)
	if err != nil {
		return nil, err
	}
	if preflight.existing != nil {
		return preflight.existing, nil
	}

	realSize, err := s.verifyUploadedVoiceSize(ctx, preflight.audioKey)
	if err != nil {
		return nil, err
	}

	marked, err := s.markNoteProcessingTx(ctx, userID, noteID, realSize, idem, now)
	if err != nil {
		return nil, err
	}
	if !marked.shouldSend {
		return marked.note, nil
	}

	taskKey := fmt.Sprintf("transcribe:%s:%d", noteID.String(), marked.note.SyncSeq)
	if err := s.transcribeEnqueuer.EnqueueTranscribe(ctx, userID, noteID, taskKey); err != nil {
		s.revertProcessingStatusBestEffort(ctx, userID, noteID, marked.note.SyncSeq, marked.prevStatus, marked.prevErr)
		return nil, fmt.Errorf("enqueue transcription task: %w", err)
	}

	s.saveIdempotencyBestEffort(ctx, userID, idem, marked.note, now)
	return marked.note, nil
}

func (s *Service) preflightTranscribeNote(
	ctx context.Context,
	userID, noteID uuid.UUID,
	idem *IdempotencyMeta,
	now time.Time,
) (transcribePreflight, error) {
	var out transcribePreflight
	err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		n, loadErr := loadActiveNoteTx(ctx, tx, userID, noteID.String(), s.envelopeCipher)
		if loadErr != nil {
			return loadErr
		}
		if n.Kind != "voice" || n.AudioGCSKey == nil || *n.AudioGCSKey == "" {
			return fmt.Errorf("%w: only voice notes can be transcribed", ErrInvalidInput)
		}
		if n.TranscriptionStatus != nil && (*n.TranscriptionStatus == "ready" || *n.TranscriptionStatus == "processing") {
			out.existing = n
			return nil
		}
		out.audioKey = *n.AudioGCSKey
		return nil
	})
	if err != nil {
		return transcribePreflight{}, err
	}
	if out.existing != nil && out.existing.TranscriptionStatus != nil && *out.existing.TranscriptionStatus == "ready" {
		s.saveIdempotencyBestEffort(ctx, userID, idem, out.existing, now)
	}
	return out, nil
}

func (s *Service) verifyUploadedVoiceSize(ctx context.Context, audioKey string) (int64, error) {
	realSize, err := s.audioObjects.ObjectSize(ctx, audioKey)
	if errors.Is(err, media.ErrObjectNotFound) {
		return 0, fmt.Errorf("%w: voice audio object is not uploaded yet", ErrInvalidInput)
	}
	if err != nil {
		return 0, fmt.Errorf("verify uploaded voice object: %w", err)
	}
	if realSize < 1 || realSize > MaxVoiceSizeBytes {
		return 0, fmt.Errorf("%w: uploaded audio size must be between 1 and %d bytes", ErrInvalidInput, MaxVoiceSizeBytes)
	}
	return realSize, nil
}

func (s *Service) markNoteProcessingTx(
	ctx context.Context,
	userID, noteID uuid.UUID,
	realSize int64,
	idem *IdempotencyMeta,
	now time.Time,
) (markProcessingResult, error) {
	var out markProcessingResult
	err := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if idem != nil && idem.Key != "" {
			stored, found, lookupErr := lookupIdempotencyTx[Note](ctx, tx, userID, idem, now, s.envelopeCipher)
			if lookupErr != nil {
				return lookupErr
			}
			if found {
				out.note = stored
				return nil
			}
		}

		current, loadErr := loadActiveNoteTx(ctx, tx, userID, noteID.String(), s.envelopeCipher)
		if loadErr != nil {
			return loadErr
		}
		if current.Kind != "voice" || current.AudioGCSKey == nil || *current.AudioGCSKey == "" {
			return fmt.Errorf("%w: only voice notes can be transcribed", ErrInvalidInput)
		}
		if current.TranscriptionStatus != nil && (*current.TranscriptionStatus == "ready" || *current.TranscriptionStatus == "processing") {
			out.note = current
			if *current.TranscriptionStatus == "ready" && idem != nil && idem.Key != "" {
				return saveIdempotencyTx(ctx, tx, userID, idem, current, now.Add(s.idempotencyTTL), s.envelopeCipher)
			}
			return nil
		}

		var durationSec int32
		if current.AudioDurationSec != nil && *current.AudioDurationSec > 0 {
			durationSec = *current.AudioDurationSec
		}
		if err := s.checkMonthlyVoiceQuotaTx(ctx, tx, userID, noteID.String(), durationSec, now); err != nil {
			return err
		}
		if err := db.CheckDailyAICostLimit(ctx, tx, now, s.dailyCostLimitMicros); err != nil {
			return err
		}

		out.prevStatus = current.TranscriptionStatus
		out.prevErr = current.TranscriptionError

		row := tx.QueryRow(ctx,
			`UPDATE notes
			 SET transcription_status = 'processing',
			     transcription_error = NULL,
			     audio_size_bytes = $2
			 WHERE id = $1 AND deleted_at IS NULL
			 RETURNING id::text, user_book_id::text, kind, content, audio_gcs_key,
			           waveform_peaks, audio_duration_sec, audio_size_bytes,
			           transcription_status, transcription_error,
			           created_at, updated_at, deleted_at, sync_seq`,
			noteID.String(), int32(realSize),
		)
		scanned, scanErr := scanNoteRow(row)
		if errors.Is(scanErr, pgx.ErrNoRows) {
			return ErrNotFound
		}
		if scanErr != nil {
			return fmt.Errorf("mark voice note processing: %w", scanErr)
		}
		if err := decryptNoteTx(ctx, tx, userID, s.envelopeCipher, scanned); err != nil {
			return err
		}
		out.note = scanned
		out.shouldSend = true
		return nil
	})
	if err != nil {
		return markProcessingResult{}, err
	}
	return out, nil
}

func (s *Service) checkMonthlyVoiceQuotaTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, noteID string, requestedSec int32, now time.Time) error {
	var (
		tier      string
		status    string
		expiresAt *time.Time
	)
	err := tx.QueryRow(ctx, "SELECT tier, status, expires_at FROM entitlements WHERE user_id = $1", userID.String()).Scan(&tier, &status, &expiresAt)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return fmt.Errorf("load entitlement for voice quota: %w", err)
	}

	limitMinutes := s.freeVoiceMinutesLimit
	if auth.HasActiveProEntitlement(tier, status, expiresAt, now) {
		limitMinutes = s.proVoiceMinutesLimit
	}

	monthStart := time.Date(now.Year(), now.Month(), 1, 0, 0, 0, 0, time.UTC)
	periodResetsAt := monthStart.AddDate(0, 1, 0)

	var usedSec int64
	if err := tx.QueryRow(ctx,
		`SELECT COALESCE(SUM(audio_seconds), 0)
		 FROM usage_ledger
		 WHERE user_id = $1 AND operation = 'transcribe' AND created_at >= $2 AND created_at < $3`,
		userID.String(), monthStart, periodResetsAt,
	).Scan(&usedSec); err != nil {
		return fmt.Errorf("load monthly voice usage: %w", err)
	}

	// Count in-flight processing notes alongside usage_ledger so concurrent enqueues cannot bypass monthly caps.
	var inFlightSec int64
	if err := tx.QueryRow(ctx,
		`SELECT COALESCE(SUM(audio_duration_sec), 0)
		 FROM notes
		 WHERE kind = 'voice' AND deleted_at IS NULL AND transcription_status = 'processing' AND id <> $1`,
		noteID,
	).Scan(&inFlightSec); err != nil {
		return fmt.Errorf("load in-flight voice usage: %w", err)
	}

	if usedSec+inFlightSec+int64(requestedSec) > int64(limitMinutes)*60 {
		return fmt.Errorf("%w: monthly voice transcription limit reached", ErrQuotaExceeded)
	}
	return nil
}

func (s *Service) revertProcessingStatusBestEffort(
	ctx context.Context,
	userID, noteID uuid.UUID,
	expectedSyncSeq int64,
	prevStatus, prevErr *string,
) {
	revertCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()

	err := db.WithTenantWriteTx(revertCtx, s.pool, userID, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(revertCtx,
			`UPDATE notes
			 SET transcription_status = $2,
			     transcription_error = $3
			 WHERE id = $1 AND sync_seq = $4 AND transcription_status = 'processing'`,
			noteID.String(), prevStatus, prevErr, expectedSyncSeq,
		)
		return execErr
	})
	if err != nil {
		s.logger.WarnContext(ctx, "failed to revert voice note processing status after enqueue error",
			slog.String("note_id", noteID.String()),
			slog.String("error", err.Error()),
		)
	}
}

func loadActiveNoteTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, noteID string, cipher *envelope.Cipher) (*Note, error) {
	row := tx.QueryRow(ctx,
		`SELECT id::text, user_book_id::text, kind, content, audio_gcs_key,
		        waveform_peaks, audio_duration_sec, audio_size_bytes,
		        transcription_status, transcription_error,
		        created_at, updated_at, deleted_at, sync_seq
		 FROM notes
		 WHERE id = $1 AND deleted_at IS NULL`,
		noteID,
	)
	n, err := scanNoteRow(row)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("load active note: %w", err)
	}
	if err := decryptNoteTx(ctx, tx, userID, cipher, n); err != nil {
		return nil, err
	}
	return n, nil
}

// LoadNotesByIDsTx loads tenant notes (including tombstones) in the exact order of ids.
func LoadNotesByIDsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, ids []string, cipher *envelope.Cipher) ([]*Note, error) {
	if len(ids) == 0 {
		return nil, nil
	}

	rows, err := tx.Query(ctx,
		`SELECT id::text, user_book_id::text, kind, content, audio_gcs_key,
		        waveform_peaks, audio_duration_sec, audio_size_bytes,
		        transcription_status, transcription_error,
		        created_at, updated_at, deleted_at, sync_seq
		 FROM notes
		 WHERE id = ANY($1::uuid[])`,
		ids,
	)
	if err != nil {
		return nil, fmt.Errorf("load notes: %w", err)
	}
	defer rows.Close()

	loaded, err := scanNotes(rows)
	rows.Close()
	if err != nil {
		return nil, err
	}
	if err := decryptNotesTx(ctx, tx, userID, cipher, loaded); err != nil {
		return nil, err
	}

	byID := make(map[string]*Note, len(loaded))
	for _, n := range loaded {
		byID[n.ID] = n
	}
	ordered := make([]*Note, 0, len(byID))
	for _, id := range ids {
		if n, ok := byID[id]; ok {
			ordered = append(ordered, n)
		}
	}
	return ordered, nil
}

func decryptNoteTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, cipher *envelope.Cipher, n *Note) error {
	if n == nil || n.Content == "" {
		return nil
	}
	plain, err := cipher.DecryptStringTx(ctx, tx, userID, envelope.FieldAAD(userID, "notes", n.ID, "content"), n.Content)
	if err != nil {
		return fmt.Errorf("decrypt note content: %w", err)
	}
	n.Content = plain
	return nil
}

func decryptNotesTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, cipher *envelope.Cipher, notes []*Note) error {
	for _, n := range notes {
		if err := decryptNoteTx(ctx, tx, userID, cipher, n); err != nil {
			return err
		}
	}
	return nil
}

func scanNotes(rows pgx.Rows) ([]*Note, error) {
	var out []*Note
	for rows.Next() {
		n, err := scanNoteRow(rows)
		if err != nil {
			return nil, fmt.Errorf("scan note: %w", err)
		}
		out = append(out, n)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate notes: %w", err)
	}
	return out, nil
}

func scanNoteRow(row pgx.Row) (*Note, error) {
	n := new(Note)
	if err := row.Scan(
		&n.ID,
		&n.UserBookID,
		&n.Kind,
		&n.Content,
		&n.AudioGCSKey,
		&n.WaveformPeaks,
		&n.AudioDurationSec,
		&n.AudioSizeBytes,
		&n.TranscriptionStatus,
		&n.TranscriptionError,
		&n.CreatedAt,
		&n.UpdatedAt,
		&n.DeletedAt,
		&n.SyncSeq,
	); err != nil {
		return nil, err
	}
	return n, nil
}

func validateNoteContent(content string) error {
	if strings.TrimSpace(content) == "" {
		return fmt.Errorf("%w: content must not be empty", ErrInvalidInput)
	}
	if utf8.RuneCountInString(content) > maxNoteContentLength {
		return fmt.Errorf("%w: content must be at most %d characters", ErrInvalidInput, maxNoteContentLength)
	}
	return nil
}

func validateWaveformPeaks(peaks []float32) error {
	if len(peaks) < 1 || len(peaks) > maxWaveformPeaks {
		return fmt.Errorf("%w: waveform_peaks must contain between 1 and %d values", ErrInvalidInput, maxWaveformPeaks)
	}
	for _, v := range peaks {
		f := float64(v)
		if math.IsNaN(f) || math.IsInf(f, 0) || f < 0 || f > 1 {
			return fmt.Errorf("%w: each waveform peak must be between 0 and 1", ErrInvalidInput)
		}
	}
	return nil
}
