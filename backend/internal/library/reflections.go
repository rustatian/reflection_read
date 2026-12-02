package library

import (
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

// LatestReflectionOutput holds a book's latest reflection (if generated) and active actions.
type LatestReflectionOutput struct {
	Reflection *Reflection
	Actions    []*ReflectionAction
}

// CreateActionInput holds fields for creating a user-authored book action item.
type CreateActionInput struct {
	ID           string
	UserBookID   string
	ReflectionID *string
	Text         string
	SortOrder    int32
}

// UpdateActionInput holds a FieldMask-scoped partial update to a reflection action item.
type UpdateActionInput struct {
	ID              string
	SetText         bool
	Text            *string
	SetIsCompleted  bool
	IsCompleted     *bool
	SetCompletedAt  bool
	CompletedAt     *time.Time
	SetIsUserEdited bool
	IsUserEdited    *bool
	SetSortOrder    bool
	SortOrder       *int32
}

type reflectionSections struct {
	WhatStayed          *string `json:"what_stayed"`
	WhereStuck          *string `json:"where_stuck"`
	AhaMoments          *string `json:"aha_moments"`
	PersonalConnections *string `json:"personal_connections"`
}

// GetLatestBookReflection loads the latest active reflection, its note-watermark staleness flag, and active book actions.
func (s *Service) GetLatestBookReflection(ctx context.Context, userID uuid.UUID, rawBookID string) (*LatestReflectionOutput, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	bookID, err := parseUUIDv7("user_book_id", rawBookID)
	if err != nil {
		return nil, err
	}

	var out LatestReflectionOutput
	err = db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		if err := requireActiveBookTx(ctx, tx, bookID.String()); err != nil {
			return err
		}

		var latestID string
		rowErr := tx.QueryRow(ctx,
			`SELECT id::text
			 FROM reflections
			 WHERE user_book_id = $1 AND deleted_at IS NULL
			 ORDER BY version DESC
			 LIMIT 1`,
			bookID.String(),
		).Scan(&latestID)
		if rowErr != nil && !errors.Is(rowErr, pgx.ErrNoRows) {
			return fmt.Errorf("query latest reflection: %w", rowErr)
		}
		if rowErr == nil {
			refs, loadErr := LoadReflectionsByIDsTx(ctx, tx, []string{latestID})
			if loadErr != nil {
				return loadErr
			}
			if len(refs) > 0 {
				out.Reflection = refs[0]
			}
		}

		rows, err := tx.Query(ctx,
			`SELECT id::text, user_book_id::text, reflection_id::text, text,
			        is_completed, completed_at, is_user_edited, sort_order,
			        updated_at, deleted_at, sync_seq
			 FROM reflection_actions
			 WHERE user_book_id = $1 AND deleted_at IS NULL
			 ORDER BY sort_order ASC, created_at ASC, id ASC`,
			bookID.String(),
		)
		if err != nil {
			return fmt.Errorf("list book actions: %w", err)
		}
		defer rows.Close()

		actions, err := scanActions(rows)
		if err != nil {
			return err
		}
		out.Actions = actions
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// CreateBookAction creates a user-authored action item preserved across reflection refreshes.
func (s *Service) CreateBookAction(ctx context.Context, userID uuid.UUID, input *CreateActionInput, idem *IdempotencyMeta) (*ReflectionAction, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}
	if input == nil {
		return nil, fmt.Errorf("%w: action input is required", ErrInvalidInput)
	}

	actionID, err := parseUUIDv7("id", input.ID)
	if err != nil {
		return nil, err
	}
	bookID, err := parseUUIDv7("user_book_id", input.UserBookID)
	if err != nil {
		return nil, err
	}

	var reflectionID *string
	if input.ReflectionID != nil && *input.ReflectionID != "" {
		refUUID, parseErr := parseUUIDv7("reflection_id", *input.ReflectionID)
		if parseErr != nil {
			return nil, parseErr
		}
		reflectionID = new(refUUID.String())
	}

	text := strings.TrimSpace(input.Text)
	if n := utf8.RuneCountInString(text); n < 1 || n > maxActionTextLength {
		return nil, fmt.Errorf("%w: text must be between 1 and %d characters", ErrInvalidInput, maxActionTextLength)
	}
	if input.SortOrder < 0 {
		return nil, fmt.Errorf("%w: sort_order must be non-negative", ErrInvalidInput)
	}

	now := s.now().UTC()
	action, _, err := runIdempotentTx(ctx, s, userID, idem, now, func(tx pgx.Tx) (*ReflectionAction, error) {
		if err := requireActiveBookTx(ctx, tx, bookID.String()); err != nil {
			return nil, err
		}
		if reflectionID != nil {
			var exists int
			refErr := tx.QueryRow(ctx,
				"SELECT 1 FROM reflections WHERE id = $1 AND user_book_id = $2 AND deleted_at IS NULL",
				*reflectionID, bookID.String(),
			).Scan(&exists)
			if errors.Is(refErr, pgx.ErrNoRows) {
				return nil, ErrNotFound
			}
			if refErr != nil {
				return nil, fmt.Errorf("check reflection exists: %w", refErr)
			}
		}

		row := tx.QueryRow(ctx,
			`INSERT INTO reflection_actions (id, user_id, user_book_id, reflection_id, text, is_user_edited, sort_order)
			 VALUES ($1, $2, $3, $4, $5, true, $6)
			 RETURNING id::text, user_book_id::text, reflection_id::text, text,
			           is_completed, completed_at, is_user_edited, sort_order,
			           updated_at, deleted_at, sync_seq`,
			actionID.String(), userID.String(), bookID.String(), reflectionID, text, input.SortOrder,
		)
		act, err := scanActionRow(row)
		if err != nil {
			if isPGCode(err, pgUniqueViolationCode) {
				return nil, ErrAlreadyExists
			}
			return nil, fmt.Errorf("insert reflection action: %w", err)
		}
		return act, nil
	})
	if err != nil {
		return nil, err
	}
	return action, nil
}

// UpdateAction applies a FieldMask-scoped update to an active action item and advances sync_seq.
func (s *Service) UpdateAction(ctx context.Context, userID uuid.UUID, input *UpdateActionInput, idem *IdempotencyMeta) (*ReflectionAction, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}

	validated, err := validateUpdateActionInput(input)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	action, _, err := runIdempotentTx(ctx, s, userID, idem, now, func(tx pgx.Tx) (*ReflectionAction, error) {
		setClauses := make([]string, 0, 5)
		args := []any{validated.id.String()}

		if validated.setText {
			args = append(args, validated.text)
			setClauses = append(setClauses, fmt.Sprintf("text = $%d", len(args)))
		}
		if validated.setIsCompleted {
			args = append(args, validated.isCompleted)
			setClauses = append(setClauses, fmt.Sprintf("is_completed = $%d", len(args)))
		}
		switch {
		case validated.setCompletedAt:
			args = append(args, validated.completedAt)
			setClauses = append(setClauses, fmt.Sprintf("completed_at = $%d", len(args)))
		case validated.setIsCompleted && validated.isCompleted:
			args = append(args, now)
			setClauses = append(setClauses, fmt.Sprintf("completed_at = COALESCE(completed_at, $%d)", len(args)))
		case validated.setIsCompleted && !validated.isCompleted:
			setClauses = append(setClauses, "completed_at = NULL")
		}
		if validated.setIsUserEdited {
			args = append(args, validated.isUserEdited)
			setClauses = append(setClauses, fmt.Sprintf("is_user_edited = $%d", len(args)))
		}
		if validated.setSortOrder {
			args = append(args, validated.sortOrder)
			setClauses = append(setClauses, fmt.Sprintf("sort_order = $%d", len(args)))
		}

		query := "UPDATE reflection_actions SET " + strings.Join(setClauses, ", ") +
			` WHERE id = $1 AND deleted_at IS NULL
			  RETURNING id::text, user_book_id::text, reflection_id::text, text,
			            is_completed, completed_at, is_user_edited, sort_order,
			            updated_at, deleted_at, sync_seq`

		act, err := scanActionRow(tx.QueryRow(ctx, query, args...))
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, ErrNotFound
		}
		if err != nil {
			return nil, fmt.Errorf("update reflection action: %w", err)
		}
		return act, nil
	})
	if err != nil {
		return nil, err
	}
	return action, nil
}

// DeleteAction soft-deletes an active reflection action item and advances sync_seq.
func (s *Service) DeleteAction(ctx context.Context, userID uuid.UUID, rawActionID string, idem *IdempotencyMeta) error {
	if s.pool == nil {
		return errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return err
	}
	actionID, err := parseUUIDv7("id", rawActionID)
	if err != nil {
		return err
	}

	now := s.now().UTC()
	_, _, err = runIdempotentTx(ctx, s, userID, idem, now, func(tx pgx.Tx) (*struct{}, error) {
		tag, err := tx.Exec(ctx,
			`UPDATE reflection_actions
			 SET deleted_at = $2
			 WHERE id = $1 AND deleted_at IS NULL`,
			actionID.String(), now,
		)
		if err != nil {
			return nil, fmt.Errorf("soft-delete reflection action: %w", err)
		}
		if tag.RowsAffected() == 0 {
			return nil, ErrNotFound
		}
		return &struct{}{}, nil
	})
	return err
}

// LoadReflectionsByIDsTx loads tenant reflections (including tombstones) and computes staleness in the exact order of ids.
func LoadReflectionsByIDsTx(ctx context.Context, tx pgx.Tx, ids []string) ([]*Reflection, error) {
	if len(ids) == 0 {
		return nil, nil
	}

	rows, err := tx.Query(ctx,
		`SELECT id::text, user_book_id::text, version, status, sections,
		        summary_short, source_notes_watermark, generated_at,
		        updated_at, deleted_at, sync_seq
		 FROM reflections
		 WHERE id = ANY($1::uuid[])`,
		ids,
	)
	if err != nil {
		return nil, fmt.Errorf("load reflections: %w", err)
	}
	defer rows.Close()

	byID := make(map[string]*Reflection, len(ids))
	bookSet := make(map[string]struct{}, len(ids))
	for rows.Next() {
		r := new(Reflection)
		var rawSections []byte
		if err := rows.Scan(
			&r.ID,
			&r.UserBookID,
			&r.Version,
			&r.Status,
			&rawSections,
			&r.SummaryShort,
			&r.SourceNotesWatermark,
			&r.GeneratedAt,
			&r.UpdatedAt,
			&r.DeletedAt,
			&r.SyncSeq,
		); err != nil {
			return nil, fmt.Errorf("scan reflection: %w", err)
		}
		if len(rawSections) > 0 {
			var sec reflectionSections
			if err := json.Unmarshal(rawSections, &sec); err != nil {
				return nil, fmt.Errorf("decode reflection sections: %w", err)
			}
			r.WhatStayed = sec.WhatStayed
			r.WhereStuck = sec.WhereStuck
			r.AhaMoments = sec.AhaMoments
			r.PersonalConnections = sec.PersonalConnections
		}
		byID[r.ID] = r
		bookSet[r.UserBookID] = struct{}{}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate reflections: %w", err)
	}
	if len(byID) == 0 {
		return nil, nil
	}

	bookIDs := make([]string, 0, len(bookSet))
	for id := range bookSet {
		bookIDs = append(bookIDs, id)
	}
	watermarks, err := loadNoteWatermarksBatchTx(ctx, tx, bookIDs)
	if err != nil {
		return nil, err
	}

	ordered := make([]*Reflection, 0, len(byID))
	for _, id := range ids {
		r, ok := byID[id]
		if !ok {
			continue
		}
		r.Stale = watermarks[r.UserBookID] > r.SourceNotesWatermark
		ordered = append(ordered, r)
	}
	return ordered, nil
}

// LoadActionsByIDsTx loads tenant reflection_actions (including tombstones) in the exact order of ids.
func LoadActionsByIDsTx(ctx context.Context, tx pgx.Tx, ids []string) ([]*ReflectionAction, error) {
	if len(ids) == 0 {
		return nil, nil
	}

	rows, err := tx.Query(ctx,
		`SELECT id::text, user_book_id::text, reflection_id::text, text,
		        is_completed, completed_at, is_user_edited, sort_order,
		        updated_at, deleted_at, sync_seq
		 FROM reflection_actions
		 WHERE id = ANY($1::uuid[])`,
		ids,
	)
	if err != nil {
		return nil, fmt.Errorf("load reflection actions: %w", err)
	}
	defer rows.Close()

	loaded, err := scanActions(rows)
	if err != nil {
		return nil, err
	}

	byID := make(map[string]*ReflectionAction, len(loaded))
	for _, a := range loaded {
		byID[a.ID] = a
	}
	ordered := make([]*ReflectionAction, 0, len(byID))
	for _, id := range ids {
		if a, ok := byID[id]; ok {
			ordered = append(ordered, a)
		}
	}
	return ordered, nil
}

func loadNoteWatermarksBatchTx(ctx context.Context, tx pgx.Tx, bookIDs []string) (map[string]int64, error) {
	rows, err := tx.Query(ctx,
		`SELECT user_book_id::text, COALESCE(MAX(sync_seq), 0)
		 FROM notes
		 WHERE user_book_id = ANY($1::uuid[])
		 GROUP BY user_book_id`,
		bookIDs,
	)
	if err != nil {
		return nil, fmt.Errorf("load book note watermarks: %w", err)
	}
	defer rows.Close()

	out := make(map[string]int64, len(bookIDs))
	for rows.Next() {
		var (
			bookID string
			seq    int64
		)
		if err := rows.Scan(&bookID, &seq); err != nil {
			return nil, fmt.Errorf("scan book note watermark: %w", err)
		}
		out[bookID] = seq
	}
	return out, rows.Err()
}

type validatedUpdateAction struct {
	id              uuid.UUID
	setText         bool
	text            string
	setIsCompleted  bool
	isCompleted     bool
	setCompletedAt  bool
	completedAt     *time.Time
	setIsUserEdited bool
	isUserEdited    bool
	setSortOrder    bool
	sortOrder       int32
}

func validateUpdateActionInput(input *UpdateActionInput) (*validatedUpdateAction, error) {
	if input == nil {
		return nil, fmt.Errorf("%w: update input is required", ErrInvalidInput)
	}
	hasField := input.SetText || input.SetIsCompleted || input.SetCompletedAt || input.SetIsUserEdited || input.SetSortOrder
	if !hasField {
		return nil, fmt.Errorf("%w: update_mask must include at least one field", ErrInvalidInput)
	}

	id, err := parseUUIDv7("id", input.ID)
	if err != nil {
		return nil, err
	}

	out := &validatedUpdateAction{
		id:              id,
		setText:         input.SetText,
		setIsCompleted:  input.SetIsCompleted,
		setCompletedAt:  input.SetCompletedAt,
		completedAt:     utcTimePtr(input.CompletedAt),
		setIsUserEdited: input.SetIsUserEdited,
		setSortOrder:    input.SetSortOrder,
	}

	if input.SetText {
		if input.Text == nil {
			return nil, fmt.Errorf("%w: text cannot be cleared", ErrInvalidInput)
		}
		trimmed := strings.TrimSpace(*input.Text)
		if n := utf8.RuneCountInString(trimmed); n < 1 || n > maxActionTextLength {
			return nil, fmt.Errorf("%w: text must be between 1 and %d characters", ErrInvalidInput, maxActionTextLength)
		}
		out.text = trimmed
	}

	if input.SetIsCompleted {
		if input.IsCompleted == nil {
			return nil, fmt.Errorf("%w: is_completed cannot be cleared", ErrInvalidInput)
		}
		out.isCompleted = *input.IsCompleted
	}

	if input.SetIsUserEdited {
		if input.IsUserEdited == nil {
			return nil, fmt.Errorf("%w: is_user_edited cannot be cleared", ErrInvalidInput)
		}
		out.isUserEdited = *input.IsUserEdited
	}

	if input.SetSortOrder {
		if input.SortOrder == nil {
			return nil, fmt.Errorf("%w: sort_order cannot be cleared", ErrInvalidInput)
		}
		if *input.SortOrder < 0 {
			return nil, fmt.Errorf("%w: sort_order must be non-negative", ErrInvalidInput)
		}
		out.sortOrder = *input.SortOrder
	}

	return out, nil
}

func scanActions(rows pgx.Rows) ([]*ReflectionAction, error) {
	var out []*ReflectionAction
	for rows.Next() {
		a, err := scanActionRow(rows)
		if err != nil {
			return nil, fmt.Errorf("scan reflection action: %w", err)
		}
		out = append(out, a)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate reflection actions: %w", err)
	}
	return out, nil
}

func scanActionRow(row pgx.Row) (*ReflectionAction, error) {
	a := new(ReflectionAction)
	if err := row.Scan(
		&a.ID,
		&a.UserBookID,
		&a.ReflectionID,
		&a.Text,
		&a.IsCompleted,
		&a.CompletedAt,
		&a.IsUserEdited,
		&a.SortOrder,
		&a.UpdatedAt,
		&a.DeletedAt,
		&a.SyncSeq,
	); err != nil {
		return nil, err
	}
	return a, nil
}
