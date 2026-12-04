package envelope

import (
	"context"
	"errors"
	"fmt"
	"hash/crc32"
	"strings"

	kms "cloud.google.com/go/kms/apiv1"
	"cloud.google.com/go/kms/apiv1/kmspb"
	"google.golang.org/api/option"
	"google.golang.org/protobuf/types/known/wrapperspb"
)

var crc32cTable = crc32.MakeTable(crc32.Castagnoli)

// ValidateKMSKeyName checks that name is a canonical Cloud KMS CryptoKey resource name:
// projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/<key>.
func ValidateKMSKeyName(name string) error {
	if name == "" {
		return errors.New("kms key name is required")
	}
	if strings.ContainsAny(name, " \t\r\n") {
		return errors.New("kms key name must not contain whitespace")
	}
	parts := strings.Split(name, "/")
	if len(parts) != 8 ||
		parts[0] != "projects" || parts[1] == "" ||
		parts[2] != "locations" || parts[3] == "" ||
		parts[4] != "keyRings" || parts[5] == "" ||
		parts[6] != "cryptoKeys" || parts[7] == "" {
		return errors.New("kms key name must match projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/<key>")
	}
	return nil
}

// KMSKeyWrapper wraps and unwraps per-user DEKs via Google Cloud KMS with CRC32C integrity verification.
// https://cloud.google.com/kms/docs/data-integrity-guidelines
type KMSKeyWrapper struct {
	client  *kms.KeyManagementClient
	keyName string
}

// NewKMSKeyWrapper connects a Cloud KMS KeyManagementClient for keyName.
func NewKMSKeyWrapper(ctx context.Context, keyName string, opts ...option.ClientOption) (*KMSKeyWrapper, error) {
	if err := ValidateKMSKeyName(keyName); err != nil {
		return nil, err
	}
	client, err := kms.NewKeyManagementClient(ctx, opts...)
	if err != nil {
		return nil, fmt.Errorf("create cloud kms client: %w", err)
	}
	return &KMSKeyWrapper{
		client:  client,
		keyName: keyName,
	}, nil
}

// Close closes the underlying Cloud KMS gRPC client.
func (w *KMSKeyWrapper) Close() error {
	if w == nil || w.client == nil {
		return nil
	}
	return w.client.Close()
}

// Wrap encrypts a 32-byte DEK under the configured Cloud KMS symmetric key with AAD and CRC32C checks.
func (w *KMSKeyWrapper) Wrap(ctx context.Context, plaintext, aad []byte) ([]byte, string, error) {
	if len(plaintext) != dekSize {
		return nil, "", fmt.Errorf("dek must be %d bytes, got %d", dekSize, len(plaintext))
	}

	req := &kmspb.EncryptRequest{
		Name:                        w.keyName,
		Plaintext:                   plaintext,
		PlaintextCrc32C:             wrapperspb.Int64(crc32c(plaintext)),
		AdditionalAuthenticatedData: aad,
	}
	if len(aad) > 0 {
		req.AdditionalAuthenticatedDataCrc32C = wrapperspb.Int64(crc32c(aad))
	}

	resp, err := w.client.Encrypt(ctx, req)
	if err != nil {
		return nil, "", fmt.Errorf("cloud kms encrypt dek: %w", err)
	}
	if !resp.GetVerifiedPlaintextCrc32C() {
		return nil, "", errors.New("cloud kms encrypt failed plaintext crc32c verification")
	}
	if len(aad) > 0 && !resp.GetVerifiedAdditionalAuthenticatedDataCrc32C() {
		return nil, "", errors.New("cloud kms encrypt failed aad crc32c verification")
	}
	if resp.GetCiphertextCrc32C() == nil || resp.GetCiphertextCrc32C().GetValue() != crc32c(resp.GetCiphertext()) {
		return nil, "", errors.New("cloud kms encrypt returned corrupted ciphertext crc32c")
	}
	if len(resp.GetCiphertext()) == 0 {
		return nil, "", errors.New("cloud kms encrypt returned empty ciphertext")
	}
	return resp.GetCiphertext(), resp.GetName(), nil
}

// Unwrap decrypts a Cloud KMS-wrapped DEK with AAD and CRC32C integrity verification.
func (w *KMSKeyWrapper) Unwrap(ctx context.Context, ciphertext, aad []byte) ([]byte, error) {
	if len(ciphertext) == 0 {
		return nil, errors.New("wrapped dek ciphertext is empty")
	}

	req := &kmspb.DecryptRequest{
		Name:                        w.keyName,
		Ciphertext:                  ciphertext,
		CiphertextCrc32C:            wrapperspb.Int64(crc32c(ciphertext)),
		AdditionalAuthenticatedData: aad,
	}
	if len(aad) > 0 {
		req.AdditionalAuthenticatedDataCrc32C = wrapperspb.Int64(crc32c(aad))
	}

	resp, err := w.client.Decrypt(ctx, req)
	if err != nil {
		return nil, fmt.Errorf("cloud kms decrypt dek: %w", err)
	}
	if resp.GetPlaintextCrc32C() == nil || resp.GetPlaintextCrc32C().GetValue() != crc32c(resp.GetPlaintext()) {
		return nil, errors.New("cloud kms decrypt returned corrupted plaintext crc32c")
	}
	if len(resp.GetPlaintext()) != dekSize {
		return nil, fmt.Errorf("cloud kms decrypt returned %d bytes, want %d", len(resp.GetPlaintext()), dekSize)
	}
	return resp.GetPlaintext(), nil
}

func crc32c(data []byte) int64 {
	return int64(crc32.Checksum(data, crc32cTable))
}
