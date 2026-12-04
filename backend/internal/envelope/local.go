// Package envelope implements per-user AES-256-GCM envelope encryption backed by Cloud KMS.
package envelope

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"errors"
	"fmt"
)

const (
	dekSize            = 32
	localKeyVersionTag = "local-v1"
)

// KeyWrapper wraps and unwraps 32-byte per-user data encryption keys (DEKs) with an external KEK.
type KeyWrapper interface {
	Wrap(ctx context.Context, plaintext, aad []byte) (ciphertext []byte, keyVersion string, err error)
	Unwrap(ctx context.Context, ciphertext, aad []byte) ([]byte, error)
}

// LocalKeyWrapper wraps per-user DEKs in memory with AES-256-GCM for tests without Cloud KMS.
type LocalKeyWrapper struct {
	aead cipher.AEAD
}

// NewLocalKeyWrapper returns an AES-256-GCM KeyWrapper from a 32-byte key-encryption key.
func NewLocalKeyWrapper(kek []byte) (*LocalKeyWrapper, error) {
	if len(kek) != dekSize {
		return nil, fmt.Errorf("local kek must be %d bytes, got %d", dekSize, len(kek))
	}
	block, err := aes.NewCipher(kek)
	if err != nil {
		return nil, fmt.Errorf("init local kek aes cipher: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("init local kek gcm cipher: %w", err)
	}
	return &LocalKeyWrapper{aead: aead}, nil
}

// Wrap seals plaintext DEK bytes with a random nonce and authenticated aad.
func (w *LocalKeyWrapper) Wrap(_ context.Context, plaintext, aad []byte) ([]byte, string, error) {
	if len(plaintext) != dekSize {
		return nil, "", fmt.Errorf("dek must be %d bytes, got %d", dekSize, len(plaintext))
	}
	nonce := make([]byte, w.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, "", fmt.Errorf("generate local kek nonce: %w", err)
	}
	sealed := w.aead.Seal(nonce, nonce, plaintext, aad)
	return sealed, localKeyVersionTag, nil
}

// Unwrap authenticates and opens a wrapped DEK with the matching aad.
func (w *LocalKeyWrapper) Unwrap(_ context.Context, ciphertext, aad []byte) ([]byte, error) {
	nonceSize := w.aead.NonceSize()
	if len(ciphertext) < nonceSize+w.aead.Overhead() {
		return nil, errors.New("wrapped dek ciphertext is too short")
	}
	plain, err := w.aead.Open(nil, ciphertext[:nonceSize], ciphertext[nonceSize:], aad)
	if err != nil {
		return nil, fmt.Errorf("unwrap dek locally: %w", err)
	}
	if len(plain) != dekSize {
		return nil, fmt.Errorf("unwrapped dek must be %d bytes, got %d", dekSize, len(plain))
	}
	return plain, nil
}
