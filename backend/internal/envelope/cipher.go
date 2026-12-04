package envelope

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/json/v2"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"
	"uuid"

	"github.com/jackc/pgx/v5"
)

const (
	// DefaultCacheTTL is how long an unwrapped per-user DEK stays cached in memory.
	DefaultCacheTTL = 5 * time.Minute
	// DefaultMaxCacheEntries bounds in-process cached user DEKs.
	DefaultMaxCacheEntries = 10000

	ciphertextPrefix = "enc:v1:"
	wrappedJSONKey   = "_enc_v1"
)

var (
	// ErrKeyNotFound indicates no user_keys row exists (for example after crypto-shredding) or no cipher is configured.
	ErrKeyNotFound = errors.New("user encryption key not found")
	// ErrDecryptFailed indicates ciphertext authentication or decoding failed.
	ErrDecryptFailed = errors.New("decrypt envelope payload failed")
)

// Config configures a per-user envelope encryption Cipher.
type Config struct {
	Wrapper         KeyWrapper
	CacheTTL        time.Duration
	MaxCacheEntries int
	Now             func() time.Time
}

type cachedAEAD struct {
	aead      cipher.AEAD
	expiresAt time.Time
}

// Cipher manages per-user wrapped DEKs in user_keys and provides AES-256-GCM field encryption.
type Cipher struct {
	wrapper    KeyWrapper
	cacheTTL   time.Duration
	maxEntries int
	now        func() time.Time

	mu      sync.RWMutex
	entries map[uuid.UUID]cachedAEAD
}

// UserKey holds an unwrapped per-user AES-256-GCM AEAD scoped to one user.
type UserKey struct {
	aead cipher.AEAD
}

// NewCipher constructs a Cipher backed by cfg.Wrapper.
func NewCipher(cfg *Config) (*Cipher, error) {
	if cfg == nil || cfg.Wrapper == nil {
		return nil, errors.New("envelope key wrapper is required")
	}
	ttl := cfg.CacheTTL
	if ttl <= 0 {
		ttl = DefaultCacheTTL
	}
	maxEntries := cfg.MaxCacheEntries
	if maxEntries <= 0 {
		maxEntries = DefaultMaxCacheEntries
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	return &Cipher{
		wrapper:    cfg.Wrapper,
		cacheTTL:   ttl,
		maxEntries: maxEntries,
		now:        nowFn,
		entries:    make(map[uuid.UUID]cachedAEAD),
	}, nil
}

// FieldAAD builds canonical Additional Authenticated Data binding ciphertext to one user, table, row, and column.
func FieldAAD(userID uuid.UUID, table, rowID, column string) string {
	return userID.String() + ":" + table + ":" + rowID + ":" + column
}

func userDEKAAD(userID uuid.UUID) []byte {
	return []byte("user_dek:" + userID.String())
}

// WriteKeyTx returns the user's AES-256-GCM key inside a read-write tenant transaction,
// generating and persisting a wrapped DEK in user_keys on first write.
func (c *Cipher) WriteKeyTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID) (*UserKey, error) {
	if c == nil {
		return nil, nil
	}
	if userID == uuid.Nil() {
		return nil, errors.New("user id is required")
	}
	if aead, ok := c.getCached(userID); ok {
		return &UserKey{aead: aead}, nil
	}

	var (
		wrapped   []byte
		cacheable bool
	)
	err := tx.QueryRow(ctx,
		"SELECT wrapped_dek, pg_current_xact_id_if_assigned() IS NULL FROM user_keys WHERE user_id = $1",
		userID.String(),
	).Scan(&wrapped, &cacheable)
	if err == nil {
		aead, unwrapErr := c.unwrapToAEAD(ctx, userID, wrapped)
		if unwrapErr != nil {
			return nil, unwrapErr
		}
		// Only cache rows read before any write assigns a transaction ID so uncommitted inserts cannot poison the cache.
		if cacheable {
			c.putCached(userID, aead)
		}
		return &UserKey{aead: aead}, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return nil, fmt.Errorf("load user encryption key: %w", err)
	}

	dek := make([]byte, dekSize)
	if _, err := rand.Read(dek); err != nil {
		return nil, fmt.Errorf("generate user dek: %w", err)
	}
	wrappedNew, keyVersion, err := c.wrapper.Wrap(ctx, dek, userDEKAAD(userID))
	if err != nil {
		return nil, fmt.Errorf("wrap new user dek: %w", err)
	}

	tag, err := tx.Exec(ctx,
		`INSERT INTO user_keys (user_id, wrapped_dek, kms_key_version)
		 VALUES ($1, $2, $3)
		 ON CONFLICT (user_id) DO NOTHING`,
		userID.String(), wrappedNew, keyVersion,
	)
	if err != nil {
		return nil, fmt.Errorf("persist wrapped user dek: %w", err)
	}
	if tag.RowsAffected() == 1 {
		// Do not cache an uncommitted insert; a later committed read populates the cache safely.
		aead, aeadErr := newAESGCM(dek)
		if aeadErr != nil {
			return nil, aeadErr
		}
		return &UserKey{aead: aead}, nil
	}

	// Concurrent first write won the insert; load and unwrap the winning wrapped DEK.
	if err := tx.QueryRow(ctx, "SELECT wrapped_dek FROM user_keys WHERE user_id = $1", userID.String()).Scan(&wrapped); err != nil {
		return nil, fmt.Errorf("reload winning user encryption key: %w", err)
	}
	aead, err := c.unwrapToAEAD(ctx, userID, wrapped)
	if err != nil {
		return nil, err
	}
	return &UserKey{aead: aead}, nil
}

// ReadKeyTx loads and unwraps the user's DEK inside a read-only or read-write tenant transaction.
func (c *Cipher) ReadKeyTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID) (*UserKey, error) {
	if c == nil {
		return nil, ErrKeyNotFound
	}
	if userID == uuid.Nil() {
		return nil, errors.New("user id is required")
	}
	if aead, ok := c.getCached(userID); ok {
		return &UserKey{aead: aead}, nil
	}

	var (
		wrapped   []byte
		cacheable bool
	)
	err := tx.QueryRow(ctx,
		"SELECT wrapped_dek, pg_current_xact_id_if_assigned() IS NULL FROM user_keys WHERE user_id = $1",
		userID.String(),
	).Scan(&wrapped, &cacheable)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrKeyNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("load user encryption key: %w", err)
	}

	aead, err := c.unwrapToAEAD(ctx, userID, wrapped)
	if err != nil {
		return nil, err
	}
	if cacheable {
		c.putCached(userID, aead)
	}
	return &UserKey{aead: aead}, nil
}

// DeleteUserKeyTx deletes the user's wrapped DEK row for crypto-shredding and evicts any cached entry.
func (c *Cipher) DeleteUserKeyTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID) error {
	if _, err := tx.Exec(ctx, "DELETE FROM user_keys WHERE user_id = $1", userID.String()); err != nil {
		return fmt.Errorf("delete user encryption key: %w", err)
	}
	c.Evict(userID)
	return nil
}

// Evict removes userID's cached DEK from memory immediately.
func (c *Cipher) Evict(userID uuid.UUID) {
	if c == nil {
		return
	}
	c.mu.Lock()
	delete(c.entries, userID)
	c.mu.Unlock()
}

// DecryptStringTx decrypts stored when it carries the envelope prefix, returning legacy plaintext unchanged.
func (c *Cipher) DecryptStringTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, aad, stored string) (string, error) {
	if !strings.HasPrefix(stored, ciphertextPrefix) {
		return stored, nil
	}
	key, err := c.ReadKeyTx(ctx, tx, userID)
	if err != nil {
		return "", err
	}
	return key.DecryptString(aad, stored)
}

// DecryptOptionalStringTx decrypts *stored when non-nil and encrypted, preserving nil and legacy plaintext.
func (c *Cipher) DecryptOptionalStringTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, aad string, stored *string) (*string, error) {
	if stored == nil {
		return nil, nil
	}
	plain, err := c.DecryptStringTx(ctx, tx, userID, aad, *stored)
	if err != nil {
		return nil, err
	}
	return new(plain), nil
}

// DecryptJSONBTx decrypts an encrypted JSONB wrapper object, returning legacy plaintext JSONB unchanged.
func (c *Cipher) DecryptJSONBTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, aad string, stored []byte) ([]byte, error) {
	encoded, encrypted, err := extractEncryptedJSONB(stored)
	if err != nil {
		return nil, err
	}
	if !encrypted {
		return stored, nil
	}
	key, err := c.ReadKeyTx(ctx, tx, userID)
	if err != nil {
		return nil, err
	}
	return key.decryptEncodedBytes(aad, encoded)
}

// DecryptBytesTx decrypts stored bytes when prefixed with the envelope header, returning legacy plaintext unchanged.
func (c *Cipher) DecryptBytesTx(ctx context.Context, tx pgx.Tx, userID uuid.UUID, aad string, stored []byte) ([]byte, error) {
	if !bytes.HasPrefix(stored, []byte(ciphertextPrefix)) {
		return stored, nil
	}
	key, err := c.ReadKeyTx(ctx, tx, userID)
	if err != nil {
		return nil, err
	}
	return key.DecryptBytes(aad, stored)
}

// EncryptString encrypts non-empty plaintext into an "enc:v1:<base64>" string; empty strings stay empty.
func (k *UserKey) EncryptString(aad, plaintext string) (string, error) {
	if k == nil || plaintext == "" {
		return plaintext, nil
	}
	sealed, err := k.seal([]byte(aad), []byte(plaintext))
	if err != nil {
		return "", err
	}
	return ciphertextPrefix + base64.StdEncoding.EncodeToString(sealed), nil
}

// DecryptString decrypts an "enc:v1:<base64>" ciphertext string; legacy plaintext without the prefix is returned as-is.
func (k *UserKey) DecryptString(aad, stored string) (string, error) {
	encoded, ok := strings.CutPrefix(stored, ciphertextPrefix)
	if !ok {
		return stored, nil
	}
	plain, err := k.decryptEncodedBytes(aad, encoded)
	if err != nil {
		return "", err
	}
	return string(plain), nil
}

// EncryptOptionalString encrypts a non-nil, non-empty string pointer; nil and empty stay unchanged.
func (k *UserKey) EncryptOptionalString(aad string, plaintext *string) (*string, error) {
	if plaintext == nil {
		return nil, nil
	}
	enc, err := k.EncryptString(aad, *plaintext)
	if err != nil {
		return nil, err
	}
	return new(enc), nil
}

// DecryptOptionalString decrypts a non-nil optional ciphertext string pointer.
func (k *UserKey) DecryptOptionalString(aad string, stored *string) (*string, error) {
	if stored == nil {
		return nil, nil
	}
	plain, err := k.DecryptString(aad, *stored)
	if err != nil {
		return nil, err
	}
	return new(plain), nil
}

// EncryptJSONB wraps non-empty JSON bytes inside {"_enc_v1":"<base64>"}; empty or {} stays {}.
func (k *UserKey) EncryptJSONB(aad string, rawJSON []byte) ([]byte, error) {
	trimmed := bytes.TrimSpace(rawJSON)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("{}")) {
		return []byte("{}"), nil
	}
	if k == nil {
		return rawJSON, nil
	}
	sealed, err := k.seal([]byte(aad), trimmed)
	if err != nil {
		return nil, err
	}
	return json.Marshal(struct {
		Ciphertext string `json:"_enc_v1"`
	}{
		Ciphertext: base64.StdEncoding.EncodeToString(sealed),
	})
}

// DecryptJSONB decrypts a {"_enc_v1":"<base64>"} JSONB wrapper; legacy plaintext JSONB is returned as-is.
func (k *UserKey) DecryptJSONB(aad string, stored []byte) ([]byte, error) {
	encoded, encrypted, err := extractEncryptedJSONB(stored)
	if err != nil {
		return nil, err
	}
	if !encrypted {
		return stored, nil
	}
	return k.decryptEncodedBytes(aad, encoded)
}

// EncryptBytes seals non-empty raw bytes with a binary "enc:v1:" prefix for BYTEA columns.
func (k *UserKey) EncryptBytes(aad string, plaintext []byte) ([]byte, error) {
	if k == nil || len(plaintext) == 0 {
		return plaintext, nil
	}
	sealed, err := k.seal([]byte(aad), plaintext)
	if err != nil {
		return nil, err
	}
	out := make([]byte, len(ciphertextPrefix)+len(sealed))
	copy(out, ciphertextPrefix)
	copy(out[len(ciphertextPrefix):], sealed)
	return out, nil
}

// DecryptBytes opens a binary "enc:v1:" BYTEA ciphertext; legacy plaintext bytes without the prefix are returned as-is.
func (k *UserKey) DecryptBytes(aad string, stored []byte) ([]byte, error) {
	raw, ok := bytes.CutPrefix(stored, []byte(ciphertextPrefix))
	if !ok {
		return stored, nil
	}
	return k.open([]byte(aad), raw)
}

func (k *UserKey) decryptEncodedBytes(aad, encoded string) ([]byte, error) {
	if k == nil {
		return nil, ErrKeyNotFound
	}
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil, fmt.Errorf("%w: decode base64: %w", ErrDecryptFailed, err)
	}
	return k.open([]byte(aad), raw)
}

func (k *UserKey) seal(aad, plaintext []byte) ([]byte, error) {
	nonce := make([]byte, k.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, fmt.Errorf("generate gcm nonce: %w", err)
	}
	return k.aead.Seal(nonce, nonce, plaintext, aad), nil
}

func (k *UserKey) open(aad, raw []byte) ([]byte, error) {
	if k == nil {
		return nil, ErrKeyNotFound
	}
	nonceSize := k.aead.NonceSize()
	if len(raw) < nonceSize+k.aead.Overhead() {
		return nil, fmt.Errorf("%w: ciphertext too short", ErrDecryptFailed)
	}
	plain, err := k.aead.Open(nil, raw[:nonceSize], raw[nonceSize:], aad)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrDecryptFailed, err)
	}
	return plain, nil
}

func (c *Cipher) getCached(userID uuid.UUID) (cipher.AEAD, bool) {
	now := c.now()
	c.mu.RLock()
	entry, ok := c.entries[userID]
	c.mu.RUnlock()
	if !ok || !entry.expiresAt.After(now) {
		return nil, false
	}
	return entry.aead, true
}

func (c *Cipher) putCached(userID uuid.UUID, aead cipher.AEAD) {
	now := c.now()
	c.mu.Lock()
	defer c.mu.Unlock()

	if len(c.entries) >= c.maxEntries {
		for k, v := range c.entries {
			if !v.expiresAt.After(now) {
				delete(c.entries, k)
			}
		}
		if len(c.entries) >= c.maxEntries {
			clear(c.entries)
		}
	}
	c.entries[userID] = cachedAEAD{
		aead:      aead,
		expiresAt: now.Add(c.cacheTTL),
	}
}

func (c *Cipher) unwrapToAEAD(ctx context.Context, userID uuid.UUID, wrapped []byte) (cipher.AEAD, error) {
	dek, err := c.wrapper.Unwrap(ctx, wrapped, userDEKAAD(userID))
	if err != nil {
		return nil, fmt.Errorf("unwrap user dek: %w", err)
	}
	return newAESGCM(dek)
}

func newAESGCM(dek []byte) (cipher.AEAD, error) {
	if len(dek) != dekSize {
		return nil, fmt.Errorf("dek must be %d bytes, got %d", dekSize, len(dek))
	}
	block, err := aes.NewCipher(dek)
	if err != nil {
		return nil, fmt.Errorf("init aes cipher: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("init gcm cipher: %w", err)
	}
	return aead, nil
}

func extractEncryptedJSONB(stored []byte) (string, bool, error) {
	trimmed := bytes.TrimSpace(stored)
	if len(trimmed) == 0 || !bytes.Contains(trimmed, []byte(`"`+wrappedJSONKey+`"`)) {
		return "", false, nil
	}
	var obj map[string]any
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return "", false, nil
	}
	if len(obj) != 1 {
		return "", false, nil
	}
	rawVal, ok := obj[wrappedJSONKey]
	if !ok {
		return "", false, nil
	}
	encoded, ok := rawVal.(string)
	if !ok || encoded == "" {
		return "", false, fmt.Errorf("%w: invalid encrypted jsonb wrapper", ErrDecryptFailed)
	}
	return encoded, true, nil
}
