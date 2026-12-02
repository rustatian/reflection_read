// Package auth implements Direct OIDC authentication, JWT access tokens, and rotating refresh sessions.
package auth

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"errors"
	"fmt"
)

const tokenKeySize = 32

// TokenCipher encrypts and decrypts upstream refresh tokens with AES-256-GCM.
type TokenCipher struct {
	aead cipher.AEAD
}

// NewTokenCipher returns an AES-256-GCM cipher for a 32-byte encryption key.
func NewTokenCipher(key []byte) (*TokenCipher, error) {
	if len(key) != tokenKeySize {
		return nil, fmt.Errorf("token encryption key must be %d bytes, got %d", tokenKeySize, len(key))
	}

	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("init aes cipher: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("init gcm cipher: %w", err)
	}

	return &TokenCipher{aead: aead}, nil
}

// Encrypt seals plaintext with a fresh random nonce prefixed to the ciphertext.
func (c *TokenCipher) Encrypt(plaintext string) ([]byte, error) {
	nonce := make([]byte, c.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, fmt.Errorf("generate gcm nonce: %w", err)
	}

	return c.aead.Seal(nonce, nonce, []byte(plaintext), nil), nil
}

// Decrypt authenticates and opens a nonce-prefixed AES-256-GCM ciphertext.
func (c *TokenCipher) Decrypt(ciphertext []byte) (string, error) {
	nonceSize := c.aead.NonceSize()
	if len(ciphertext) < nonceSize+c.aead.Overhead() {
		return "", errors.New("ciphertext is too short")
	}

	nonce := ciphertext[:nonceSize]
	sealed := ciphertext[nonceSize:]
	plain, err := c.aead.Open(nil, nonce, sealed, nil)
	if err != nil {
		return "", fmt.Errorf("decrypt token: %w", err)
	}

	return string(plain), nil
}
