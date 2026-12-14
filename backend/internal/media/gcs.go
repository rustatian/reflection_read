// Package media provides Cloud Storage gRPC object operations and V4 signed URLs for user media.
package media

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"
	"uuid"

	"cloud.google.com/go/compute/metadata"
	credentials "cloud.google.com/go/iam/credentials/apiv1"
	"cloud.google.com/go/iam/credentials/apiv1/credentialspb"
	"cloud.google.com/go/storage"
	"google.golang.org/api/iterator"
	"google.golang.org/api/option"
)

const (
	defaultGCSRPCTimeout    = 10 * time.Second
	deletePrefixListTimeout = 60 * time.Second
)

// ErrObjectNotFound indicates that the requested GCS object does not exist.
var ErrObjectNotFound = errors.New("gcs object not found")

// GCSStoreConfig configures a GCSStore backed by Cloud Storage gRPC and IAM V4 signing.
type GCSStoreConfig struct {
	Bucket              string
	ServiceAccountEmail string
	SignBytes           func(ctx context.Context, payload []byte) ([]byte, error)
	ClientOptions       []option.ClientOption
	Now                 func() time.Time
}

// GCSStore handles V4 signed URLs and prefix deletion over storage.NewGRPCClient.
type GCSStore struct {
	bucket              string
	serviceAccountEmail string
	client              *storage.Client
	iamClient           *credentials.IamCredentialsClient
	signBytes           func(ctx context.Context, payload []byte) ([]byte, error)
	now                 func() time.Time
}

// NewGCSStore initializes a GCSStore using storage.NewGRPCClient and IAM SignBlob signing.
func NewGCSStore(ctx context.Context, cfg *GCSStoreConfig) (*GCSStore, error) {
	if cfg == nil {
		return nil, errors.New("gcs store config is required")
	}

	bucket := strings.TrimSpace(cfg.Bucket)
	if bucket == "" {
		return nil, errors.New("gcs bucket name is required")
	}

	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	email := strings.TrimSpace(cfg.ServiceAccountEmail)
	if cfg.SignBytes == nil && email == "" {
		metaCtx, cancel := withDefaultTimeout(ctx, defaultGCSRPCTimeout)
		var err error
		email, err = metadata.EmailWithContext(metaCtx, "default")
		cancel()
		if err != nil {
			return nil, fmt.Errorf("detect gcs signing service account: %w", err)
		}
	}
	if email == "" {
		return nil, errors.New("gcs signing service account email is required")
	}

	client, err := storage.NewGRPCClient(ctx, cfg.ClientOptions...)
	if err != nil {
		return nil, fmt.Errorf("create gcs grpc client: %w", err)
	}
	if cfg.SignBytes != nil {
		return &GCSStore{
			bucket:              bucket,
			serviceAccountEmail: email,
			client:              client,
			signBytes:           cfg.SignBytes,
			now:                 nowFn,
		}, nil
	}

	iamClient, err := credentials.NewIamCredentialsClient(ctx)
	if err != nil {
		_ = client.Close()
		return nil, fmt.Errorf("create iam credentials client: %w", err)
	}

	saResource := "projects/-/serviceAccounts/" + email
	return &GCSStore{
		bucket:              bucket,
		serviceAccountEmail: email,
		client:              client,
		iamClient:           iamClient,
		signBytes: func(signCtx context.Context, payload []byte) ([]byte, error) {
			rpcCtx, cancel := withDefaultTimeout(signCtx, defaultGCSRPCTimeout)
			defer cancel()

			resp, signErr := iamClient.SignBlob(rpcCtx, &credentialspb.SignBlobRequest{
				Name:    saResource,
				Payload: payload,
			})
			if signErr != nil {
				return nil, fmt.Errorf("iam sign blob: %w", signErr)
			}
			return resp.GetSignedBlob(), nil
		},
		now: nowFn,
	}, nil
}

// Close releases underlying Cloud Storage and IAM Credentials gRPC clients.
func (s *GCSStore) Close() error {
	var errs []error
	if s.client != nil {
		errs = append(errs, s.client.Close())
	}
	if s.iamClient != nil {
		errs = append(errs, s.iamClient.Close())
	}
	return errors.Join(errs...)
}

// Bucket returns the configured Cloud Storage bucket name.
func (s *GCSStore) Bucket() string {
	return s.bucket
}

// ObjectSize returns the stored byte size of objectKey using Cloud Storage gRPC metadata lookup.
func (s *GCSStore) ObjectSize(ctx context.Context, objectKey string) (int64, error) {
	key := strings.TrimSpace(objectKey)
	if key == "" {
		return 0, errors.New("object key is required")
	}

	rpcCtx, cancel := withDefaultTimeout(ctx, defaultGCSRPCTimeout)
	defer cancel()

	attrs, err := s.client.Bucket(s.bucket).Object(key).Attrs(rpcCtx)
	if err != nil {
		if errors.Is(err, storage.ErrObjectNotExist) {
			return 0, fmt.Errorf("%w: %w", ErrObjectNotFound, err)
		}
		return 0, fmt.Errorf("stat gcs object %q: %w", key, err)
	}
	return attrs.Size, nil
}

// SignPutURL mints a V4 Signed PUT URL bound to contentType and maxBytes.
func (s *GCSStore) SignPutURL(ctx context.Context, objectKey, contentType string, maxBytes int64, expiresAt time.Time) (string, map[string]string, error) {
	key := strings.TrimSpace(objectKey)
	if key == "" {
		return "", nil, errors.New("object key is required")
	}
	ct := strings.TrimSpace(contentType)
	if ct == "" {
		return "", nil, errors.New("content type is required")
	}
	if maxBytes <= 0 {
		return "", nil, errors.New("max bytes must be positive")
	}
	if !expiresAt.After(s.now()) {
		return "", nil, errors.New("signed url expiry must be in the future")
	}

	sizeRange := fmt.Sprintf("1,%d", maxBytes)
	signedURL, err := storage.SignedURL(s.bucket, key, &storage.SignedURLOptions{
		Scheme:         storage.SigningSchemeV4,
		Method:         http.MethodPut,
		GoogleAccessID: s.serviceAccountEmail,
		ContentType:    ct,
		Headers:        []string{"x-goog-content-length-range:" + sizeRange},
		Expires:        expiresAt.UTC(),
		SignBytes: func(payload []byte) ([]byte, error) {
			return s.signBytes(ctx, payload)
		},
	})
	if err != nil {
		return "", nil, fmt.Errorf("sign put url: %w", err)
	}

	headers := map[string]string{
		"Content-Type":                ct,
		"x-goog-content-length-range": sizeRange,
	}
	return signedURL, headers, nil
}

// SignGetURL mints a short-lived V4 Signed GET URL for reading a private user object.
func (s *GCSStore) SignGetURL(ctx context.Context, objectKey string, expiresAt time.Time) (string, error) {
	key := strings.TrimSpace(objectKey)
	if key == "" {
		return "", errors.New("object key is required")
	}
	if !expiresAt.After(s.now()) {
		return "", errors.New("signed url expiry must be in the future")
	}

	signedURL, err := storage.SignedURL(s.bucket, key, &storage.SignedURLOptions{
		Scheme:         storage.SigningSchemeV4,
		Method:         http.MethodGet,
		GoogleAccessID: s.serviceAccountEmail,
		Expires:        expiresAt.UTC(),
		SignBytes: func(payload []byte) ([]byte, error) {
			return s.signBytes(ctx, payload)
		},
	})
	if err != nil {
		return "", fmt.Errorf("sign get url: %w", err)
	}
	return signedURL, nil
}

// DeleteObject deletes a single encrypted tenant blob object under users/<uuid>/blobs/<uuid>.enc.
func (s *GCSStore) DeleteObject(ctx context.Context, objectKey string) error {
	if !isValidUserBlobObjectKey(objectKey) {
		return fmt.Errorf("invalid tenant blob object key %q", objectKey)
	}
	rpcCtx, cancel := withDefaultTimeout(ctx, defaultGCSRPCTimeout)
	defer cancel()

	if err := s.client.Bucket(s.bucket).Object(objectKey).Delete(rpcCtx); err != nil && !errors.Is(err, storage.ErrObjectNotExist) {
		return fmt.Errorf("delete object %q: %w", objectKey, err)
	}
	return nil
}

// DeletePrefix deletes all objects under a single tenant's users/<uuid>/ prefix via storage.NewGRPCClient.
func (s *GCSStore) DeletePrefix(ctx context.Context, prefix string) error {
	if !isValidUserPrefix(prefix) {
		return fmt.Errorf("invalid tenant media prefix %q", prefix)
	}

	listCtx, cancelList := withDefaultTimeout(ctx, deletePrefixListTimeout)
	defer cancelList()

	bkt := s.client.Bucket(s.bucket)
	it := bkt.Objects(listCtx, &storage.Query{Prefix: prefix})
	for {
		attrs, err := it.Next()
		if errors.Is(err, iterator.Done) {
			break
		}
		if err != nil {
			return fmt.Errorf("list objects under %q: %w", prefix, err)
		}

		delCtx, cancelDel := withDefaultTimeout(ctx, defaultGCSRPCTimeout)
		err = bkt.Object(attrs.Name).Delete(delCtx)
		cancelDel()
		if err != nil && !errors.Is(err, storage.ErrObjectNotExist) {
			return fmt.Errorf("delete object %q: %w", attrs.Name, err)
		}
	}

	return nil
}

func withDefaultTimeout(ctx context.Context, timeout time.Duration) (context.Context, context.CancelFunc) {
	if _, hasDeadline := ctx.Deadline(); hasDeadline {
		return ctx, func() {}
	}
	return context.WithTimeout(ctx, timeout)
}

func isValidUserPrefix(prefix string) bool {
	rest, ok := strings.CutPrefix(prefix, "users/")
	if !ok {
		return false
	}
	rawID, ok := strings.CutSuffix(rest, "/")
	if !ok || rawID == "" || strings.Contains(rawID, "/") {
		return false
	}
	uid, err := uuid.Parse(rawID)
	return err == nil && uid != uuid.Nil()
}

func isValidUserBlobObjectKey(objectKey string) bool {
	rest, ok := strings.CutPrefix(objectKey, "users/")
	if !ok {
		return false
	}
	parts := strings.Split(rest, "/")
	if len(parts) != 3 || parts[1] != "blobs" {
		return false
	}
	uid, err := uuid.Parse(parts[0])
	if err != nil || uid == uuid.Nil() {
		return false
	}
	rawBlobID, ok := strings.CutSuffix(parts[2], ".enc")
	if !ok || rawBlobID == "" {
		return false
	}
	bid, err := uuid.Parse(rawBlobID)
	return err == nil && bid != uuid.Nil()
}
