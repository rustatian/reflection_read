package library

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"
	"unicode/utf8"
	"uuid"

	"github.com/jackc/pgx/v5"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/books"
	"github.com/rustatian/reflection_read/backend/internal/db"
)

// ListBooksInput holds query parameters for ListBooks.
type ListBooksInput struct {
	Status string
	Cursor *string
	Limit  int
}

// ListBooksOutput holds paginated active library books and global status tab counts.
type ListBooksOutput struct {
	Counts     Counts
	Items      []*UserBook
	NextCursor *string
}

// AddBookInput holds validated or raw fields for adding a book to the user library.
type AddBookInput struct {
	ID            string
	CatalogBookID *string
	Title         string
	Author        string
	PublishedYear *int32
	PageCount     *int32
	CurrentPage   int32
	Status        string
	Skills        []string
	StartedAt     *time.Time
	FinishedAt    *time.Time
}

// UpdateBookInput holds a FieldMask-scoped partial update to a library book.
type UpdateBookInput struct {
	ID                   string
	SetTitle             bool
	Title                *string
	SetAuthor            bool
	Author               *string
	SetPublishedYear     bool
	PublishedYear        *int32
	SetPageCount         bool
	PageCount            *int32
	SetCurrentPage       bool
	CurrentPage          *int32
	SetStatus            bool
	Status               *string
	SetCustomCoverGCSKey bool
	CustomCoverGCSKey    *string
	SetSkills            bool
	Skills               []string
	SetStartedAt         bool
	StartedAt            *time.Time
	SetFinishedAt        bool
	FinishedAt           *time.Time
}

// ListBooks returns paginated active library books and status counts from one consistent snapshot.
func (s *Service) ListBooks(ctx context.Context, userID uuid.UUID, input *ListBooksInput) (*ListBooksOutput, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if input == nil {
		input = &ListBooksInput{}
	}
	if input.Status != "" && !isValidReadingStatus(input.Status) {
		return nil, fmt.Errorf("%w: unsupported reading status", ErrInvalidInput)
	}

	limit := cmp.Or(input.Limit, defaultPageLimit)
	if limit < 1 || limit > maxPageLimit {
		return nil, fmt.Errorf("%w: limit must be between 1 and %d", ErrInvalidInput, maxPageLimit)
	}

	var (
		hasCursor bool
		curTime   time.Time
		curID     string
	)
	if input.Cursor != nil && *input.Cursor != "" {
		var err error
		curTime, curID, err = decodeTimeIDCursor(*input.Cursor)
		if err != nil {
			return nil, err
		}
		hasCursor = true
	}

	now := s.now().UTC()
	var (
		counts     Counts
		items      []*UserBook
		nextCursor *string
	)

	err := db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		var err error
		counts, err = loadLibraryCountsTx(ctx, tx)
		if err != nil {
			return err
		}

		args := make([]any, 0, 4)
		where := []string{"deleted_at IS NULL"}
		if input.Status != "" {
			args = append(args, input.Status)
			where = append(where, fmt.Sprintf("status = $%d", len(args)))
		}
		if hasCursor {
			args = append(args, curTime, curID)
			where = append(where, fmt.Sprintf("(updated_at < $%d OR (updated_at = $%d AND id < $%d::uuid))", len(args)-1, len(args)-1, len(args)))
		}
		args = append(args, limit+1)
		query := fmt.Sprintf(
			`SELECT id::text, updated_at
			 FROM user_books
			 WHERE %s
			 ORDER BY updated_at DESC, id DESC
			 LIMIT $%d`,
			strings.Join(where, " AND "),
			len(args),
		)

		rows, err := tx.Query(ctx, query, args...)
		if err != nil {
			return fmt.Errorf("list library book ids: %w", err)
		}
		defer rows.Close()

		type idRow struct {
			id        string
			updatedAt time.Time
		}
		matched := make([]idRow, 0, limit+1)
		for rows.Next() {
			var r idRow
			if err := rows.Scan(&r.id, &r.updatedAt); err != nil {
				return fmt.Errorf("scan library book id: %w", err)
			}
			matched = append(matched, r)
		}
		if err := rows.Err(); err != nil {
			return fmt.Errorf("iterate library book ids: %w", err)
		}

		if len(matched) > limit {
			matched = matched[:limit]
			last := matched[len(matched)-1]
			nextCursor = new(encodeTimeIDCursor(last.updatedAt, last.id))
		}
		if len(matched) == 0 {
			return nil
		}

		ids := make([]string, 0, len(matched))
		for _, r := range matched {
			ids = append(ids, r.id)
		}
		items, err = LoadBooksByIDsTx(ctx, tx, ids, false)
		return err
	})
	if err != nil {
		return nil, err
	}

	for _, b := range items {
		s.signBookCoverIfPresent(ctx, b, now)
	}
	return &ListBooksOutput{
		Counts:     counts,
		Items:      items,
		NextCursor: nextCursor,
	}, nil
}

// AddBook creates a tenant book with a client UUIDv7 ID, caches the catalog cover when catalog_book_id is set, and honors idempotency-key.
func (s *Service) AddBook(ctx context.Context, userID uuid.UUID, input *AddBookInput, idem *IdempotencyMeta) (*UserBook, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}

	validated, err := validateAddBookInput(input)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	cached, hit, err := peekIdempotency[UserBook](ctx, s, userID, idem, now)
	if err != nil {
		return nil, err
	}
	if hit {
		s.signBookCoverIfPresent(ctx, cached, now)
		return cached, nil
	}

	// Cache the catalog cover outside the database transaction so external HTTP and GCS calls do not hold DB locks.
	if validated.catalogBookID != nil && s.coverEnsurer != nil {
		if _, coverErr := s.coverEnsurer.EnsureCatalogCover(ctx, *validated.catalogBookID); coverErr != nil {
			if errors.Is(coverErr, books.ErrCatalogBookNotFound) {
				return nil, ErrNotFound
			}
			s.logger.WarnContext(ctx, "catalog cover caching failed; continuing with fallback", slog.String("error", coverErr.Error()))
		}
	}

	var catalogIDStr *string
	if validated.catalogBookID != nil {
		catalogIDStr = new(validated.catalogBookID.String())
	}

	book, _, err := runIdempotentTx(ctx, s, userID, idem, now, func(tx pgx.Tx) (*UserBook, error) {
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_books (
			     id, user_id, catalog_book_id, title, author,
			     published_year, page_count, current_page, status,
			     started_at, finished_at
			 ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)`,
			validated.id.String(),
			userID.String(),
			catalogIDStr,
			validated.title,
			validated.author,
			validated.publishedYear,
			validated.pageCount,
			validated.currentPage,
			validated.status,
			validated.startedAt,
			validated.finishedAt,
		); err != nil {
			if isPGCode(err, pgUniqueViolationCode) {
				return nil, ErrAlreadyExists
			}
			if isPGCode(err, pgForeignKeyViolationCode) {
				return nil, ErrNotFound
			}
			return nil, fmt.Errorf("insert library book: %w", err)
		}

		if len(validated.skills) > 0 {
			if err := replaceBookSkillsTx(ctx, tx, userID, validated.id.String(), validated.skills, now); err != nil {
				return nil, err
			}
		}

		loaded, err := LoadBooksByIDsTx(ctx, tx, []string{validated.id.String()}, false)
		if err != nil {
			return nil, err
		}
		if len(loaded) == 0 {
			return nil, ErrNotFound
		}
		return loaded[0], nil
	})
	if err != nil {
		return nil, err
	}

	s.signBookCoverIfPresent(ctx, book, now)
	return book, nil
}

// GetBook loads one active library book with its skills, note count, and resolved cover URL.
func (s *Service) GetBook(ctx context.Context, userID uuid.UUID, rawBookID string) (*UserBook, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	bookID, err := parseUUIDv7("id", rawBookID)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	var book *UserBook
	err = db.WithTenantSnapshotTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		loaded, loadErr := LoadBooksByIDsTx(ctx, tx, []string{bookID.String()}, false)
		if loadErr != nil {
			return loadErr
		}
		if len(loaded) == 0 {
			return ErrNotFound
		}
		book = loaded[0]
		return nil
	})
	if err != nil {
		return nil, err
	}

	s.signBookCoverIfPresent(ctx, book, now)
	return book, nil
}

// UpdateBook applies a FieldMask-scoped update to an active library book and advances sync_seq.
func (s *Service) UpdateBook(ctx context.Context, userID uuid.UUID, input *UpdateBookInput, idem *IdempotencyMeta) (*UserBook, error) {
	if s.pool == nil {
		return nil, errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}

	validated, err := validateUpdateBookInput(userID, input)
	if err != nil {
		return nil, err
	}

	now := s.now().UTC()
	book, _, err := runIdempotentTx(ctx, s, userID, idem, now, func(tx pgx.Tx) (*UserBook, error) {
		if err := applyBookColumnUpdatesTx(ctx, tx, validated); err != nil {
			return nil, err
		}
		if validated.setSkills {
			if err := replaceBookSkillsTx(ctx, tx, userID, validated.id.String(), validated.skills, now); err != nil {
				return nil, err
			}
		}

		loaded, err := LoadBooksByIDsTx(ctx, tx, []string{validated.id.String()}, false)
		if err != nil {
			return nil, err
		}
		if len(loaded) == 0 {
			return nil, ErrNotFound
		}
		return loaded[0], nil
	})
	if err != nil {
		return nil, err
	}

	s.signBookCoverIfPresent(ctx, book, now)
	return book, nil
}

// DeleteBook soft-deletes an active library book and its active notes, reflections, and actions.
func (s *Service) DeleteBook(ctx context.Context, userID uuid.UUID, rawBookID string, idem *IdempotencyMeta) error {
	if s.pool == nil {
		return errors.New("library database pool is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return err
	}
	bookID, err := parseUUIDv7("id", rawBookID)
	if err != nil {
		return err
	}

	now := s.now().UTC()
	_, _, err = runIdempotentTx(ctx, s, userID, idem, now, func(tx pgx.Tx) (*struct{}, error) {
		tag, err := tx.Exec(ctx,
			`UPDATE user_books
			 SET deleted_at = $2
			 WHERE id = $1 AND deleted_at IS NULL`,
			bookID.String(), now,
		)
		if err != nil {
			return nil, fmt.Errorf("soft-delete library book: %w", err)
		}
		if tag.RowsAffected() == 0 {
			return nil, ErrNotFound
		}

		childTables := []string{"notes", "reflections", "reflection_actions"}
		for _, tbl := range childTables {
			if _, err := tx.Exec(ctx,
				"UPDATE "+tbl+" SET deleted_at = $2 WHERE user_book_id = $1 AND deleted_at IS NULL",
				bookID.String(), now,
			); err != nil {
				return nil, fmt.Errorf("soft-delete %s for book: %w", tbl, err)
			}
		}

		return &struct{}{}, nil
	})
	return err
}

// InitBookCoverUpload validates cover image parameters and mints a 5-minute V4 Signed PUT URL under users/{user_id}/covers/.
func (s *Service) InitBookCoverUpload(
	ctx context.Context,
	userID uuid.UUID,
	rawBookID, contentType string,
	sizeBytes int64,
	idem *IdempotencyMeta,
) (*SignedUpload, error) {
	if s.pool == nil || s.media == nil {
		return nil, errors.New("book cover upload storage is not configured")
	}
	if err := validateIdempotencyMeta(idem); err != nil {
		return nil, err
	}

	bookID, err := parseUUIDv7("user_book_id", rawBookID)
	if err != nil {
		return nil, err
	}
	normalizedType := strings.ToLower(strings.TrimSpace(contentType))
	ext, ok := imageExtension(normalizedType)
	if !ok {
		return nil, fmt.Errorf("%w: content_type must be image/jpeg, image/png, or image/webp", ErrInvalidInput)
	}
	if sizeBytes < 1 || sizeBytes > MaxCoverSizeBytes {
		return nil, fmt.Errorf("%w: size_bytes must be between 1 and %d", ErrInvalidInput, MaxCoverSizeBytes)
	}

	now := s.now().UTC()
	cached, hit, err := peekIdempotency[SignedUpload](ctx, s, userID, idem, now)
	if err != nil {
		return nil, err
	}
	if hit {
		return cached, nil
	}

	if err := db.WithTenantTx(ctx, s.pool, userID, func(tx pgx.Tx) error {
		return requireActiveBookTx(ctx, tx, bookID.String())
	}); err != nil {
		return nil, err
	}

	expiresAt := now.Add(DefaultCoverUploadTTL)
	objectKey := fmt.Sprintf("users/%s/covers/%s%s", userID.String(), uuid.NewV7().String(), ext)

	uploadURL, headers, err := s.media.SignPutURL(ctx, objectKey, normalizedType, MaxCoverSizeBytes, expiresAt)
	if err != nil {
		return nil, fmt.Errorf("sign book cover upload url: %w", err)
	}

	signed := &SignedUpload{
		ObjectKey:     objectKey,
		UploadURL:     uploadURL,
		UploadHeaders: headers,
		ExpiresAt:     expiresAt,
		MaxBytes:      MaxCoverSizeBytes,
	}

	if idem == nil || idem.Key == "" {
		return signed, nil
	}
	stored, _, err := runIdempotentTx(ctx, s, userID, idem, now, func(tx pgx.Tx) (*SignedUpload, error) {
		if err := requireActiveBookTx(ctx, tx, bookID.String()); err != nil {
			return nil, err
		}
		return signed, nil
	})
	if err != nil {
		return nil, err
	}
	return stored, nil
}

// LoadBooksByIDsTx loads tenant books, their active skills, and active note counts in the exact order of ids.
func LoadBooksByIDsTx(
	ctx context.Context,
	tx pgx.Tx,
	ids []string,
	includeDeleted bool,
) ([]*UserBook, error) {
	if len(ids) == 0 {
		return nil, nil
	}

	whereDeleted := "AND ub.deleted_at IS NULL"
	if includeDeleted {
		whereDeleted = ""
	}

	rows, err := tx.Query(ctx,
		`SELECT ub.id::text, ub.catalog_book_id::text, ub.title, ub.author,
		        ub.published_year, ub.page_count, ub.current_page, ub.status,
		        ub.custom_cover_gcs_key, bc.cover_gcs_key, bc.source_cover_url,
		        ub.started_at, ub.finished_at, ub.created_at, ub.updated_at,
		        ub.deleted_at, ub.sync_seq
		 FROM user_books ub
		 LEFT JOIN books_catalog bc ON bc.id = ub.catalog_book_id
		 WHERE ub.id = ANY($1::uuid[]) `+whereDeleted,
		ids,
	)
	if err != nil {
		return nil, fmt.Errorf("load library books: %w", err)
	}
	defer rows.Close()

	byID := make(map[string]*UserBook, len(ids))
	for rows.Next() {
		b := new(UserBook)
		var publishedYear *int16
		if err := rows.Scan(
			&b.ID,
			&b.CatalogBookID,
			&b.Title,
			&b.Author,
			&publishedYear,
			&b.PageCount,
			&b.CurrentPage,
			&b.Status,
			&b.CustomCoverGCSKey,
			&b.CatalogCoverGCSKey,
			&b.SourceCoverURL,
			&b.StartedAt,
			&b.FinishedAt,
			&b.CreatedAt,
			&b.UpdatedAt,
			&b.DeletedAt,
			&b.SyncSeq,
		); err != nil {
			return nil, fmt.Errorf("scan library book: %w", err)
		}
		if publishedYear != nil {
			b.PublishedYear = new(int32(*publishedYear))
		}
		b.ProgressPercent = computeProgressPercent(b.Status, b.PageCount, b.CurrentPage)
		byID[b.ID] = b
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate library books: %w", err)
	}
	if len(byID) == 0 {
		return nil, nil
	}

	if err := loadBookSkillsBatchTx(ctx, tx, ids, byID); err != nil {
		return nil, err
	}
	if err := loadBookNoteCountsBatchTx(ctx, tx, ids, byID); err != nil {
		return nil, err
	}

	ordered := make([]*UserBook, 0, len(byID))
	for _, id := range ids {
		if b, ok := byID[id]; ok {
			ordered = append(ordered, b)
		}
	}
	return ordered, nil
}

// LoadSkillsByIDsTx loads tenant user_skills rows (including tombstones) in the exact order of ids.
func LoadSkillsByIDsTx(ctx context.Context, tx pgx.Tx, ids []string) ([]*auth.UserSkill, error) {
	if len(ids) == 0 {
		return nil, nil
	}

	rows, err := tx.Query(ctx,
		`SELECT id::text, name, updated_at, deleted_at, sync_seq
		 FROM user_skills
		 WHERE id = ANY($1::uuid[])`,
		ids,
	)
	if err != nil {
		return nil, fmt.Errorf("load user skills: %w", err)
	}
	defer rows.Close()

	byID := make(map[string]*auth.UserSkill, len(ids))
	for rows.Next() {
		sk := new(auth.UserSkill)
		if err := rows.Scan(&sk.ID, &sk.Name, &sk.UpdatedAt, &sk.DeletedAt, &sk.SyncSeq); err != nil {
			return nil, fmt.Errorf("scan user skill: %w", err)
		}
		byID[sk.ID] = sk
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate user skills: %w", err)
	}

	ordered := make([]*auth.UserSkill, 0, len(byID))
	for _, id := range ids {
		if sk, ok := byID[id]; ok {
			ordered = append(ordered, sk)
		}
	}
	return ordered, nil
}

func loadBookSkillsBatchTx(ctx context.Context, tx pgx.Tx, bookIDs []string, byID map[string]*UserBook) error {
	rows, err := tx.Query(ctx,
		`SELECT ubs.user_book_id::text, us.id::text, us.name, us.updated_at, us.deleted_at, us.sync_seq
		 FROM user_book_skills ubs
		 JOIN user_skills us ON us.id = ubs.user_skill_id
		 WHERE ubs.user_book_id = ANY($1::uuid[]) AND us.deleted_at IS NULL
		 ORDER BY ubs.created_at ASC, us.name ASC`,
		bookIDs,
	)
	if err != nil {
		return fmt.Errorf("load book skills: %w", err)
	}
	defer rows.Close()

	for rows.Next() {
		var (
			bookID string
			sk     auth.UserSkill
		)
		if err := rows.Scan(&bookID, &sk.ID, &sk.Name, &sk.UpdatedAt, &sk.DeletedAt, &sk.SyncSeq); err != nil {
			return fmt.Errorf("scan book skill: %w", err)
		}
		if b, ok := byID[bookID]; ok {
			b.Skills = append(b.Skills, sk)
		}
	}
	return rows.Err()
}

func loadBookNoteCountsBatchTx(ctx context.Context, tx pgx.Tx, bookIDs []string, byID map[string]*UserBook) error {
	rows, err := tx.Query(ctx,
		`SELECT user_book_id::text, count(*)::integer
		 FROM notes
		 WHERE user_book_id = ANY($1::uuid[]) AND deleted_at IS NULL
		 GROUP BY user_book_id`,
		bookIDs,
	)
	if err != nil {
		return fmt.Errorf("load book note counts: %w", err)
	}
	defer rows.Close()

	for rows.Next() {
		var (
			bookID string
			count  int32
		)
		if err := rows.Scan(&bookID, &count); err != nil {
			return fmt.Errorf("scan book note count: %w", err)
		}
		if b, ok := byID[bookID]; ok {
			b.NotesCount = count
		}
	}
	return rows.Err()
}

func loadLibraryCountsTx(ctx context.Context, tx pgx.Tx) (Counts, error) {
	var counts Counts
	err := tx.QueryRow(ctx,
		`SELECT
		     count(*) FILTER (WHERE status = 'reading')::integer,
		     count(*) FILTER (WHERE status = 'read')::integer,
		     count(*) FILTER (WHERE status = 'want_to_read')::integer,
		     count(*)::integer
		 FROM user_books
		 WHERE deleted_at IS NULL`,
	).Scan(&counts.Reading, &counts.Read, &counts.WantToRead, &counts.All)
	if err != nil {
		return Counts{}, fmt.Errorf("load library counts: %w", err)
	}
	return counts, nil
}

type validatedAddBook struct {
	id            uuid.UUID
	catalogBookID *uuid.UUID
	title         string
	author        string
	publishedYear *int16
	pageCount     *int32
	currentPage   int32
	status        string
	skills        []string
	startedAt     *time.Time
	finishedAt    *time.Time
}

func validateAddBookInput(input *AddBookInput) (*validatedAddBook, error) {
	if input == nil {
		return nil, fmt.Errorf("%w: book input is required", ErrInvalidInput)
	}
	id, err := parseUUIDv7("id", input.ID)
	if err != nil {
		return nil, err
	}

	var catalogID *uuid.UUID
	if input.CatalogBookID != nil && strings.TrimSpace(*input.CatalogBookID) != "" {
		uid, parseErr := uuid.Parse(strings.TrimSpace(*input.CatalogBookID))
		if parseErr != nil || uid == uuid.Nil() {
			return nil, fmt.Errorf("%w: catalog_book_id must be a valid UUID", ErrInvalidInput)
		}
		catalogID = new(uid)
	}

	title := strings.TrimSpace(input.Title)
	if n := utf8.RuneCountInString(title); n < 1 || n > maxBookTitleLength {
		return nil, fmt.Errorf("%w: title must be between 1 and %d characters", ErrInvalidInput, maxBookTitleLength)
	}
	author := strings.TrimSpace(input.Author)
	if n := utf8.RuneCountInString(author); n < 1 || n > maxBookAuthorLength {
		return nil, fmt.Errorf("%w: author must be between 1 and %d characters", ErrInvalidInput, maxBookAuthorLength)
	}

	var publishedYear *int16
	if input.PublishedYear != nil {
		if *input.PublishedYear < minPublishedYear || *input.PublishedYear > maxPublishedYear {
			return nil, fmt.Errorf("%w: published_year must be between %d and %d", ErrInvalidInput, minPublishedYear, maxPublishedYear)
		}
		publishedYear = new(int16(*input.PublishedYear))
	}

	var pageCount *int32
	if input.PageCount != nil {
		if *input.PageCount < 1 {
			return nil, fmt.Errorf("%w: page_count must be at least 1", ErrInvalidInput)
		}
		pageCount = new(*input.PageCount)
	}
	if input.CurrentPage < 0 {
		return nil, fmt.Errorf("%w: current_page must be non-negative", ErrInvalidInput)
	}
	if !isValidReadingStatus(input.Status) {
		return nil, fmt.Errorf("%w: status must be reading, read, or want_to_read", ErrInvalidInput)
	}

	skills, err := normalizeSkillList(input.Skills)
	if err != nil {
		return nil, err
	}

	return &validatedAddBook{
		id:            id,
		catalogBookID: catalogID,
		title:         title,
		author:        author,
		publishedYear: publishedYear,
		pageCount:     pageCount,
		currentPage:   input.CurrentPage,
		status:        input.Status,
		skills:        skills,
		startedAt:     utcTimePtr(input.StartedAt),
		finishedAt:    utcTimePtr(input.FinishedAt),
	}, nil
}

type validatedUpdateBook struct {
	id                   uuid.UUID
	setTitle             bool
	title                string
	setAuthor            bool
	author               string
	setPublishedYear     bool
	publishedYear        *int16
	setPageCount         bool
	pageCount            *int32
	setCurrentPage       bool
	currentPage          int32
	setStatus            bool
	status               string
	setCustomCoverGCSKey bool
	customCoverGCSKey    *string
	setSkills            bool
	skills               []string
	setStartedAt         bool
	startedAt            *time.Time
	setFinishedAt        bool
	finishedAt           *time.Time
}

func validateUpdateBookInput(userID uuid.UUID, input *UpdateBookInput) (*validatedUpdateBook, error) {
	if input == nil {
		return nil, fmt.Errorf("%w: update input is required", ErrInvalidInput)
	}
	hasField := input.SetTitle || input.SetAuthor || input.SetPublishedYear || input.SetPageCount ||
		input.SetCurrentPage || input.SetStatus || input.SetCustomCoverGCSKey ||
		input.SetSkills || input.SetStartedAt || input.SetFinishedAt
	if !hasField {
		return nil, fmt.Errorf("%w: update_mask must include at least one field", ErrInvalidInput)
	}

	id, err := parseUUIDv7("id", input.ID)
	if err != nil {
		return nil, err
	}

	out := &validatedUpdateBook{
		id:                   id,
		setTitle:             input.SetTitle,
		setAuthor:            input.SetAuthor,
		setPublishedYear:     input.SetPublishedYear,
		setPageCount:         input.SetPageCount,
		setCurrentPage:       input.SetCurrentPage,
		setStatus:            input.SetStatus,
		setCustomCoverGCSKey: input.SetCustomCoverGCSKey,
		setSkills:            input.SetSkills,
		setStartedAt:         input.SetStartedAt,
		startedAt:            utcTimePtr(input.StartedAt),
		setFinishedAt:        input.SetFinishedAt,
		finishedAt:           utcTimePtr(input.FinishedAt),
	}

	if input.SetTitle {
		if input.Title == nil {
			return nil, fmt.Errorf("%w: title cannot be cleared", ErrInvalidInput)
		}
		trimmed := strings.TrimSpace(*input.Title)
		if n := utf8.RuneCountInString(trimmed); n < 1 || n > maxBookTitleLength {
			return nil, fmt.Errorf("%w: title must be between 1 and %d characters", ErrInvalidInput, maxBookTitleLength)
		}
		out.title = trimmed
	}

	if input.SetAuthor {
		if input.Author == nil {
			return nil, fmt.Errorf("%w: author cannot be cleared", ErrInvalidInput)
		}
		trimmed := strings.TrimSpace(*input.Author)
		if n := utf8.RuneCountInString(trimmed); n < 1 || n > maxBookAuthorLength {
			return nil, fmt.Errorf("%w: author must be between 1 and %d characters", ErrInvalidInput, maxBookAuthorLength)
		}
		out.author = trimmed
	}

	if input.SetPublishedYear && input.PublishedYear != nil {
		if *input.PublishedYear < minPublishedYear || *input.PublishedYear > maxPublishedYear {
			return nil, fmt.Errorf("%w: published_year must be between %d and %d", ErrInvalidInput, minPublishedYear, maxPublishedYear)
		}
		out.publishedYear = new(int16(*input.PublishedYear))
	}

	if input.SetPageCount && input.PageCount != nil {
		if *input.PageCount < 1 {
			return nil, fmt.Errorf("%w: page_count must be at least 1", ErrInvalidInput)
		}
		out.pageCount = new(*input.PageCount)
	}

	if input.SetCurrentPage {
		if input.CurrentPage == nil {
			return nil, fmt.Errorf("%w: current_page cannot be cleared", ErrInvalidInput)
		}
		if *input.CurrentPage < 0 {
			return nil, fmt.Errorf("%w: current_page must be non-negative", ErrInvalidInput)
		}
		out.currentPage = *input.CurrentPage
	}

	if input.SetStatus {
		if input.Status == nil || !isValidReadingStatus(*input.Status) {
			return nil, fmt.Errorf("%w: status must be reading, read, or want_to_read", ErrInvalidInput)
		}
		out.status = *input.Status
	}

	if input.SetCustomCoverGCSKey && input.CustomCoverGCSKey != nil {
		key := *input.CustomCoverGCSKey
		if !isValidCoverKey(userID, key) {
			return nil, fmt.Errorf("%w: custom_cover_gcs_key must belong to this user's covers prefix", ErrInvalidInput)
		}
		out.customCoverGCSKey = new(key)
	}

	if input.SetSkills {
		skills, skillErr := normalizeSkillList(input.Skills)
		if skillErr != nil {
			return nil, skillErr
		}
		out.skills = skills
	}

	return out, nil
}

func applyBookColumnUpdatesTx(ctx context.Context, tx pgx.Tx, u *validatedUpdateBook) error {
	setClauses := make([]string, 0, 9)
	args := []any{u.id.String()}

	if u.setTitle {
		args = append(args, u.title)
		setClauses = append(setClauses, fmt.Sprintf("title = $%d", len(args)))
	}
	if u.setAuthor {
		args = append(args, u.author)
		setClauses = append(setClauses, fmt.Sprintf("author = $%d", len(args)))
	}
	if u.setPublishedYear {
		args = append(args, u.publishedYear)
		setClauses = append(setClauses, fmt.Sprintf("published_year = $%d", len(args)))
	}
	if u.setPageCount {
		args = append(args, u.pageCount)
		setClauses = append(setClauses, fmt.Sprintf("page_count = $%d", len(args)))
	}
	if u.setCurrentPage {
		args = append(args, u.currentPage)
		setClauses = append(setClauses, fmt.Sprintf("current_page = $%d", len(args)))
	}
	if u.setStatus {
		args = append(args, u.status)
		setClauses = append(setClauses, fmt.Sprintf("status = $%d", len(args)))
	}
	if u.setCustomCoverGCSKey {
		args = append(args, u.customCoverGCSKey)
		setClauses = append(setClauses, fmt.Sprintf("custom_cover_gcs_key = $%d", len(args)))
	}
	if u.setStartedAt {
		args = append(args, u.startedAt)
		setClauses = append(setClauses, fmt.Sprintf("started_at = $%d", len(args)))
	}
	if u.setFinishedAt {
		args = append(args, u.finishedAt)
		setClauses = append(setClauses, fmt.Sprintf("finished_at = $%d", len(args)))
	}
	if len(setClauses) == 0 {
		setClauses = append(setClauses, "updated_at = now()")
	}

	query := "UPDATE user_books SET " + strings.Join(setClauses, ", ") + " WHERE id = $1 AND deleted_at IS NULL"
	tag, err := tx.Exec(ctx, query, args...)
	if err != nil {
		return fmt.Errorf("update library book: %w", err)
	}
	if tag.RowsAffected() == 0 {
		return ErrNotFound
	}
	return nil
}

func replaceBookSkillsTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, bookID string, skillNames []string, now time.Time) error {
	skillIDs := make([]string, 0, len(skillNames))
	for _, name := range skillNames {
		skillID, err := ensureUserSkillTx(ctx, tx, userID, name)
		if err != nil {
			return err
		}
		skillIDs = append(skillIDs, skillID)
	}

	if _, err := tx.Exec(ctx, "DELETE FROM user_book_skills WHERE user_book_id = $1", bookID); err != nil {
		return fmt.Errorf("clear book skills: %w", err)
	}

	for i, skillID := range skillIDs {
		// Stagger created_at by 1 microsecond so ORDER BY created_at ASC preserves client-supplied order.
		createdAt := now.Add(time.Duration(i) * time.Microsecond)
		if _, err := tx.Exec(ctx,
			`INSERT INTO user_book_skills (user_id, user_book_id, user_skill_id, created_at)
			 VALUES ($1, $2, $3, $4)`,
			userID.String(), bookID, skillID, createdAt,
		); err != nil {
			return fmt.Errorf("insert book skill: %w", err)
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

	err = tx.QueryRow(ctx,
		`INSERT INTO user_skills (id, user_id, name)
		 VALUES ($1, $2, $3)
		 ON CONFLICT (user_id, lower(name)) WHERE deleted_at IS NULL DO NOTHING
		 RETURNING id::text`,
		uuid.NewV7().String(), userID.String(), name,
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

func normalizeSkillList(rawSkills []string) ([]string, error) {
	if len(rawSkills) > maxBookSkills {
		return nil, fmt.Errorf("%w: skills must contain at most %d items", ErrInvalidInput, maxBookSkills)
	}
	seen := make(map[string]struct{}, len(rawSkills))
	normalized := make([]string, 0, len(rawSkills))
	for _, raw := range rawSkills {
		trimmed := strings.TrimSpace(raw)
		n := utf8.RuneCountInString(trimmed)
		if n < 1 || n > maxSkillNameLength {
			return nil, fmt.Errorf("%w: each skill must be between 1 and %d characters", ErrInvalidInput, maxSkillNameLength)
		}
		lower := strings.ToLower(trimmed)
		if _, dup := seen[lower]; dup {
			continue
		}
		seen[lower] = struct{}{}
		normalized = append(normalized, trimmed)
	}
	return normalized, nil
}

func isValidReadingStatus(status string) bool {
	switch status {
	case "reading", "read", "want_to_read":
		return true
	default:
		return false
	}
}

func imageExtension(contentType string) (string, bool) {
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

func isValidCoverKey(userID uuid.UUID, key string) bool {
	if len(key) > maxCoverGCSKeyLength {
		return false
	}
	prefix := "users/" + userID.String() + "/covers/"
	fileName, ok := strings.CutPrefix(key, prefix)
	if !ok || fileName == "" || strings.Contains(fileName, "/") || strings.Contains(fileName, "..") {
		return false
	}
	if strings.ContainsAny(fileName, " \t\r\n\\") {
		return false
	}
	stem, ext, found := strings.CutLast(fileName, ".")
	if !found || stem == "" || ext == "" {
		return false
	}
	switch strings.ToLower(ext) {
	case "jpg", "png", "webp":
		return true
	default:
		return false
	}
}

func utcTimePtr(t *time.Time) *time.Time {
	if t == nil {
		return nil
	}
	return new(t.UTC())
}
