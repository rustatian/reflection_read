// Package deltas implements cursor-paginated tenant delta sync across synced tables.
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
	"github.com/rustatian/reflection_read/backend/internal/envelope"
	"github.com/rustatian/reflection_read/backend/internal/insights"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/me"
)

const (
	defaultPullLimit = 200
	maxPullLimit     = 500
)

// ErrInvalidInput marks client validation failures mapped to CodeInvalidArgument.
var ErrInvalidInput = errors.New("invalid input")

// MediaSigner signs private user media download URLs for avatars and custom covers.
type MediaSigner interface {
	SignGetURL(ctx context.Context, objectKey string, expiresAt time.Time) (string, error)
}

// PullResult holds one consistent page of tenant deltas, tombstones, profile, and entitlement.
type PullResult struct {
	NextCursor       int64
	HasMore          bool
	ServerTime       time.Time
	Books            []*library.UserBook
	Skills           []*auth.UserSkill
	Notes            []*library.Note
	Reflections      []*library.Reflection
	Actions          []*library.ReflectionAction
	InsightSnapshots []*insights.Snapshot
	Profile          *auth.MeResponse
}

// ServiceConfig wires dependencies for SyncService.
type ServiceConfig struct {
	Pool           *pgxpool.Pool
	Media          MediaSigner
	CatalogCovers  library.CatalogCoverURLer
	EnvelopeCipher *envelope.Cipher
	QuotaLimits    auth.QuotaLimits
	Now            func() time.Time
	Logger         *slog.Logger
}

// Service serves monotonic cursor-paginated tenant deltas from repeatable-read snapshots.
type Service struct {
	pool           *pgxpool.Pool
	media          MediaSigner
	catalogCovers  library.CatalogCoverURLer
	envelopeCipher *envelope.Cipher
	quotaLimits    auth.QuotaLimits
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
	logger := cfg.Logger
	if logger == nil {
		logger = slog.Default()
	}

	return &Service{
		pool:           cfg.Pool,
		media:          cfg.Media,
		catalogCovers:  cfg.CatalogCovers,
		envelopeCipher: cfg.EnvelopeCipher,
		quotaLimits:    cfg.QuotaLimits.Normalize(),
		now:            nowFn,
		logger:         logger,
	}
}

// PullDelta returns mutated rows and soft-delete tombstones with sync_seq > cursor ordered by sync_seq ASC.
func (s *Service) PullDelta(ctx context.Context, userID uuid.UUID, cursor int64, limit int) (*PullResult, error) {
	if s.pool == nil {
		return nil, errors.New("sync database pool is not configured")
	}
	if cursor < 0 {
		return nil, fmt.Errorf("%w: cursor must be non-negative", ErrInvalidInput)
	}
	effectiveLimit := cmp.Or(limit, defaultPullLimit)
	if effectiveLimit < 1 || effectiveLimit > maxPullLimit {
		return nil, fmt.Errorf("%w: limit must be between 1 and %d", ErrInvalidInput, maxPullLimit)
	}

	now := s.now().UTC()
	out := &PullResult{
		NextCursor: cursor,
		ServerTime: now,
	}

	err := db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		profile, err := auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		if err != nil {
			return err
		}
		out.Profile = profile

		entries, hasMore, err := queryDeltaIndexTx(ctx, tx, cursor, effectiveLimit)
		if err != nil {
			return err
		}
		out.HasMore = hasMore
		if len(entries) == 0 {
			return nil
		}
		out.NextCursor = entries[len(entries)-1].syncSeq

		var (
			bookIDs       []string
			skillIDs      []string
			noteIDs       []string
			reflectionIDs []string
			actionIDs     []string
			snapshotIDs   []string
		)
		for _, e := range entries {
			switch e.entityType {
			case "book":
				bookIDs = append(bookIDs, e.id)
			case "skill":
				skillIDs = append(skillIDs, e.id)
			case "note":
				noteIDs = append(noteIDs, e.id)
			case "reflection":
				reflectionIDs = append(reflectionIDs, e.id)
			case "action":
				actionIDs = append(actionIDs, e.id)
			case "snapshot":
				snapshotIDs = append(snapshotIDs, e.id)
			}
		}

		if out.Books, err = library.LoadBooksByIDsTx(ctx, tx, bookIDs, true); err != nil {
			return err
		}
		if out.Skills, err = library.LoadSkillsByIDsTx(ctx, tx, skillIDs); err != nil {
			return err
		}
		if out.Notes, err = library.LoadNotesByIDsTx(ctx, tx, userID, noteIDs, s.envelopeCipher); err != nil {
			return err
		}
		if out.Reflections, err = library.LoadReflectionsByIDsTx(ctx, tx, userID, reflectionIDs, s.envelopeCipher); err != nil {
			return err
		}
		if out.Actions, err = library.LoadActionsByIDsTx(ctx, tx, userID, actionIDs, s.envelopeCipher); err != nil {
			return err
		}
		if out.InsightSnapshots, err = insights.LoadSnapshotsByIDsTx(ctx, tx, userID, snapshotIDs, s.envelopeCipher); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	s.signMediaURLs(ctx, out, now)
	return out, nil
}

type deltaIndexEntry struct {
	entityType string
	id         string
	syncSeq    int64
}

func queryDeltaIndexTx(ctx context.Context, tx pgx.Tx, cursor int64, limit int) ([]deltaIndexEntry, bool, error) {
	rows, err := tx.Query(ctx,
		`SELECT entity_type, id::text, sync_seq
		 FROM (
		     SELECT 'book'       AS entity_type, id, sync_seq FROM user_books         WHERE sync_seq > $1
		     UNION ALL
		     SELECT 'skill'      AS entity_type, id, sync_seq FROM user_skills        WHERE sync_seq > $1
		     UNION ALL
		     SELECT 'note'       AS entity_type, id, sync_seq FROM notes              WHERE sync_seq > $1
		     UNION ALL
		     SELECT 'reflection' AS entity_type, id, sync_seq FROM reflections        WHERE sync_seq > $1
		     UNION ALL
		     SELECT 'action'     AS entity_type, id, sync_seq FROM reflection_actions WHERE sync_seq > $1
		     UNION ALL
		     SELECT 'snapshot'   AS entity_type, id, sync_seq FROM insight_snapshots  WHERE sync_seq > $1
		 ) AS deltas
		 ORDER BY sync_seq ASC
		 LIMIT $2`,
		cursor, limit+1,
	)
	if err != nil {
		return nil, false, fmt.Errorf("query sync deltas: %w", err)
	}
	defer rows.Close()

	entries := make([]deltaIndexEntry, 0, limit+1)
	for rows.Next() {
		var e deltaIndexEntry
		if err := rows.Scan(&e.entityType, &e.id, &e.syncSeq); err != nil {
			return nil, false, fmt.Errorf("scan sync delta: %w", err)
		}
		entries = append(entries, e)
	}
	if err := rows.Err(); err != nil {
		return nil, false, fmt.Errorf("iterate sync deltas: %w", err)
	}

	if len(entries) > limit {
		return entries[:limit], true, nil
	}
	return entries, false, nil
}

func (s *Service) signMediaURLs(ctx context.Context, out *PullResult, now time.Time) {
	s.signProfileAvatar(ctx, out.Profile, now)

	expiresAt := now.Add(library.DefaultMediaDownloadTTL)
	for _, b := range out.Books {
		if b.DeletedAt != nil {
			continue
		}
		b.CoverURL = library.ResolveBookCoverURL(
			ctx,
			s.media,
			s.catalogCovers,
			b.CustomCoverGCSKey,
			b.CatalogCoverGCSKey,
			b.SourceCoverURL,
			expiresAt,
			s.logger,
		)
	}
}

func (s *Service) signProfileAvatar(ctx context.Context, profile *auth.MeResponse, now time.Time) {
	if s.media == nil || profile == nil || profile.AvatarGCSKey == nil || *profile.AvatarGCSKey == "" {
		return
	}
	signed, err := s.media.SignGetURL(ctx, *profile.AvatarGCSKey, now.Add(me.DefaultAvatarDownloadTTL))
	if err != nil {
		s.logger.WarnContext(ctx, "failed to sign profile avatar url during sync", slog.String("error", err.Error()))
		return
	}
	profile.AvatarURL = new(signed)
}
