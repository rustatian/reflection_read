// Package deltas implements the zero-knowledge E2EE SyncService for opaque ciphertext records and encrypted blobs.
package deltas

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/media"
)

const (
	// DefaultPullLimit is the default page size for PullRecords.
	DefaultPullLimit = 100
	// MaxPullLimit is the maximum page size for PullRecords.
	MaxPullLimit = 200
	// MaxPushBatchSize is the maximum number of records accepted in one PushRecords call.
	MaxPushBatchSize = 100

	// MinRecordCiphertextBytes matches VaultCrypto.encryptRecord overhead (1B version + 32B salt + 12B nonce + 16B tag).
	MinRecordCiphertextBytes = 61
	// MaxRecordCiphertextBytes is the maximum ciphertext payload size per record (256 KiB).
	MaxRecordCiphertextBytes = 256 * 1024

	// MinBlobSizeBytes matches the 41-byte RRE1 streaming blob header.
	MinBlobSizeBytes int64 = 41
	// MaxBlobSizeBytes is the maximum encrypted blob size (10 MiB).
	MaxBlobSizeBytes int64 = 10 * 1024 * 1024
	// DefaultBlobQuotaBytes is the per-user encrypted blob storage quota (5 GiB).
	DefaultBlobQuotaBytes int64 = 5 * 1024 * 1024 * 1024

	// DefaultBlobUploadTTL is the lifetime of V4 Signed PUT URLs for .enc blobs.
	DefaultBlobUploadTTL = 5 * time.Minute
	// DefaultBlobDownloadTTL is the lifetime of V4 Signed GET URLs for .enc blobs.
	DefaultBlobDownloadTTL = 15 * time.Minute

	stalePendingBlobTTL = 24 * time.Hour
	blobContentType     = "application/octet-stream"
)

var (
	// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
	ErrInvalidInput = errors.New("invalid input")
	// ErrBlobNotFound marks a missing encrypted blob row or GCS object mapped to CodeNotFound.
	ErrBlobNotFound = errors.New("encrypted blob not found")
	// ErrBlobQuotaExceeded marks a per-user encrypted blob storage quota overflow mapped to CodeResourceExhausted.
	ErrBlobQuotaExceeded = errors.New("encrypted blob storage quota exceeded")
)

// MediaStore handles V4 signed URLs, object size verification, and object deletion for opaque .enc blobs.
type MediaStore interface {
	SignPutURL(ctx context.Context, objectKey, contentType string, maxBytes int64, expiresAt time.Time) (string, map[string]string, error)
	SignGetURL(ctx context.Context, objectKey string, expiresAt time.Time) (string, error)
	ObjectSize(ctx context.Context, objectKey string) (int64, error)
	DeleteObject(ctx context.Context, objectKey string) error
}

// EncryptedRecord is one opaque client-encrypted row in encrypted_records.
type EncryptedRecord struct {
	RecordID   string
	Version    uint64
	Ciphertext []byte
	UpdatedAt  time.Time
	DeletedAt  *time.Time
	SyncSeq    int64
}

// PushRecordItem is one client mutation submitted to PushRecords.
type PushRecordItem struct {
	RecordID        string
	ExpectedVersion uint64
	Version         uint64
	Ciphertext      []byte
	Deleted         bool
}

// RecordConflict reports an optimistic-concurrency mismatch with the authoritative server record.
type RecordConflict struct {
	RecordID     string
	ServerRecord EncryptedRecord
}

// PushRecordsResult holds committed records and optimistic-concurrency conflicts from PushRecords.
type PushRecordsResult struct {
	NextCursor int64
	Committed  []EncryptedRecord
	Conflicts  []RecordConflict
	ServerTime time.Time
}

// PullRecordsResult holds one cursor page of opaque encrypted records plus account metadata.
type PullRecordsResult struct {
	NextCursor int64
	HasMore    bool
	ServerTime time.Time
	Records    []EncryptedRecord
	Profile    *auth.MeResponse
}

// SignedUpload holds a short-lived V4 Signed PUT URL and required headers for one encrypted blob.
type SignedUpload struct {
	ObjectKey     string
	UploadURL     string
	UploadHeaders map[string]string
	ExpiresAt     time.Time
	MaxBytes      int64
}

// BlobDownloadURL holds a short-lived V4 Signed GET URL for reading one encrypted blob.
type BlobDownloadURL struct {
	DownloadURL string
	ExpiresAt   time.Time
}

// ServiceConfig wires dependencies for zero-knowledge SyncService.
type ServiceConfig struct {
	Pool           *pgxpool.Pool
	Media          MediaStore
	QuotaLimits    auth.QuotaLimits
	BlobQuotaBytes int64
	Now            func() time.Time
	Logger         *slog.Logger
}

// Service relays client-side encrypted records and opaque GCS blobs with zero plaintext visibility.
type Service struct {
	pool           *pgxpool.Pool
	media          MediaStore
	quotaLimits    auth.QuotaLimits
	blobQuotaBytes int64
	now            func() time.Time
	logger         *slog.Logger
}

// NewService constructs a SyncService with safe defaults.
func NewService(cfg *ServiceConfig) *Service {
	if cfg == nil {
		cfg = &ServiceConfig{}
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	blobQuota := cfg.BlobQuotaBytes
	if blobQuota <= 0 {
		blobQuota = DefaultBlobQuotaBytes
	}

	return &Service{
		pool:           cfg.Pool,
		media:          cfg.Media,
		quotaLimits:    cfg.QuotaLimits.Normalize(),
		blobQuotaBytes: blobQuota,
		now:            nowFn,
		logger:         cmp.Or(cfg.Logger, slog.Default()),
	}
}

// PushRecords applies a batch of opaque encrypted record mutations using optimistic version checks.
func (s *Service) PushRecords(ctx context.Context, userID uuid.UUID, items []PushRecordItem) (*PushRecordsResult, error) {
	if s.pool == nil {
		return nil, errors.New("sync database pool is not configured")
	}
	validated, err := validatePushItems(items)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	out := &PushRecordsResult{
		ServerTime: now,
		Committed:  make([]EncryptedRecord, 0, len(validated)),
		Conflicts:  make([]RecordConflict, 0),
	}

	err = db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var exists int
		if err := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id = $1", userID.String()).Scan(&exists); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return auth.ErrUserNotFound
			}
			return fmt.Errorf("verify sync user exists: %w", err)
		}
		isPro, err := auth.HasActiveProTx(ctx, tx, userID, now)
		if err != nil {
			return err
		}
		if !isPro {
			return auth.ErrProRequired
		}

		for i := range validated {
			item := &validated[i]
			existing, found, loadErr := loadRecordForUpdateTx(ctx, tx, userID, item.RecordID)
			if loadErr != nil {
				return loadErr
			}

			if !found {
				if item.ExpectedVersion != 0 {
					return fmt.Errorf("%w: record %s does not exist for expected_version %d", ErrInvalidInput, item.RecordID, item.ExpectedVersion)
				}
				var deletedAt *time.Time
				if item.Deleted {
					deletedAt = new(now)
				}
				committed, insErr := scanEncryptedRecord(tx.QueryRow(ctx,
					`INSERT INTO encrypted_records (user_id, record_id, version, ciphertext, deleted_at, created_at)
					 VALUES ($1, $2, $3, $4, $5, $6)
					 RETURNING record_id::text, version, ciphertext, updated_at, deleted_at, sync_seq`,
					userID.String(), item.RecordID, int64(item.Version), item.Ciphertext, deletedAt, now,
				))
				if insErr != nil {
					return fmt.Errorf("insert encrypted record: %w", insErr)
				}
				out.Committed = append(out.Committed, committed)
				out.NextCursor = max(out.NextCursor, committed.SyncSeq)
				continue
			}

			if existing.Version != item.ExpectedVersion {
				out.Conflicts = append(out.Conflicts, RecordConflict{
					RecordID:     existing.RecordID,
					ServerRecord: existing,
				})
				out.NextCursor = max(out.NextCursor, existing.SyncSeq)
				continue
			}

			var deletedAt *time.Time
			if item.Deleted {
				deletedAt = new(now)
			}
			committed, updErr := scanEncryptedRecord(tx.QueryRow(ctx,
				`UPDATE encrypted_records
				 SET version = $3, ciphertext = $4, deleted_at = $5
				 WHERE user_id = $1 AND record_id = $2
				 RETURNING record_id::text, version, ciphertext, updated_at, deleted_at, sync_seq`,
				userID.String(), item.RecordID, int64(item.Version), item.Ciphertext, deletedAt,
			))
			if updErr != nil {
				return fmt.Errorf("update encrypted record: %w", updErr)
			}
			out.Committed = append(out.Committed, committed)
			out.NextCursor = max(out.NextCursor, committed.SyncSeq)
		}

		if len(out.Committed) == 0 {
			if err := tx.QueryRow(ctx,
				"SELECT COALESCE(MAX(sync_seq), 0) FROM encrypted_records WHERE user_id = $1",
				userID.String(),
			).Scan(&out.NextCursor); err != nil {
				return fmt.Errorf("load max sync_seq: %w", err)
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// PullRecords returns up to limit encrypted records with sync_seq strictly greater than cursor
// inside a single REPEATABLE READ snapshot transaction alongside current account metadata.
func (s *Service) PullRecords(ctx context.Context, userID uuid.UUID, cursor int64, limit int) (*PullRecordsResult, error) {
	if s.pool == nil {
		return nil, errors.New("sync database pool is not configured")
	}
	if cursor < 0 {
		return nil, fmt.Errorf("%w: cursor must be non-negative", ErrInvalidInput)
	}
	if limit < 0 || limit > MaxPullLimit {
		return nil, fmt.Errorf("%w: limit must be between 1 and %d", ErrInvalidInput, MaxPullLimit)
	}
	if limit == 0 {
		limit = DefaultPullLimit
	}

	now := s.now().UTC()
	out := &PullRecordsResult{
		NextCursor: cursor,
		ServerTime: now,
		Records:    make([]EncryptedRecord, 0),
	}

	err := db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		profile, err := auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits)
		if err != nil {
			return err
		}
		out.Profile = profile

		rows, err := tx.Query(ctx,
			`SELECT record_id::text, version, ciphertext, updated_at, deleted_at, sync_seq
			 FROM encrypted_records
			 WHERE user_id = $1 AND sync_seq > $2
			 ORDER BY sync_seq ASC
			 LIMIT $3`,
			userID.String(), cursor, limit+1,
		)
		if err != nil {
			return fmt.Errorf("query encrypted records: %w", err)
		}
		defer rows.Close()

		for rows.Next() {
			rec, scanErr := scanEncryptedRecord(rows)
			if scanErr != nil {
				return fmt.Errorf("scan encrypted record: %w", scanErr)
			}
			out.Records = append(out.Records, rec)
		}
		if err := rows.Err(); err != nil {
			return fmt.Errorf("iterate encrypted records: %w", err)
		}

		if len(out.Records) > limit {
			out.HasMore = true
			out.Records = out.Records[:limit]
		}
		if n := len(out.Records); n > 0 {
			out.NextCursor = out.Records[n-1].SyncSeq
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// InitBlobUpload validates encrypted blob size and quota, registers the pending blob row,
// and mints a 5-minute V4 Signed PUT URL locked to application/octet-stream and sizeBytes.
func (s *Service) InitBlobUpload(ctx context.Context, userID uuid.UUID, rawBlobID string, sizeBytes int64) (*SignedUpload, error) {
	if s.pool == nil || s.media == nil {
		return nil, errors.New("blob storage dependencies are not configured")
	}

	blobID, err := parseNonNilUUID("blob_id", rawBlobID)
	if err != nil {
		return nil, err
	}
	if sizeBytes < MinBlobSizeBytes || sizeBytes > MaxBlobSizeBytes {
		return nil, fmt.Errorf("%w: size_bytes must be between %d and %d", ErrInvalidInput, MinBlobSizeBytes, MaxBlobSizeBytes)
	}

	now := s.now().UTC()
	objectKey := fmt.Sprintf("users/%s/blobs/%s.enc", userID.String(), blobID.String())

	type pendingBlobRef struct {
		blobID    uuid.UUID
		objectKey string
	}

	var stalePending []pendingBlobRef
	registerPending := func() error {
		return db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
			var exists int
			if err := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id = $1", userID.String()).Scan(&exists); err != nil {
				if errors.Is(err, pgx.ErrNoRows) {
					return auth.ErrUserNotFound
				}
				return fmt.Errorf("verify blob upload user exists: %w", err)
			}
			isPro, err := auth.HasActiveProTx(ctx, tx, userID, now)
			if err != nil {
				return err
			}
			if !isPro {
				return auth.ErrProRequired
			}

			var usedBytes int64
			if err := tx.QueryRow(ctx,
				`SELECT COALESCE(SUM(size_bytes), 0)
				 FROM encrypted_blobs
				 WHERE user_id = $1 AND blob_id <> $2`,
				userID.String(), blobID.String(),
			).Scan(&usedBytes); err != nil {
				return fmt.Errorf("sum encrypted blob quota: %w", err)
			}
			if usedBytes+sizeBytes > s.blobQuotaBytes {
				// Load stale pending candidates so we can verify against GCS outside the DB transaction before rejecting.
				staleBefore := now.Add(-stalePendingBlobTTL)
				rows, qErr := tx.Query(ctx,
					`SELECT blob_id::text, object_key
					 FROM encrypted_blobs
					 WHERE user_id = $1 AND status = 'pending' AND updated_at < $2 AND blob_id <> $3
					 ORDER BY updated_at ASC
					 LIMIT 50`,
					userID.String(), staleBefore, blobID.String(),
				)
				if qErr != nil {
					return fmt.Errorf("load stale pending blobs: %w", qErr)
				}
				defer rows.Close()
				for rows.Next() {
					var (
						rawID string
						key   string
					)
					if scanErr := rows.Scan(&rawID, &key); scanErr != nil {
						return fmt.Errorf("scan stale pending blob: %w", scanErr)
					}
					if parsed, parseErr := uuid.Parse(rawID); parseErr == nil {
						stalePending = append(stalePending, pendingBlobRef{blobID: parsed, objectKey: key})
					}
				}
				if iterErr := rows.Err(); iterErr != nil {
					return fmt.Errorf("iterate stale pending blobs: %w", iterErr)
				}
				return ErrBlobQuotaExceeded
			}

			if _, err := tx.Exec(ctx,
				`INSERT INTO encrypted_blobs (user_id, blob_id, object_key, size_bytes, status, created_at, updated_at)
				 VALUES ($1, $2, $3, $4, 'pending', $5, $5)
				 ON CONFLICT (user_id, blob_id) DO UPDATE
				 SET size_bytes = EXCLUDED.size_bytes,
				     status = 'pending',
				     updated_at = EXCLUDED.updated_at`,
				userID.String(), blobID.String(), objectKey, sizeBytes, now,
			); err != nil {
				return fmt.Errorf("upsert encrypted blob metadata: %w", err)
			}
			return nil
		})
	}

	err = registerPending()
	if errors.Is(err, ErrBlobQuotaExceeded) && len(stalePending) > 0 {
		// Reconcile stale pending blobs against GCS: promote real uploaded objects to ready and delete only missing abandoned rows.
		var deletedIDs []string
		type readyUpdate struct {
			blobID string
			size   int64
		}
		var readyUpdates []readyUpdate
		for _, candidate := range stalePending {
			realSize, statErr := s.media.ObjectSize(ctx, candidate.objectKey)
			if errors.Is(statErr, media.ErrObjectNotFound) {
				deletedIDs = append(deletedIDs, candidate.blobID.String())
				continue
			}
			if statErr == nil && realSize >= MinBlobSizeBytes && realSize <= MaxBlobSizeBytes {
				readyUpdates = append(readyUpdates, readyUpdate{blobID: candidate.blobID.String(), size: realSize})
			}
		}
		if len(deletedIDs) > 0 || len(readyUpdates) > 0 {
			reconcileErr := db.WithTenantWriteTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
				for _, id := range deletedIDs {
					if _, delErr := tx.Exec(ctx,
						`DELETE FROM encrypted_blobs WHERE user_id = $1 AND blob_id = $2 AND status = 'pending'`,
						userID.String(), id,
					); delErr != nil {
						return delErr
					}
				}
				for _, upd := range readyUpdates {
					if _, updErr := tx.Exec(ctx,
						`UPDATE encrypted_blobs SET status = 'ready', size_bytes = $3 WHERE user_id = $1 AND blob_id = $2 AND status = 'pending'`,
						userID.String(), upd.blobID, upd.size,
					); updErr != nil {
						return updErr
					}
				}
				return nil
			})
			if reconcileErr != nil {
				s.logger.WarnContext(ctx, "reconcile stale pending blobs failed", slog.String("error", reconcileErr.Error()))
			} else {
				stalePending = nil
				err = registerPending()
			}
		}
	}
	if err != nil {
		return nil, err
	}

	expiresAt := now.Add(DefaultBlobUploadTTL)
	uploadURL, headers, err := s.media.SignPutURL(ctx, objectKey, blobContentType, sizeBytes, expiresAt)
	if err != nil {
		return nil, fmt.Errorf("sign blob upload url: %w", err)
	}

	return &SignedUpload{
		ObjectKey:     objectKey,
		UploadURL:     uploadURL,
		UploadHeaders: headers,
		ExpiresAt:     expiresAt,
		MaxBytes:      sizeBytes,
	}, nil
}

// GetBlobDownloadURL verifies tenant ownership and GCS existence of blobID and mints a 15-minute V4 Signed GET URL.
func (s *Service) GetBlobDownloadURL(ctx context.Context, userID uuid.UUID, rawBlobID string) (*BlobDownloadURL, error) {
	if s.pool == nil || s.media == nil {
		return nil, errors.New("blob storage dependencies are not configured")
	}

	blobID, err := parseNonNilUUID("blob_id", rawBlobID)
	if err != nil {
		return nil, err
	}

	var (
		objectKey string
		status    string
	)
	err = db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		rowErr := tx.QueryRow(ctx,
			`SELECT object_key, status
			 FROM encrypted_blobs
			 WHERE user_id = $1 AND blob_id = $2`,
			userID.String(), blobID.String(),
		).Scan(&objectKey, &status)
		if errors.Is(rowErr, pgx.ErrNoRows) {
			return ErrBlobNotFound
		}
		if rowErr != nil {
			return fmt.Errorf("load encrypted blob metadata: %w", rowErr)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	if status == "pending" {
		realSize, statErr := s.media.ObjectSize(ctx, objectKey)
		if errors.Is(statErr, media.ErrObjectNotFound) {
			return nil, ErrBlobNotFound
		}
		if statErr != nil {
			return nil, fmt.Errorf("verify uploaded blob size: %w", statErr)
		}
		if realSize < MinBlobSizeBytes || realSize > MaxBlobSizeBytes {
			return nil, ErrBlobNotFound
		}
		s.markBlobReadyBestEffort(ctx, userID, blobID, realSize)
	}

	expiresAt := s.now().UTC().Add(DefaultBlobDownloadTTL)
	downloadURL, err := s.media.SignGetURL(ctx, objectKey, expiresAt)
	if err != nil {
		return nil, fmt.Errorf("sign blob download url: %w", err)
	}

	return &BlobDownloadURL{
		DownloadURL: downloadURL,
		ExpiresAt:   expiresAt,
	}, nil
}

// DeleteBlob removes an encrypted blob from GCS and deletes its encrypted_blobs metadata row idempotently.
func (s *Service) DeleteBlob(ctx context.Context, userID uuid.UUID, rawBlobID string) error {
	if s.pool == nil || s.media == nil {
		return errors.New("blob storage dependencies are not configured")
	}

	blobID, err := parseNonNilUUID("blob_id", rawBlobID)
	if err != nil {
		return err
	}

	var objectKey string
	err = db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		rowErr := tx.QueryRow(ctx,
			`SELECT object_key
			 FROM encrypted_blobs
			 WHERE user_id = $1 AND blob_id = $2`,
			userID.String(), blobID.String(),
		).Scan(&objectKey)
		if errors.Is(rowErr, pgx.ErrNoRows) {
			return nil
		}
		if rowErr != nil {
			return fmt.Errorf("load blob for delete: %w", rowErr)
		}
		return nil
	})
	if err != nil {
		return err
	}
	if objectKey == "" {
		return nil
	}

	if err := s.media.DeleteObject(ctx, objectKey); err != nil {
		return fmt.Errorf("delete encrypted blob object: %w", err)
	}

	return db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx,
			`DELETE FROM encrypted_blobs
			 WHERE user_id = $1 AND blob_id = $2`,
			userID.String(), blobID.String(),
		); err != nil {
			return fmt.Errorf("delete encrypted blob metadata: %w", err)
		}
		return nil
	})
}

func (s *Service) markBlobReadyBestEffort(ctx context.Context, userID, blobID uuid.UUID, realSize int64) {
	markCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if err := db.WithTenantTx(markCtx, s.pool, userID, func(tx pgx.Tx) error {
		_, err := tx.Exec(markCtx,
			`UPDATE encrypted_blobs
			 SET status = 'ready', size_bytes = $3
			 WHERE user_id = $1 AND blob_id = $2`,
			userID.String(), blobID.String(), realSize,
		)
		return err
	}); err != nil {
		s.logger.WarnContext(markCtx, "mark encrypted blob ready failed", slog.String("error", err.Error()))
	}
}

func validatePushItems(items []PushRecordItem) ([]PushRecordItem, error) {
	if len(items) > MaxPushBatchSize {
		return nil, fmt.Errorf("%w: at most %d records per push batch", ErrInvalidInput, MaxPushBatchSize)
	}

	seen := make(map[string]struct{}, len(items))
	validated := make([]PushRecordItem, 0, len(items))
	for _, item := range items {
		recordID, err := parseNonNilUUID("record_id", item.RecordID)
		if err != nil {
			return nil, err
		}
		canonicalID := recordID.String()
		if _, dup := seen[canonicalID]; dup {
			return nil, fmt.Errorf("%w: duplicate record_id %s in push batch", ErrInvalidInput, canonicalID)
		}
		seen[canonicalID] = struct{}{}

		if item.Version < 1 || item.Version != item.ExpectedVersion+1 {
			return nil, fmt.Errorf("%w: record %s version must equal expected_version + 1", ErrInvalidInput, canonicalID)
		}
		if len(item.Ciphertext) < MinRecordCiphertextBytes || len(item.Ciphertext) > MaxRecordCiphertextBytes {
			return nil, fmt.Errorf(
				"%w: record %s ciphertext must be between %d and %d bytes",
				ErrInvalidInput, canonicalID, MinRecordCiphertextBytes, MaxRecordCiphertextBytes,
			)
		}

		validated = append(validated, PushRecordItem{
			RecordID:        canonicalID,
			ExpectedVersion: item.ExpectedVersion,
			Version:         item.Version,
			Ciphertext:      item.Ciphertext,
			Deleted:         item.Deleted,
		})
	}
	return validated, nil
}

func parseNonNilUUID(field, raw string) (uuid.UUID, error) {
	parsed, err := uuid.Parse(raw)
	if err != nil || parsed == uuid.Nil() {
		return uuid.Nil(), fmt.Errorf("%w: %s must be a valid UUID", ErrInvalidInput, field)
	}
	return parsed, nil
}

func loadRecordForUpdateTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, recordID string) (EncryptedRecord, bool, error) {
	rec, err := scanEncryptedRecord(tx.QueryRow(ctx,
		`SELECT record_id::text, version, ciphertext, updated_at, deleted_at, sync_seq
		 FROM encrypted_records
		 WHERE user_id = $1 AND record_id = $2
		 FOR UPDATE`,
		userID.String(), recordID,
	))
	if errors.Is(err, pgx.ErrNoRows) {
		return EncryptedRecord{}, false, nil
	}
	if err != nil {
		return EncryptedRecord{}, false, fmt.Errorf("lock encrypted record: %w", err)
	}
	return rec, true, nil
}

func scanEncryptedRecord(row pgx.Row) (EncryptedRecord, error) {
	var (
		rec        EncryptedRecord
		rawVersion int64
	)
	if err := row.Scan(
		&rec.RecordID,
		&rawVersion,
		&rec.Ciphertext,
		&rec.UpdatedAt,
		&rec.DeletedAt,
		&rec.SyncSeq,
	); err != nil {
		return EncryptedRecord{}, err
	}
	if rawVersion < 1 {
		return EncryptedRecord{}, errors.New("stored record version must be positive")
	}
	rec.Version = uint64(rawVersion)
	rec.UpdatedAt = rec.UpdatedAt.UTC()
	if rec.DeletedAt != nil {
		rec.DeletedAt = new(rec.DeletedAt.UTC())
	}
	return rec, nil
}
