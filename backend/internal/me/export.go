package me

import (
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

const (
	// ExportSchemaVersion identifies the GDPR Article 15/20 JSON export format.
	ExportSchemaVersion = "2026-12-v1"
	// DefaultExportMediaTTL is the lifetime of V4 Signed GET URLs included in a GDPR data export.
	DefaultExportMediaTTL = time.Hour

	maxExportSignConcurrency = 8
)

// ExportArchive holds a portable JSON export of one authenticated user's personal data.
type ExportArchive struct {
	JSONData      []byte
	Filename      string
	ExportedAt    time.Time
	SchemaVersion string
}

type exportDocument struct {
	SchemaVersion     string                   `json:"schema_version"`
	ExportedAt        time.Time                `json:"exported_at"`
	MediaURLsExpireAt *time.Time               `json:"media_urls_expire_at,omitzero"`
	Profile           exportProfile            `json:"profile"`
	Identities        []exportIdentity         `json:"identities"`
	ConsentHistory    []exportConsentEvent     `json:"consent_history"`
	Entitlement       exportEntitlement        `json:"entitlement"`
	Quota             exportQuota              `json:"quota"`
	Skills            []exportSkill            `json:"skills"`
	Books             []exportBook             `json:"books"`
	Notes             []exportNote             `json:"notes"`
	Reflections       []exportReflection       `json:"reflections"`
	ReflectionActions []exportReflectionAction `json:"reflection_actions"`
	Insights          []exportInsight          `json:"insights"`
}

type exportProfile struct {
	ID               string     `json:"id"`
	DisplayName      string     `json:"display_name"`
	RoleHeadline     *string    `json:"role_headline,omitzero"`
	Bio              *string    `json:"bio,omitzero"`
	AvatarURL        *string    `json:"avatar_url,omitzero"`
	FocusSkills      []string   `json:"focus_skills"`
	AIConsentAt      *time.Time `json:"ai_consent_at,omitzero"`
	AIConsentVersion *string    `json:"ai_consent_version,omitzero"`
	CreatedAt        time.Time  `json:"created_at"`
	UpdatedAt        time.Time  `json:"updated_at"`
}

type exportIdentity struct {
	Provider  string    `json:"provider"`
	Email     *string   `json:"email,omitzero"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

type exportConsentEvent struct {
	ID             string    `json:"id"`
	ConsentType    string    `json:"consent_type"`
	Action         string    `json:"action"`
	ConsentVersion *string   `json:"consent_version,omitzero"`
	CreatedAt      time.Time `json:"created_at"`
}

type exportEntitlement struct {
	Tier      string     `json:"tier"`
	Status    string     `json:"status"`
	ExpiresAt *time.Time `json:"expires_at,omitzero"`
	WillRenew bool       `json:"will_renew"`
	UpdatedAt time.Time  `json:"updated_at"`
}

type exportQuota struct {
	VoiceMinutesUsed  float64   `json:"voice_minutes_used"`
	VoiceMinutesLimit int       `json:"voice_minutes_limit"`
	ReflectionsUsed   int       `json:"reflections_used"`
	ReflectionsLimit  int       `json:"reflections_limit"`
	PeriodResetsAt    time.Time `json:"period_resets_at"`
}

type exportSkill struct {
	ID        string     `json:"id"`
	Name      string     `json:"name"`
	CreatedAt time.Time  `json:"created_at"`
	UpdatedAt time.Time  `json:"updated_at"`
	DeletedAt *time.Time `json:"deleted_at,omitzero"`
}

type exportBook struct {
	ID             string     `json:"id"`
	Title          string     `json:"title"`
	Author         string     `json:"author"`
	PublishedYear  *int16     `json:"published_year,omitzero"`
	PageCount      *int32     `json:"page_count,omitzero"`
	CurrentPage    int32      `json:"current_page"`
	Status         string     `json:"status"`
	Skills         []string   `json:"skills"`
	CustomCoverURL *string    `json:"custom_cover_url,omitzero"`
	StartedAt      *time.Time `json:"started_at,omitzero"`
	FinishedAt     *time.Time `json:"finished_at,omitzero"`
	CreatedAt      time.Time  `json:"created_at"`
	UpdatedAt      time.Time  `json:"updated_at"`
	DeletedAt      *time.Time `json:"deleted_at,omitzero"`
}

type exportNote struct {
	ID                  string     `json:"id"`
	BookID              string     `json:"book_id"`
	Kind                string     `json:"kind"`
	Content             string     `json:"content"`
	AudioURL            *string    `json:"audio_url,omitzero"`
	AudioDurationSec    *int32     `json:"audio_duration_sec,omitzero"`
	AudioSizeBytes      *int32     `json:"audio_size_bytes,omitzero"`
	TranscriptionStatus *string    `json:"transcription_status,omitzero"`
	TranscriptionError  *string    `json:"transcription_error,omitzero"`
	CreatedAt           time.Time  `json:"created_at"`
	UpdatedAt           time.Time  `json:"updated_at"`
	DeletedAt           *time.Time `json:"deleted_at,omitzero"`
}

type exportReflection struct {
	ID                  string     `json:"id"`
	BookID              string     `json:"book_id"`
	Version             int32      `json:"version"`
	Status              string     `json:"status"`
	WhatStayed          *string    `json:"what_stayed,omitzero"`
	WhereStuck          *string    `json:"where_stuck,omitzero"`
	AhaMoments          *string    `json:"aha_moments,omitzero"`
	PersonalConnections *string    `json:"personal_connections,omitzero"`
	SummaryShort        *string    `json:"summary_short,omitzero"`
	GeneratedAt         *time.Time `json:"generated_at,omitzero"`
	CreatedAt           time.Time  `json:"created_at"`
	UpdatedAt           time.Time  `json:"updated_at"`
	DeletedAt           *time.Time `json:"deleted_at,omitzero"`
}

type exportReflectionAction struct {
	ID           string     `json:"id"`
	BookID       string     `json:"book_id"`
	ReflectionID *string    `json:"reflection_id,omitzero"`
	Text         string     `json:"text"`
	IsCompleted  bool       `json:"is_completed"`
	CompletedAt  *time.Time `json:"completed_at,omitzero"`
	IsUserEdited bool       `json:"is_user_edited"`
	SortOrder    int32      `json:"sort_order"`
	CreatedAt    time.Time  `json:"created_at"`
	UpdatedAt    time.Time  `json:"updated_at"`
	DeletedAt    *time.Time `json:"deleted_at,omitzero"`
}

type exportInsight struct {
	ID          string     `json:"id"`
	Period      string     `json:"period"`
	Status      string     `json:"status"`
	KeyInsight  *string    `json:"key_insight,omitzero"`
	GeneratedAt *time.Time `json:"generated_at,omitzero"`
	CreatedAt   time.Time  `json:"created_at"`
	UpdatedAt   time.Time  `json:"updated_at"`
	DeletedAt   *time.Time `json:"deleted_at,omitzero"`
}

type exportReflectionSections struct {
	WhatStayed          *string `json:"what_stayed"`
	WhereStuck          *string `json:"where_stuck"`
	AhaMoments          *string `json:"aha_moments"`
	PersonalConnections *string `json:"personal_connections"`
}

type pendingExportMedia struct {
	avatarKey     string
	bookCoverKeys map[int]string
	noteAudioKeys map[int]string
}

// ExportMyData builds a decrypted point-in-time JSON archive of the authenticated user's personal data
// and mints short-lived V4 Signed GET URLs for uploaded avatar, custom covers, and voice audio.
func (s *Service) ExportMyData(ctx context.Context, userID uuid.UUID) (*ExportArchive, error) {
	if s.pool == nil {
		return nil, errors.New("me service database pool is not configured")
	}

	now := s.now().UTC()
	doc := exportDocument{
		SchemaVersion: ExportSchemaVersion,
		ExportedAt:    now,
	}
	mediaKeys := pendingExportMedia{
		bookCoverKeys: make(map[int]string),
		noteAudioKeys: make(map[int]string),
	}

	err := db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		profile, err := auth.LoadProfileTx(ctx, tx, userID, now, s.quotaLimits, s.envelopeCipher)
		if err != nil {
			return err
		}

		var (
			consentVersion *string
			userCreatedAt  time.Time
		)
		if err := tx.QueryRow(ctx,
			`SELECT ai_consent_version, created_at
			 FROM users
			 WHERE id = $1`,
			userID.String(),
		).Scan(&consentVersion, &userCreatedAt); err != nil {
			return fmt.Errorf("load user export metadata: %w", err)
		}

		focusSkills := make([]string, 0, len(profile.FocusSkills))
		for _, skill := range profile.FocusSkills {
			focusSkills = append(focusSkills, skill.Name)
		}
		if profile.AvatarGCSKey != nil && *profile.AvatarGCSKey != "" {
			mediaKeys.avatarKey = *profile.AvatarGCSKey
		}

		doc.Profile = exportProfile{
			ID:               profile.ID,
			DisplayName:      profile.DisplayName,
			RoleHeadline:     profile.RoleHeadline,
			Bio:              profile.Bio,
			FocusSkills:      focusSkills,
			AIConsentAt:      profile.AIConsentAt,
			AIConsentVersion: consentVersion,
			CreatedAt:        userCreatedAt.UTC(),
			UpdatedAt:        profile.UpdatedAt.UTC(),
		}
		doc.Entitlement = exportEntitlement{
			Tier:      profile.Entitlement.Tier,
			Status:    profile.Entitlement.Status,
			ExpiresAt: profile.Entitlement.ExpiresAt,
			WillRenew: profile.Entitlement.WillRenew,
			UpdatedAt: profile.Entitlement.UpdatedAt.UTC(),
		}
		doc.Quota = exportQuota{
			VoiceMinutesUsed:  profile.Quota.VoiceMinutesUsed,
			VoiceMinutesLimit: profile.Quota.VoiceMinutesLimit,
			ReflectionsUsed:   profile.Quota.ReflectionsUsed,
			ReflectionsLimit:  profile.Quota.ReflectionsLimit,
			PeriodResetsAt:    profile.Quota.PeriodResetsAt.UTC(),
		}

		if doc.Identities, err = loadExportIdentitiesTx(ctx, tx, userID, s.envelopeCipher); err != nil {
			return err
		}
		if doc.ConsentHistory, err = loadExportConsentEventsTx(ctx, tx, userID); err != nil {
			return err
		}
		if doc.Skills, err = loadExportSkillsTx(ctx, tx, userID); err != nil {
			return err
		}
		if doc.Books, err = loadExportBooksTx(ctx, tx, userID, mediaKeys.bookCoverKeys); err != nil {
			return err
		}
		if doc.Notes, err = loadExportNotesTx(ctx, tx, userID, s.envelopeCipher, mediaKeys.noteAudioKeys); err != nil {
			return err
		}
		if doc.Reflections, err = loadExportReflectionsTx(ctx, tx, userID, s.envelopeCipher); err != nil {
			return err
		}
		if doc.ReflectionActions, err = loadExportReflectionActionsTx(ctx, tx, userID, s.envelopeCipher); err != nil {
			return err
		}
		if doc.Insights, err = loadExportInsightsTx(ctx, tx, userID, s.envelopeCipher); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	if err := s.signExportMedia(ctx, &doc, &mediaKeys, now); err != nil {
		return nil, err
	}

	jsonData, err := json.Marshal(doc)
	if err != nil {
		return nil, fmt.Errorf("marshal export json: %w", err)
	}

	s.logger.InfoContext(ctx, "user data exported",
		slog.String("user_id", userID.String()),
		slog.Int("bytes", len(jsonData)),
	)

	return &ExportArchive{
		JSONData:      jsonData,
		Filename:      fmt.Sprintf("reflection-read-export-%s.json", now.Format("2006-01-02")),
		ExportedAt:    now,
		SchemaVersion: ExportSchemaVersion,
	}, nil
}

func (s *Service) signExportMedia(ctx context.Context, doc *exportDocument, keys *pendingExportMedia, now time.Time) error {
	if s.media == nil {
		return nil
	}

	type signJob struct {
		label  string
		key    string
		target **string
	}
	jobs := make([]signJob, 0, 1+len(keys.bookCoverKeys)+len(keys.noteAudioKeys))
	if keys.avatarKey != "" {
		jobs = append(jobs, signJob{label: "avatar", key: keys.avatarKey, target: &doc.Profile.AvatarURL})
	}
	for i := range doc.Books {
		if key, ok := keys.bookCoverKeys[i]; ok {
			jobs = append(jobs, signJob{label: "book cover", key: key, target: &doc.Books[i].CustomCoverURL})
		}
	}
	for i := range doc.Notes {
		if key, ok := keys.noteAudioKeys[i]; ok {
			jobs = append(jobs, signJob{label: "voice note", key: key, target: &doc.Notes[i].AudioURL})
		}
	}
	if len(jobs) == 0 {
		return nil
	}

	expiresAt := now.Add(DefaultExportMediaTTL)
	signCtx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)

	sem := make(chan struct{}, maxExportSignConcurrency)
	var (
		wg       sync.WaitGroup
		firstErr error
		errOnce  sync.Once
	)

signLoop:
	for _, job := range jobs {
		select {
		case sem <- struct{}{}:
		case <-signCtx.Done():
			break signLoop
		}
		if signCtx.Err() != nil {
			<-sem
			break
		}
		wg.Go(func() {
			defer func() { <-sem }()
			signed, err := s.media.SignGetURL(signCtx, job.key, expiresAt)
			if err != nil {
				wrapped := fmt.Errorf("sign export %s url: %w", job.label, err)
				errOnce.Do(func() { firstErr = wrapped })
				cancel(wrapped)
				return
			}
			*job.target = new(signed)
		})
	}
	wg.Wait()

	if firstErr != nil {
		return firstErr
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	doc.MediaURLsExpireAt = new(expiresAt)
	return nil
}

func loadExportIdentitiesTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, cipher *envelope.Cipher) ([]exportIdentity, error) {
	type rawIdentity struct {
		provider    string
		providerSub string
		email       *string
		createdAt   time.Time
		updatedAt   time.Time
	}

	rows, err := tx.Query(ctx,
		`SELECT provider, provider_sub, email, created_at, updated_at
		 FROM user_identities
		 WHERE user_id = $1
		 ORDER BY created_at ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export identities: %w", err)
	}

	var raw []rawIdentity
	for rows.Next() {
		var r rawIdentity
		if err := rows.Scan(&r.provider, &r.providerSub, &r.email, &r.createdAt, &r.updatedAt); err != nil {
			rows.Close()
			return nil, fmt.Errorf("scan export identity: %w", err)
		}
		raw = append(raw, r)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, fmt.Errorf("iterate export identities: %w", err)
	}
	rows.Close()

	out := make([]exportIdentity, 0, len(raw))
	for _, r := range raw {
		email, err := cipher.DecryptOptionalStringTx(
			ctx, tx, userID,
			envelope.FieldAAD(userID, "user_identities", r.provider+":"+r.providerSub, "email"),
			r.email,
		)
		if err != nil {
			return nil, fmt.Errorf("decrypt export identity email: %w", err)
		}
		out = append(out, exportIdentity{
			Provider:  r.provider,
			Email:     email,
			CreatedAt: r.createdAt.UTC(),
			UpdatedAt: r.updatedAt.UTC(),
		})
	}
	return out, nil
}

func loadExportConsentEventsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID) ([]exportConsentEvent, error) {
	rows, err := tx.Query(ctx,
		`SELECT id::text, consent_type, action, consent_version, created_at
		 FROM user_consent_events
		 WHERE user_id = $1
		 ORDER BY created_at ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export consent events: %w", err)
	}
	defer rows.Close()

	var out []exportConsentEvent
	for rows.Next() {
		var ev exportConsentEvent
		if err := rows.Scan(&ev.ID, &ev.ConsentType, &ev.Action, &ev.ConsentVersion, &ev.CreatedAt); err != nil {
			return nil, fmt.Errorf("scan export consent event: %w", err)
		}
		ev.CreatedAt = ev.CreatedAt.UTC()
		out = append(out, ev)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate export consent events: %w", err)
	}
	return out, nil
}

func loadExportSkillsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID) ([]exportSkill, error) {
	rows, err := tx.Query(ctx,
		`SELECT id::text, name, created_at, updated_at, deleted_at
		 FROM user_skills
		 WHERE user_id = $1
		 ORDER BY created_at ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export skills: %w", err)
	}
	defer rows.Close()

	var out []exportSkill
	for rows.Next() {
		var s exportSkill
		if err := rows.Scan(&s.ID, &s.Name, &s.CreatedAt, &s.UpdatedAt, &s.DeletedAt); err != nil {
			return nil, fmt.Errorf("scan export skill: %w", err)
		}
		s.CreatedAt = s.CreatedAt.UTC()
		s.UpdatedAt = s.UpdatedAt.UTC()
		s.DeletedAt = utcOptionalTime(s.DeletedAt)
		out = append(out, s)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate export skills: %w", err)
	}
	return out, nil
}

func loadExportBooksTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, coverKeys map[int]string) ([]exportBook, error) {
	skillsByBook := make(map[string][]string)
	skillRows, err := tx.Query(ctx,
		`SELECT ubs.user_book_id::text, s.name
		 FROM user_book_skills ubs
		 JOIN user_skills s ON s.user_id = ubs.user_id AND s.id = ubs.user_skill_id
		 WHERE ubs.user_id = $1 AND s.deleted_at IS NULL
		 ORDER BY ubs.created_at ASC, s.name ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export book skills: %w", err)
	}
	for skillRows.Next() {
		var bookID, skillName string
		if err := skillRows.Scan(&bookID, &skillName); err != nil {
			skillRows.Close()
			return nil, fmt.Errorf("scan export book skill: %w", err)
		}
		skillsByBook[bookID] = append(skillsByBook[bookID], skillName)
	}
	if err := skillRows.Err(); err != nil {
		skillRows.Close()
		return nil, fmt.Errorf("iterate export book skills: %w", err)
	}
	skillRows.Close()

	rows, err := tx.Query(ctx,
		`SELECT id::text, title, author, published_year, page_count, current_page, status,
		        custom_cover_gcs_key, started_at, finished_at, created_at, updated_at, deleted_at
		 FROM user_books
		 WHERE user_id = $1
		 ORDER BY created_at ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export books: %w", err)
	}
	defer rows.Close()

	var out []exportBook
	for rows.Next() {
		var (
			b        exportBook
			coverKey *string
		)
		if err := rows.Scan(
			&b.ID, &b.Title, &b.Author, &b.PublishedYear, &b.PageCount, &b.CurrentPage, &b.Status,
			&coverKey, &b.StartedAt, &b.FinishedAt, &b.CreatedAt, &b.UpdatedAt, &b.DeletedAt,
		); err != nil {
			return nil, fmt.Errorf("scan export book: %w", err)
		}
		b.Skills = skillsByBook[b.ID]
		b.StartedAt = utcOptionalTime(b.StartedAt)
		b.FinishedAt = utcOptionalTime(b.FinishedAt)
		b.CreatedAt = b.CreatedAt.UTC()
		b.UpdatedAt = b.UpdatedAt.UTC()
		b.DeletedAt = utcOptionalTime(b.DeletedAt)
		if coverKey != nil && *coverKey != "" {
			coverKeys[len(out)] = *coverKey
		}
		out = append(out, b)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate export books: %w", err)
	}
	return out, nil
}

func loadExportNotesTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, cipher *envelope.Cipher, audioKeys map[int]string) ([]exportNote, error) {
	rows, err := tx.Query(ctx,
		`SELECT id::text, user_book_id::text, kind, content, audio_gcs_key,
		        audio_duration_sec, audio_size_bytes, transcription_status, transcription_error,
		        created_at, updated_at, deleted_at
		 FROM notes
		 WHERE user_id = $1
		 ORDER BY created_at ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export notes: %w", err)
	}

	var out []exportNote
	for rows.Next() {
		var (
			n        exportNote
			audioKey *string
		)
		if err := rows.Scan(
			&n.ID, &n.BookID, &n.Kind, &n.Content, &audioKey,
			&n.AudioDurationSec, &n.AudioSizeBytes, &n.TranscriptionStatus, &n.TranscriptionError,
			&n.CreatedAt, &n.UpdatedAt, &n.DeletedAt,
		); err != nil {
			rows.Close()
			return nil, fmt.Errorf("scan export note: %w", err)
		}
		n.CreatedAt = n.CreatedAt.UTC()
		n.UpdatedAt = n.UpdatedAt.UTC()
		n.DeletedAt = utcOptionalTime(n.DeletedAt)
		if audioKey != nil && *audioKey != "" {
			audioKeys[len(out)] = *audioKey
		}
		out = append(out, n)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, fmt.Errorf("iterate export notes: %w", err)
	}
	rows.Close()

	for i := range out {
		decrypted, err := cipher.DecryptStringTx(
			ctx, tx, userID,
			envelope.FieldAAD(userID, "notes", out[i].ID, "content"),
			out[i].Content,
		)
		if err != nil {
			return nil, fmt.Errorf("decrypt export note content: %w", err)
		}
		out[i].Content = decrypted
	}
	return out, nil
}

func loadExportReflectionsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, cipher *envelope.Cipher) ([]exportReflection, error) {
	type rawReflection struct {
		row      exportReflection
		sections []byte
	}

	rows, err := tx.Query(ctx,
		`SELECT id::text, user_book_id::text, version, status, sections, summary_short,
		        generated_at, created_at, updated_at, deleted_at
		 FROM reflections
		 WHERE user_id = $1
		 ORDER BY created_at ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export reflections: %w", err)
	}

	var raw []rawReflection
	for rows.Next() {
		var r rawReflection
		if err := rows.Scan(
			&r.row.ID, &r.row.BookID, &r.row.Version, &r.row.Status, &r.sections, &r.row.SummaryShort,
			&r.row.GeneratedAt, &r.row.CreatedAt, &r.row.UpdatedAt, &r.row.DeletedAt,
		); err != nil {
			rows.Close()
			return nil, fmt.Errorf("scan export reflection: %w", err)
		}
		r.row.GeneratedAt = utcOptionalTime(r.row.GeneratedAt)
		r.row.CreatedAt = r.row.CreatedAt.UTC()
		r.row.UpdatedAt = r.row.UpdatedAt.UTC()
		r.row.DeletedAt = utcOptionalTime(r.row.DeletedAt)
		raw = append(raw, r)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, fmt.Errorf("iterate export reflections: %w", err)
	}
	rows.Close()

	out := make([]exportReflection, 0, len(raw))
	for _, r := range raw {
		if len(r.sections) > 0 {
			decryptedJSON, err := cipher.DecryptJSONBTx(
				ctx, tx, userID,
				envelope.FieldAAD(userID, "reflections", r.row.ID, "sections"),
				r.sections,
			)
			if err != nil {
				return nil, fmt.Errorf("decrypt export reflection sections: %w", err)
			}
			var sec exportReflectionSections
			if err := json.Unmarshal(decryptedJSON, &sec); err != nil {
				return nil, fmt.Errorf("decode export reflection sections: %w", err)
			}
			r.row.WhatStayed = sec.WhatStayed
			r.row.WhereStuck = sec.WhereStuck
			r.row.AhaMoments = sec.AhaMoments
			r.row.PersonalConnections = sec.PersonalConnections
		}
		summary, err := cipher.DecryptOptionalStringTx(
			ctx, tx, userID,
			envelope.FieldAAD(userID, "reflections", r.row.ID, "summary_short"),
			r.row.SummaryShort,
		)
		if err != nil {
			return nil, fmt.Errorf("decrypt export reflection summary: %w", err)
		}
		r.row.SummaryShort = summary
		out = append(out, r.row)
	}
	return out, nil
}

func loadExportReflectionActionsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, cipher *envelope.Cipher) ([]exportReflectionAction, error) {
	rows, err := tx.Query(ctx,
		`SELECT id::text, user_book_id::text, reflection_id::text, text, is_completed, completed_at,
		        is_user_edited, sort_order, created_at, updated_at, deleted_at
		 FROM reflection_actions
		 WHERE user_id = $1
		 ORDER BY created_at ASC, sort_order ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export reflection actions: %w", err)
	}

	var out []exportReflectionAction
	for rows.Next() {
		var a exportReflectionAction
		if err := rows.Scan(
			&a.ID, &a.BookID, &a.ReflectionID, &a.Text, &a.IsCompleted, &a.CompletedAt,
			&a.IsUserEdited, &a.SortOrder, &a.CreatedAt, &a.UpdatedAt, &a.DeletedAt,
		); err != nil {
			rows.Close()
			return nil, fmt.Errorf("scan export reflection action: %w", err)
		}
		a.CompletedAt = utcOptionalTime(a.CompletedAt)
		a.CreatedAt = a.CreatedAt.UTC()
		a.UpdatedAt = a.UpdatedAt.UTC()
		a.DeletedAt = utcOptionalTime(a.DeletedAt)
		out = append(out, a)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, fmt.Errorf("iterate export reflection actions: %w", err)
	}
	rows.Close()

	for i := range out {
		decrypted, err := cipher.DecryptStringTx(
			ctx, tx, userID,
			envelope.FieldAAD(userID, "reflection_actions", out[i].ID, "text"),
			out[i].Text,
		)
		if err != nil {
			return nil, fmt.Errorf("decrypt export reflection action: %w", err)
		}
		out[i].Text = decrypted
	}
	return out, nil
}

func loadExportInsightsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, cipher *envelope.Cipher) ([]exportInsight, error) {
	rows, err := tx.Query(ctx,
		`SELECT id::text, period, status, key_insight, generated_at, created_at, updated_at, deleted_at
		 FROM insight_snapshots
		 WHERE user_id = $1
		 ORDER BY created_at ASC, id ASC`,
		userID.String(),
	)
	if err != nil {
		return nil, fmt.Errorf("load export insights: %w", err)
	}

	var out []exportInsight
	for rows.Next() {
		var snap exportInsight
		if err := rows.Scan(
			&snap.ID, &snap.Period, &snap.Status, &snap.KeyInsight,
			&snap.GeneratedAt, &snap.CreatedAt, &snap.UpdatedAt, &snap.DeletedAt,
		); err != nil {
			rows.Close()
			return nil, fmt.Errorf("scan export insight: %w", err)
		}
		snap.GeneratedAt = utcOptionalTime(snap.GeneratedAt)
		snap.CreatedAt = snap.CreatedAt.UTC()
		snap.UpdatedAt = snap.UpdatedAt.UTC()
		snap.DeletedAt = utcOptionalTime(snap.DeletedAt)
		out = append(out, snap)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, fmt.Errorf("iterate export insights: %w", err)
	}
	rows.Close()

	for i := range out {
		decrypted, err := cipher.DecryptOptionalStringTx(
			ctx, tx, userID,
			envelope.FieldAAD(userID, "insight_snapshots", out[i].ID, "key_insight"),
			out[i].KeyInsight,
		)
		if err != nil {
			return nil, fmt.Errorf("decrypt export insight: %w", err)
		}
		out[i].KeyInsight = decrypted
	}
	return out, nil
}

func utcOptionalTime(ts *time.Time) *time.Time {
	if ts == nil {
		return nil
	}
	return new(ts.UTC())
}
