// Package tasks implements Cloud Tasks enqueueing, OIDC task authentication, and Gemini AI workers.
package tasks

import (
	"cmp"
	"context"
	"encoding/json/v2"
	"errors"
	"fmt"
	"strings"
	"uuid"

	cloudtasks "cloud.google.com/go/cloudtasks/apiv2"
	"cloud.google.com/go/cloudtasks/apiv2/cloudtaskspb"
	"google.golang.org/api/option"
)

const (
	// DefaultCloudTasksLocation is the Cloud Tasks region configured in Terraform (Belgium).
	DefaultCloudTasksLocation = "europe-west1"
	// DefaultCloudTasksQueue is the Cloud Tasks queue name configured in Terraform.
	DefaultCloudTasksQueue = "reflection-jobs"

	transcribeTaskPath = "/internal/tasks/transcribe"
	reflectTaskPath    = "/internal/tasks/reflect"
	insightTaskPath    = "/internal/tasks/insight"
)

// CloudTasksConfig configures the Cloud Tasks HTTP task enqueuer.
type CloudTasksConfig struct {
	Project       string
	Location      string
	Queue         string
	TargetURL     string
	InvokerEmail  string
	Audience      string
	ClientOptions []option.ClientOption
}

// CloudTasksEnqueuer enqueues OIDC-authenticated HTTP tasks to Google Cloud Tasks.
type CloudTasksEnqueuer struct {
	client       *cloudtasks.Client
	queuePath    string
	targetBase   string
	invokerEmail string
	audience     string
}

// NewCloudTasksEnqueuer creates a Cloud Tasks v2 client targeting a single queue and Cloud Run service.
func NewCloudTasksEnqueuer(ctx context.Context, cfg *CloudTasksConfig) (*CloudTasksEnqueuer, error) {
	if cfg == nil {
		return nil, errors.New("cloud tasks config is required")
	}

	project := strings.TrimSpace(cfg.Project)
	if project == "" {
		return nil, errors.New("gcp project is required for cloud tasks")
	}
	targetBase := strings.TrimRight(strings.TrimSpace(cfg.TargetURL), "/")
	if targetBase == "" {
		return nil, errors.New("target url is required for cloud tasks")
	}
	invokerEmail := strings.TrimSpace(cfg.InvokerEmail)
	if invokerEmail == "" {
		return nil, errors.New("invoker service account email is required for cloud tasks")
	}

	location := cmp.Or(strings.TrimSpace(cfg.Location), DefaultCloudTasksLocation)
	queue := cmp.Or(strings.TrimSpace(cfg.Queue), DefaultCloudTasksQueue)
	audience := cmp.Or(strings.TrimSpace(cfg.Audience), targetBase)

	client, err := cloudtasks.NewClient(ctx, cfg.ClientOptions...)
	if err != nil {
		return nil, fmt.Errorf("create cloud tasks client: %w", err)
	}

	return &CloudTasksEnqueuer{
		client:       client,
		queuePath:    fmt.Sprintf("projects/%s/locations/%s/queues/%s", project, location, queue),
		targetBase:   targetBase,
		invokerEmail: invokerEmail,
		audience:     audience,
	}, nil
}

// Close releases the underlying Cloud Tasks gRPC client.
func (e *CloudTasksEnqueuer) Close() error {
	if e.client == nil {
		return nil
	}
	return e.client.Close()
}

// EnqueueTranscribe enqueues a voice note transcription job targeting POST /internal/tasks/transcribe.
func (e *CloudTasksEnqueuer) EnqueueTranscribe(ctx context.Context, userID, noteID uuid.UUID, idempotencyKey string) error {
	if userID == uuid.Nil() || noteID == uuid.Nil() {
		return errors.New("user_id and note_id are required")
	}
	if strings.TrimSpace(idempotencyKey) == "" {
		return errors.New("idempotency_key is required")
	}

	return e.enqueueJSON(ctx, transcribeTaskPath, &TranscribeTaskPayload{
		UserID:         userID.String(),
		NoteID:         noteID.String(),
		IdempotencyKey: idempotencyKey,
	})
}

// EnqueueReflect enqueues a structured book reflection job targeting POST /internal/tasks/reflect.
func (e *CloudTasksEnqueuer) EnqueueReflect(ctx context.Context, userID, userBookID, reflectionID uuid.UUID, idempotencyKey string) error {
	if userID == uuid.Nil() || userBookID == uuid.Nil() || reflectionID == uuid.Nil() {
		return errors.New("user_id, user_book_id, and reflection_id are required")
	}
	if strings.TrimSpace(idempotencyKey) == "" {
		return errors.New("idempotency_key is required")
	}

	return e.enqueueJSON(ctx, reflectTaskPath, &ReflectTaskPayload{
		UserID:         userID.String(),
		UserBookID:     userBookID.String(),
		ReflectionID:   reflectionID.String(),
		IdempotencyKey: idempotencyKey,
	})
}

// EnqueueInsight enqueues a period key insight generation job targeting POST /internal/tasks/insight.
func (e *CloudTasksEnqueuer) EnqueueInsight(ctx context.Context, userID, snapshotID uuid.UUID, period, idempotencyKey string) error {
	if userID == uuid.Nil() || snapshotID == uuid.Nil() {
		return errors.New("user_id and snapshot_id are required")
	}
	if !isValidInsightPeriod(period) {
		return errors.New("period must be 3m, year, or all")
	}
	if strings.TrimSpace(idempotencyKey) == "" {
		return errors.New("idempotency_key is required")
	}

	return e.enqueueJSON(ctx, insightTaskPath, &InsightTaskPayload{
		UserID:         userID.String(),
		SnapshotID:     snapshotID.String(),
		Period:         period,
		IdempotencyKey: idempotencyKey,
	})
}

func (e *CloudTasksEnqueuer) enqueueJSON(ctx context.Context, routePath string, payload any) error {
	body, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("marshal task payload: %w", err)
	}

	_, err = e.client.CreateTask(ctx, &cloudtaskspb.CreateTaskRequest{
		Parent: e.queuePath,
		Task: &cloudtaskspb.Task{
			MessageType: &cloudtaskspb.Task_HttpRequest{
				HttpRequest: &cloudtaskspb.HttpRequest{
					HttpMethod: cloudtaskspb.HttpMethod_POST,
					Url:        e.targetBase + routePath,
					Headers: map[string]string{
						"Content-Type": "application/json",
					},
					Body: body,
					AuthorizationHeader: &cloudtaskspb.HttpRequest_OidcToken{
						OidcToken: &cloudtaskspb.OidcToken{
							ServiceAccountEmail: e.invokerEmail,
							Audience:            e.audience,
						},
					},
				},
			},
		},
	})
	if err != nil {
		return fmt.Errorf("create cloud task %s: %w", routePath, err)
	}
	return nil
}
