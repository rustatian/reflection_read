package tasks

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
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/genai"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/media"
)

const (
	audioMIMEType          = "audio/mp4"
	maxTranscriptRunes     = 20000
	failedUploadErrMessage = "audio upload missing or exceeds 2 MB limit"
	failedRetryErrMessage  = "transcription failed after retries"
)

// TranscribeTaskPayload is the JSON request body delivered by Cloud Tasks to POST /internal/tasks/transcribe.
type TranscribeTaskPayload struct {
	UserID         string `json:"user_id"`
	NoteID         string `json:"note_id"`
	IdempotencyKey string `json:"idempotency_key"`
}

// TranscribeInput holds zero-copy GCS URI and book context for Gemini audio transcription.
type TranscribeInput struct {
	AudioGCSURI string
	BookTitle   string
	BookAuthor  string
}

// TranscribeResult holds the cleaned transcript and token/cost accounting returned by Gemini.
type TranscribeResult struct {
	Transcript   string
	Model        string
	InputTokens  int32
	OutputTokens int32
	CostMicros   int64
}

// Transcriber transcribes a private GCS M4A recording without downloading audio bytes into Cloud Run.
type Transcriber interface {
	Transcribe(ctx context.Context, input *TranscribeInput) (*TranscribeResult, error)
}

// ObjectInspector reads GCS bucket metadata and object byte sizes over gRPC.
type ObjectInspector interface {
	Bucket() string
	ObjectSize(ctx context.Context, objectKey string) (int64, error)
}

// Transcribe passes a zero-copy gs:// URI and book title/author context to Gemini and returns transcript and usage.
func (g *GeminiClient) Transcribe(ctx context.Context, input *TranscribeInput) (*TranscribeResult, error) {
	if input == nil || !strings.HasPrefix(input.AudioGCSURI, "gs://") {
		return nil, errors.New("valid gs:// audio uri is required")
	}

	var prompt strings.Builder
	prompt.WriteString("Transcribe this reader's voice note accurately into clean text.\n")
	prompt.WriteString("Keep the speaker's original language, add natural punctuation, and output only the transcript text without commentary or timestamps.\n")
	if title := strings.TrimSpace(input.BookTitle); title != "" {
		prompt.WriteString("Book title: ")
		prompt.WriteString(title)
		prompt.WriteString("\n")
	}
	if author := strings.TrimSpace(input.BookAuthor); author != "" {
		prompt.WriteString("Book author: ")
		prompt.WriteString(author)
		prompt.WriteString("\n")
	}

	content := genai.NewContentFromParts(
		[]*genai.Part{
			genai.NewPartFromText(prompt.String()),
			genai.NewPartFromURI(input.AudioGCSURI, audioMIMEType),
		},
		genai.RoleUser,
	)

	resp, err := g.client.Models.GenerateContent(
		ctx,
		g.model,
		[]*genai.Content{content},
		&genai.GenerateContentConfig{
			Temperature:    new(float32(0.0)),
			ThinkingConfig: &genai.ThinkingConfig{ThinkingBudget: new(int32(0))},
		},
	)
	if err != nil {
		return nil, fmt.Errorf("gemini transcribe audio: %w", err)
	}

	transcript := truncateRunes(strings.TrimSpace(resp.Text()), maxTranscriptRunes)
	if transcript == "" {
		return nil, errors.New("gemini returned empty transcript")
	}

	usage := g.usageFromResponse(resp)
	return &TranscribeResult{
		Transcript:   transcript,
		Model:        g.model,
		InputTokens:  usage.inputTokens,
		OutputTokens: usage.outputTokens,
		CostMicros:   usage.costMicros,
	}, nil
}

// TranscribeWorkerConfig wires dependencies for executing voice note transcription Cloud Tasks.
type TranscribeWorkerConfig struct {
	Pool                   *pgxpool.Pool
	Objects                ObjectInspector
	Transcriber            Transcriber
	EnvelopeCipher         *envelope.Cipher
	MaxRetries             int
	DailyAICostLimitMicros int64
	Now                    func() time.Time
	Logger                 *slog.Logger
}

// TranscribeWorker executes zero-copy voice note transcription jobs with idempotent DB and usage_ledger updates.
type TranscribeWorker struct {
	pool                 *pgxpool.Pool
	objects              ObjectInspector
	transcriber          Transcriber
	envelopeCipher       *envelope.Cipher
	maxRetries           int
	dailyCostLimitMicros int64
	now                  func() time.Time
	logger               *slog.Logger
}

// NewTranscribeWorker constructs a TranscribeWorker with safe defaults.
func NewTranscribeWorker(cfg *TranscribeWorkerConfig) *TranscribeWorker {
	if cfg == nil {
		cfg = &TranscribeWorkerConfig{}
	}
	maxRetries := cfg.MaxRetries
	if maxRetries <= 0 {
		maxRetries = DefaultMaxTaskRetries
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

	return &TranscribeWorker{
		pool:                 cfg.Pool,
		objects:              cfg.Objects,
		transcriber:          cfg.Transcriber,
		envelopeCipher:       cfg.EnvelopeCipher,
		maxRetries:           maxRetries,
		dailyCostLimitMicros: dailyLimit,
		now:                  nowFn,
		logger:               logger,
	}
}

type loadedTranscribeNote struct {
	kind           string
	audioGCSKey    *string
	audioDuration  int32
	status         *string
	bookTitle      string
	bookAuthor     string
	hasAIConsent   bool
	alreadyBilled  bool
	missingOrStale bool
}

type transcribeTaskIDs struct {
	userID uuid.UUID
	noteID uuid.UUID
}

type persistTranscriptInput struct {
	ids            transcribeTaskIDs
	idempotencyKey string
	model          string
	transcript     string
	audioDuration  int32
	realSize       int64
	inputTokens    int32
	outputTokens   int32
	costMicros     int64
}

// Handle processes one Cloud Tasks voice transcription delivery idempotently.
func (w *TranscribeWorker) Handle(ctx context.Context, payload *TranscribeTaskPayload, retryCount int) error {
	if w.pool == nil || w.objects == nil || w.transcriber == nil {
		return errors.New("transcribe worker dependencies are not configured")
	}
	ids, err := parseTranscribePayload(payload)
	if err != nil {
		return fmt.Errorf("%w: %w", ErrInvalidTask, err)
	}

	err = w.processTranscribe(ctx, ids, payload.IdempotencyKey, retryCount)
	if err != nil && !errors.Is(err, ErrInvalidTask) && retryCount >= w.maxRetries {
		w.markFailedBestEffort(ctx, ids.userID, ids.noteID, failedRetryErrMessage)
	}
	return err
}

func (w *TranscribeWorker) processTranscribe(ctx context.Context, ids transcribeTaskIDs, idempotencyKey string, retryCount int) error {
	loaded, err := w.loadNoteForTranscribe(ctx, ids.userID, ids.noteID, idempotencyKey)
	if err != nil {
		return err
	}
	if loaded.missingOrStale || loaded.alreadyBilled {
		return nil
	}
	if loaded.status != nil && *loaded.status == "ready" {
		return nil
	}
	if !loaded.hasAIConsent {
		w.markFailedBestEffort(ctx, ids.userID, ids.noteID, "AI consent withdrawn")
		return fmt.Errorf("%w: ai consent is required for transcription", ErrInvalidTask)
	}
	if loaded.kind != "voice" || loaded.audioGCSKey == nil || *loaded.audioGCSKey == "" {
		return fmt.Errorf("%w: note is not eligible for transcription", ErrInvalidTask)
	}

	// Verify real uploaded GCS object size via gRPC Attrs before invoking Gemini.
	realSize, err := w.objects.ObjectSize(ctx, *loaded.audioGCSKey)
	if errors.Is(err, media.ErrObjectNotFound) {
		w.markFailedBestEffort(ctx, ids.userID, ids.noteID, failedUploadErrMessage)
		return nil
	}
	if err != nil {
		return fmt.Errorf("stat voice audio object: %w", err)
	}
	if realSize < 1 || realSize > library.MaxVoiceSizeBytes {
		w.markFailedBestEffort(ctx, ids.userID, ids.noteID, failedUploadErrMessage)
		return nil
	}

	bucket := strings.TrimSpace(w.objects.Bucket())
	if bucket == "" {
		return errors.New("user media bucket name is empty")
	}

	if err := db.CheckDailyAICostLimit(ctx, w.pool, w.now().UTC(), w.dailyCostLimitMicros); err != nil {
		return err
	}

	res, err := w.transcriber.Transcribe(ctx, &TranscribeInput{
		AudioGCSURI: "gs://" + bucket + "/" + *loaded.audioGCSKey,
		BookTitle:   loaded.bookTitle,
		BookAuthor:  loaded.bookAuthor,
	})
	if err != nil {
		return err
	}

	transcript := truncateRunes(strings.TrimSpace(res.Transcript), maxTranscriptRunes)
	if transcript == "" {
		return errors.New("transcriber returned empty transcript")
	}

	model := cmp.Or(strings.TrimSpace(res.Model), DefaultTranscribeModel)
	if err := w.persistTranscriptTx(ctx, &persistTranscriptInput{
		ids:            ids,
		idempotencyKey: idempotencyKey,
		model:          model,
		transcript:     transcript,
		audioDuration:  loaded.audioDuration,
		realSize:       realSize,
		inputTokens:    res.InputTokens,
		outputTokens:   res.OutputTokens,
		costMicros:     res.CostMicros,
	}); err != nil {
		return err
	}

	// Never log transcript text, book titles, or signed URLs.
	w.logger.InfoContext(ctx, "voice note transcription completed",
		slog.String("user_id", ids.userID.String()),
		slog.String("note_id", ids.noteID.String()),
		slog.String("model", model),
		slog.Int("audio_seconds", int(loaded.audioDuration)),
		slog.Int("input_tokens", int(res.InputTokens)),
		slog.Int("output_tokens", int(res.OutputTokens)),
		slog.Int64("cost_micros", res.CostMicros),
		slog.Int("retry_count", retryCount),
	)
	return nil
}

func (w *TranscribeWorker) persistTranscriptTx(ctx context.Context, in *persistTranscriptInput) error {
	now := w.now().UTC()
	return db.WithTenantWriteTx(ctx, w.pool, in.ids.userID, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx,
			`INSERT INTO usage_ledger (
			     id, user_id, idempotency_key, operation, model,
			     audio_seconds, input_tokens, output_tokens, cost_micros, created_at
			 ) VALUES ($1, $2, $3, 'transcribe', $4, $5, $6, $7, $8, $9)
			 ON CONFLICT (user_id, idempotency_key) DO NOTHING`,
			uuid.NewV7().String(),
			in.ids.userID.String(),
			in.idempotencyKey,
			in.model,
			in.audioDuration,
			max(0, in.inputTokens),
			max(0, in.outputTokens),
			max(int64(0), in.costMicros),
			now,
		); err != nil {
			return fmt.Errorf("insert transcribe usage_ledger: %w", err)
		}

		storedTranscript := in.transcript
		if w.envelopeCipher != nil {
			key, err := w.envelopeCipher.WriteKeyTx(ctx, tx, in.ids.userID)
			if err != nil {
				return fmt.Errorf("load user encryption key for transcript: %w", err)
			}
			storedTranscript, err = key.EncryptString(envelope.FieldAAD(in.ids.userID, "notes", in.ids.noteID.String(), "content"), in.transcript)
			if err != nil {
				return fmt.Errorf("encrypt voice transcript: %w", err)
			}
		}

		if _, err := tx.Exec(ctx,
			`UPDATE notes
			 SET content = $2,
			     transcription_status = 'ready',
			     transcription_error = NULL,
			     audio_size_bytes = $3
			 WHERE id = $1
			   AND deleted_at IS NULL
			   AND transcription_status IS DISTINCT FROM 'ready'
			   AND transcription_status IS DISTINCT FROM 'failed'
			   AND EXISTS (SELECT 1 FROM users WHERE id = $4 AND ai_consent_at IS NOT NULL)`,
			in.ids.noteID.String(),
			storedTranscript,
			int32(in.realSize),
			in.ids.userID.String(),
		); err != nil {
			return fmt.Errorf("persist voice transcript: %w", err)
		}
		return nil
	})
}

func (w *TranscribeWorker) loadNoteForTranscribe(ctx context.Context, userID, noteID uuid.UUID, idempotencyKey string) (*loadedTranscribeNote, error) {
	out := new(loadedTranscribeNote)
	err := db.WithTenantSnapshotTx(ctx, w.pool, userID, func(tx pgx.Tx) error {
		var (
			audioDur *int32
			billed   int
		)
		rowErr := tx.QueryRow(ctx,
			`SELECT n.kind, n.audio_gcs_key, n.audio_duration_sec, n.transcription_status,
			        ub.title, ub.author, u.ai_consent_at IS NOT NULL
			 FROM notes n
			 JOIN user_books ub ON ub.id = n.user_book_id AND ub.deleted_at IS NULL
			 JOIN users u ON u.id = n.user_id
			 WHERE n.id = $1 AND n.deleted_at IS NULL`,
			noteID.String(),
		).Scan(&out.kind, &out.audioGCSKey, &audioDur, &out.status, &out.bookTitle, &out.bookAuthor, &out.hasAIConsent)
		if errors.Is(rowErr, pgx.ErrNoRows) {
			out.missingOrStale = true
			return nil
		}
		if rowErr != nil {
			return fmt.Errorf("load voice note for transcription: %w", rowErr)
		}
		if audioDur != nil && *audioDur > 0 {
			out.audioDuration = *audioDur
		}

		ledgerErr := tx.QueryRow(ctx,
			"SELECT 1 FROM usage_ledger WHERE idempotency_key = $1",
			idempotencyKey,
		).Scan(&billed)
		if ledgerErr == nil {
			out.alreadyBilled = true
			return nil
		}
		if !errors.Is(ledgerErr, pgx.ErrNoRows) {
			return fmt.Errorf("check transcribe usage_ledger idempotency: %w", ledgerErr)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func (w *TranscribeWorker) markFailedBestEffort(ctx context.Context, userID, noteID uuid.UUID, errMessage string) {
	failCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()

	err := db.WithTenantWriteTx(failCtx, w.pool, userID, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(failCtx,
			`UPDATE notes
			 SET transcription_status = 'failed',
			     transcription_error = $2
			 WHERE id = $1 AND deleted_at IS NULL AND transcription_status IS DISTINCT FROM 'ready'`,
			noteID.String(), errMessage,
		)
		return execErr
	})
	if err != nil {
		w.logger.WarnContext(ctx, "failed to mark voice note transcription as failed",
			slog.String("user_id", userID.String()),
			slog.String("note_id", noteID.String()),
			slog.String("error", err.Error()),
		)
	}
}

func validateTranscribePayload(p *TranscribeTaskPayload) error {
	_, err := parseTranscribePayload(p)
	return err
}

func parseTranscribePayload(p *TranscribeTaskPayload) (transcribeTaskIDs, error) {
	if p == nil {
		return transcribeTaskIDs{}, errors.New("payload is required")
	}
	userID, err := parseUUIDv7("user_id", p.UserID)
	if err != nil {
		return transcribeTaskIDs{}, err
	}
	noteID, err := parseUUIDv7("note_id", p.NoteID)
	if err != nil {
		return transcribeTaskIDs{}, err
	}
	if err := validateTaskIdempotencyKey(p.IdempotencyKey); err != nil {
		return transcribeTaskIDs{}, err
	}
	return transcribeTaskIDs{
		userID: userID,
		noteID: noteID,
	}, nil
}
