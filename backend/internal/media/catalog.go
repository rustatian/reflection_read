package media

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"cloud.google.com/go/storage"
	"google.golang.org/api/option"
)

// ImmutableCoverCacheControl is the Cache-Control header applied to cached catalog covers.
const ImmutableCoverCacheControl = "public, max-age=31536000, immutable"

// CatalogStoreConfig configures a CatalogStore backed by storage.NewGRPCClient.
type CatalogStoreConfig struct {
	Bucket        string
	ClientOptions []option.ClientOption
}

// CatalogStore writes immutable normalized book covers to the public catalog covers GCS bucket over gRPC.
type CatalogStore struct {
	bucket string
	client *storage.Client
}

// NewCatalogStore initializes a CatalogStore using storage.NewGRPCClient.
func NewCatalogStore(ctx context.Context, cfg *CatalogStoreConfig) (*CatalogStore, error) {
	if cfg == nil {
		return nil, errors.New("catalog store config is required")
	}

	bucket := strings.TrimSpace(cfg.Bucket)
	if bucket == "" {
		return nil, errors.New("catalog covers bucket name is required")
	}

	client, err := storage.NewGRPCClient(ctx, cfg.ClientOptions...)
	if err != nil {
		return nil, fmt.Errorf("create catalog gcs grpc client: %w", err)
	}

	return &CatalogStore{
		bucket: bucket,
		client: client,
	}, nil
}

// Close releases the underlying Cloud Storage gRPC client.
func (s *CatalogStore) Close() error {
	if s.client == nil {
		return nil
	}
	return s.client.Close()
}

// WriteImmutableObject writes a normalized cover image to covers/<file> over gRPC with immutable caching headers.
func (s *CatalogStore) WriteImmutableObject(ctx context.Context, objectKey, contentType string, data []byte) error {
	if !isValidCatalogCoverKey(objectKey) {
		return fmt.Errorf("invalid catalog cover object key %q", objectKey)
	}
	contentType = strings.TrimSpace(contentType)
	if contentType == "" {
		return errors.New("content type is required")
	}
	if len(data) == 0 {
		return errors.New("object data is required")
	}

	writeCtx, cancelWrite := context.WithCancel(ctx)
	defer cancelWrite()

	w := s.client.Bucket(s.bucket).Object(objectKey).NewWriter(writeCtx)
	w.ContentType = contentType
	w.CacheControl = ImmutableCoverCacheControl
	// Small normalized covers (~30 KB) use oneshot gRPC upload to avoid an extra resumable-session roundtrip.
	w.ChunkSize = 0

	if _, err := w.Write(data); err != nil {
		cancelWrite()
		_ = w.Close()
		return fmt.Errorf("write catalog cover %q: %w", objectKey, err)
	}
	if err := w.Close(); err != nil {
		return fmt.Errorf("finalize catalog cover %q: %w", objectKey, err)
	}
	return nil
}

// PublicURL returns the public HTTPS URL for a cached object in the read-only catalog covers bucket.
func (s *CatalogStore) PublicURL(objectKey string) string {
	if objectKey == "" {
		return ""
	}
	return "https://storage.googleapis.com/" + s.bucket + "/" + objectKey
}

func isValidCatalogCoverKey(key string) bool {
	fileName, ok := strings.CutPrefix(key, "covers/")
	if !ok || fileName == "" || strings.Contains(fileName, "/") || strings.Contains(fileName, "..") {
		return false
	}
	if strings.ContainsAny(fileName, " \t\r\n\\") {
		return false
	}
	stem, ext, found := strings.CutLast(fileName, ".")
	return found && stem != "" && ext != ""
}
