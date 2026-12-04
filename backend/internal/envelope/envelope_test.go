package envelope_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"errors"
	"hash/crc32"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"uuid"

	"cloud.google.com/go/kms/apiv1/kmspb"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/api/option"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/protobuf/types/known/wrapperspb"

	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/envelope"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
)

var (
	migrateOnce sync.Once
	migrateErr  error
)

func openAppPool(t *testing.T) *pgxpool.Pool {
	t.Helper()

	migrateOnce.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		migrateErr = db.Migrate(ctx, cmp.Or(os.Getenv("MIGRATOR_DATABASE_URL"), defaultMigratorURL))
	})
	if migrateErr != nil {
		t.Fatalf("db.Migrate failed: %v", migrateErr)
	}

	pool, err := db.Open(t.Context(), cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL))
	if err != nil {
		t.Fatalf("db.Open as app_user failed: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

func seedUser(t *testing.T, pool *pgxpool.Pool) uuid.UUID {
	t.Helper()

	userID := uuid.NewV7()
	err := db.WithTenantTx(t.Context(), pool, userID, func(tx pgx.Tx) error {
		_, execErr := tx.Exec(t.Context(),
			"INSERT INTO users (id, display_name) VALUES ($1, $2)",
			userID.String(), "Envelope User",
		)
		return execErr
	})
	if err != nil {
		t.Fatalf("seed user %s: %v", userID, err)
	}

	t.Cleanup(func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(cleanupCtx, pool, userID, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(cleanupCtx, "DELETE FROM users WHERE id = $1", userID.String())
			return execErr
		})
	})
	return userID
}

type countingWrapper struct {
	inner       envelope.KeyWrapper
	wrapCalls   atomic.Int32
	unwrapCalls atomic.Int32
}

func (w *countingWrapper) Wrap(ctx context.Context, plaintext, aad []byte) ([]byte, string, error) {
	w.wrapCalls.Add(1)
	return w.inner.Wrap(ctx, plaintext, aad)
}

func (w *countingWrapper) Unwrap(ctx context.Context, ciphertext, aad []byte) ([]byte, error) {
	w.unwrapCalls.Add(1)
	return w.inner.Unwrap(ctx, ciphertext, aad)
}

func TestValidateKMSKeyName(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name    string
		keyName string
		wantErr bool
	}{
		{
			name:    "accepts canonical regional symmetric key resource name",
			keyName: "projects/reflection-read/locations/europe-west4/keyRings/reflection-read-keyring/cryptoKeys/user-dek-kek",
		},
		{
			name:    "rejects empty key name",
			keyName: "",
			wantErr: true,
		},
		{
			name:    "rejects cryptoKeyVersion path instead of cryptoKey",
			keyName: "projects/reflection-read/locations/europe-west4/keyRings/ring/cryptoKeys/key/cryptoKeyVersions/1",
			wantErr: true,
		},
		{
			name:    "rejects wrong segment prefix",
			keyName: "projects/reflection-read/regions/europe-west4/keyRings/ring/cryptoKeys/key",
			wantErr: true,
		},
		{
			name:    "rejects empty path segment",
			keyName: "projects/reflection-read/locations//keyRings/ring/cryptoKeys/key",
			wantErr: true,
		},
		{
			name:    "rejects whitespace in key name",
			keyName: "projects/reflection-read/locations/europe-west4/keyRings/ring/cryptoKeys/user dek",
			wantErr: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			err := envelope.ValidateKMSKeyName(tc.keyName)
			if tc.wantErr && err == nil {
				t.Fatalf("ValidateKMSKeyName(%q) = nil, want error", tc.keyName)
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("ValidateKMSKeyName(%q) = %v, want nil", tc.keyName, err)
			}
		})
	}
}

func TestLocalKeyWrapper(t *testing.T) {
	t.Parallel()

	if _, err := envelope.NewLocalKeyWrapper([]byte("short")); err == nil {
		t.Fatal("NewLocalKeyWrapper accepted short key")
	}

	wrapper, err := envelope.NewLocalKeyWrapper(bytes.Repeat([]byte{0x42}, 32))
	if err != nil {
		t.Fatalf("NewLocalKeyWrapper: %v", err)
	}

	dek := make([]byte, 32)
	if _, err := rand.Read(dek); err != nil {
		t.Fatalf("rand.Read: %v", err)
	}
	aad := []byte("user_dek:" + uuid.NewV7().String())

	wrapped, ver, err := wrapper.Wrap(t.Context(), dek, aad)
	if err != nil {
		t.Fatalf("Wrap: %v", err)
	}
	if ver == "" {
		t.Fatal("Wrap returned empty key version")
	}
	if bytes.Equal(wrapped, dek) {
		t.Fatal("wrapped DEK must not equal plaintext DEK")
	}

	unwrapped, err := wrapper.Unwrap(t.Context(), wrapped, aad)
	if err != nil {
		t.Fatalf("Unwrap: %v", err)
	}
	if !bytes.Equal(unwrapped, dek) {
		t.Fatal("unwrapped DEK does not match original")
	}

	badCases := []struct {
		name       string
		ciphertext []byte
		aad        []byte
	}{
		{
			name:       "rejects wrong AAD",
			ciphertext: wrapped,
			aad:        []byte("user_dek:wrong-user"),
		},
		{
			name: "rejects tampered ciphertext",
			ciphertext: func() []byte {
				cp := bytes.Clone(wrapped)
				cp[len(cp)-1] ^= 0xff
				return cp
			}(),
			aad: aad,
		},
		{
			name:       "rejects truncated ciphertext",
			ciphertext: wrapped[:8],
			aad:        aad,
		},
	}

	for _, tc := range badCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			if _, err := wrapper.Unwrap(t.Context(), tc.ciphertext, tc.aad); err == nil {
				t.Fatalf("Unwrap(%s) succeeded, want error", tc.name)
			}
		})
	}
}

type fakeKMSServer struct {
	kmspb.UnimplementedKeyManagementServiceServer
	local                *envelope.LocalKeyWrapper
	keyName              string
	corruptEncryptCRC    bool
	unverifiedEncryptCRC bool
	corruptDecryptCRC    bool
	shortDecryptPlain    bool
}

func (s *fakeKMSServer) Encrypt(ctx context.Context, req *kmspb.EncryptRequest) (*kmspb.EncryptResponse, error) {
	if req.GetName() != s.keyName {
		return nil, errors.New("unexpected key name")
	}
	ct, _, err := s.local.Wrap(ctx, req.GetPlaintext(), req.GetAdditionalAuthenticatedData())
	if err != nil {
		return nil, err
	}
	table := crc32.MakeTable(crc32.Castagnoli)
	ctCRC := int64(crc32.Checksum(ct, table))
	if s.corruptEncryptCRC {
		ctCRC ^= 1
	}
	verified := !s.unverifiedEncryptCRC
	return &kmspb.EncryptResponse{
		Name:                    s.keyName + "/cryptoKeyVersions/1",
		Ciphertext:              ct,
		CiphertextCrc32C:        wrapperspb.Int64(ctCRC),
		VerifiedPlaintextCrc32C: verified,
		VerifiedAdditionalAuthenticatedDataCrc32C: verified,
	}, nil
}

func (s *fakeKMSServer) Decrypt(ctx context.Context, req *kmspb.DecryptRequest) (*kmspb.DecryptResponse, error) {
	if req.GetName() != s.keyName {
		return nil, errors.New("unexpected key name")
	}
	pt, err := s.local.Unwrap(ctx, req.GetCiphertext(), req.GetAdditionalAuthenticatedData())
	if err != nil {
		return nil, err
	}
	if s.shortDecryptPlain {
		pt = pt[:16]
	}
	table := crc32.MakeTable(crc32.Castagnoli)
	ptCRC := int64(crc32.Checksum(pt, table))
	if s.corruptDecryptCRC {
		ptCRC ^= 1
	}
	return &kmspb.DecryptResponse{
		Plaintext:       pt,
		PlaintextCrc32C: wrapperspb.Int64(ptCRC),
	}, nil
}

func TestKMSKeyWrapper(t *testing.T) {
	t.Parallel()

	const keyName = "projects/reflection-read/locations/europe-west4/keyRings/reflection-read-keyring/cryptoKeys/user-dek-kek"
	local, err := envelope.NewLocalKeyWrapper(bytes.Repeat([]byte{0x19}, 32))
	if err != nil {
		t.Fatalf("NewLocalKeyWrapper: %v", err)
	}

	newClient := func(t *testing.T, srvImpl *fakeKMSServer) *envelope.KMSKeyWrapper {
		t.Helper()
		var lc net.ListenConfig
		lis, err := lc.Listen(t.Context(), "tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatalf("net.Listen: %v", err)
		}
		grpcSrv := grpc.NewServer()
		kmspb.RegisterKeyManagementServiceServer(grpcSrv, srvImpl)
		go func() {
			_ = grpcSrv.Serve(lis)
		}()
		t.Cleanup(grpcSrv.Stop)

		wrapper, err := envelope.NewKMSKeyWrapper(
			t.Context(),
			keyName,
			option.WithEndpoint(lis.Addr().String()),
			option.WithoutAuthentication(),
			option.WithGRPCDialOption(grpc.WithTransportCredentials(insecure.NewCredentials())),
		)
		if err != nil {
			t.Fatalf("NewKMSKeyWrapper: %v", err)
		}
		t.Cleanup(func() {
			_ = wrapper.Close()
		})
		return wrapper
	}

	dek := bytes.Repeat([]byte{0x77}, 32)
	aad := []byte("user_dek:" + uuid.NewV7().String())

	t.Run("wraps and unwraps DEK with CRC32C and AAD verification", func(t *testing.T) {
		t.Parallel()

		wrapper := newClient(t, &fakeKMSServer{local: local, keyName: keyName})
		ct, version, err := wrapper.Wrap(t.Context(), dek, aad)
		if err != nil {
			t.Fatalf("Wrap: %v", err)
		}
		if version != keyName+"/cryptoKeyVersions/1" {
			t.Fatalf("key version = %q, want %q", version, keyName+"/cryptoKeyVersions/1")
		}

		got, err := wrapper.Unwrap(t.Context(), ct, aad)
		if err != nil {
			t.Fatalf("Unwrap: %v", err)
		}
		if !bytes.Equal(got, dek) {
			t.Fatal("unwrapped DEK mismatch")
		}
	})

	integrityCases := []struct {
		name string
		srv  *fakeKMSServer
		step string
	}{
		{
			name: "rejects corrupted ciphertext CRC32C from KMS Encrypt",
			srv:  &fakeKMSServer{local: local, keyName: keyName, corruptEncryptCRC: true},
			step: "wrap",
		},
		{
			name: "rejects unverified request CRC32C flags from KMS Encrypt",
			srv:  &fakeKMSServer{local: local, keyName: keyName, unverifiedEncryptCRC: true},
			step: "wrap",
		},
		{
			name: "rejects corrupted plaintext CRC32C from KMS Decrypt",
			srv:  &fakeKMSServer{local: local, keyName: keyName, corruptDecryptCRC: true},
			step: "unwrap",
		},
		{
			name: "rejects non-32-byte plaintext from KMS Decrypt",
			srv:  &fakeKMSServer{local: local, keyName: keyName, shortDecryptPlain: true},
			step: "unwrap",
		},
	}

	for _, tc := range integrityCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			wrapper := newClient(t, tc.srv)
			if tc.step == "wrap" {
				if _, _, err := wrapper.Wrap(t.Context(), dek, aad); err == nil {
					t.Fatal("Wrap succeeded, want integrity error")
				}
				return
			}
			ct, _, err := local.Wrap(t.Context(), dek, aad)
			if err != nil {
				t.Fatalf("local.Wrap: %v", err)
			}
			if _, err := wrapper.Unwrap(t.Context(), ct, aad); err == nil {
				t.Fatal("Unwrap succeeded, want integrity error")
			}
		})
	}
}

func TestCipherEnvelopeAndCryptoShredding(t *testing.T) {
	pool := openAppPool(t)
	local, err := envelope.NewLocalKeyWrapper(bytes.Repeat([]byte{0x33}, 32))
	if err != nil {
		t.Fatalf("NewLocalKeyWrapper: %v", err)
	}

	t.Run("encrypts strings, optional strings, JSONB, and bytes with strict AAD binding", func(t *testing.T) {
		userA := seedUser(t, pool)
		userB := seedUser(t, pool)
		cw := &countingWrapper{inner: local}
		cipher, err := envelope.NewCipher(&envelope.Config{Wrapper: cw})
		if err != nil {
			t.Fatalf("NewCipher: %v", err)
		}

		ctx := t.Context()
		noteID := uuid.NewV7().String()
		refID := uuid.NewV7().String()

		var (
			encEmpty      string
			encLiteralPfx string
			encNote       string
			encOpt        *string
			encJSON       []byte
			encBytes      []byte
		)
		err = db.WithTenantWriteTx(ctx, pool, userA, func(tx pgx.Tx) error {
			key, err := cipher.WriteKeyTx(ctx, tx, userA)
			if err != nil {
				return err
			}
			if encEmpty, err = key.EncryptString(envelope.FieldAAD(userA, "notes", noteID, "content"), ""); err != nil {
				return err
			}
			if encLiteralPfx, err = key.EncryptString(envelope.FieldAAD(userA, "notes", noteID, "content"), "enc:v1:literal-user-text"); err != nil {
				return err
			}
			if encNote, err = key.EncryptString(envelope.FieldAAD(userA, "notes", noteID, "content"), "Private reading reflection with UTF-8: żółć"); err != nil {
				return err
			}
			if encOpt, err = key.EncryptOptionalString(envelope.FieldAAD(userA, "users", userA.String(), "bio"), new("Staff engineer reading philosophy")); err != nil {
				return err
			}
			if encJSON, err = key.EncryptJSONB(envelope.FieldAAD(userA, "reflections", refID, "sections"), []byte(`{"what_stayed":"Focus beats speed"}`)); err != nil {
				return err
			}
			if encBytes, err = key.EncryptBytes(envelope.FieldAAD(userA, "idempotency_keys", "key-12345678", "response_payload"), []byte(`{"note":"secret"}`)); err != nil {
				return err
			}
			return nil
		})
		if err != nil {
			t.Fatalf("encrypt tx: %v", err)
		}

		if encEmpty != "" {
			t.Fatalf("empty string encrypted to %q, want empty string", encEmpty)
		}
		if !strings.HasPrefix(encNote, "enc:v1:") || strings.Contains(encNote, "Private reading") {
			t.Fatalf("encrypted note = %q, want enc:v1: ciphertext without plaintext", encNote)
		}
		if !strings.HasPrefix(encLiteralPfx, "enc:v1:") || strings.Contains(encLiteralPfx, "literal-user-text") {
			t.Fatalf("literal prefix plaintext was not encrypted: %q", encLiteralPfx)
		}
		if encOpt == nil || !strings.HasPrefix(*encOpt, "enc:v1:") || strings.Contains(*encOpt, "philosophy") {
			t.Fatalf("encrypted optional bio = %v, want enc:v1: ciphertext", encOpt)
		}
		if !strings.Contains(string(encJSON), `"_enc_v1"`) || strings.Contains(string(encJSON), "Focus beats speed") {
			t.Fatalf("encrypted JSONB = %s, want _enc_v1 wrapper without plaintext", encJSON)
		}
		if bytes.Contains(encBytes, []byte("secret")) {
			t.Fatalf("encrypted bytes leaked plaintext: %q", encBytes)
		}

		// Read back via read-only snapshot transaction and verify round-trip and AAD mismatches.
		err = db.WithTenantSnapshotTx(ctx, pool, userA, func(tx pgx.Tx) error {
			gotNote, err := cipher.DecryptStringTx(ctx, tx, userA, envelope.FieldAAD(userA, "notes", noteID, "content"), encNote)
			if err != nil {
				return err
			}
			if gotNote != "Private reading reflection with UTF-8: żółć" {
				t.Fatalf("decrypted note = %q, want original", gotNote)
			}

			gotLiteral, err := cipher.DecryptStringTx(ctx, tx, userA, envelope.FieldAAD(userA, "notes", noteID, "content"), encLiteralPfx)
			if err != nil {
				return err
			}
			if gotLiteral != "enc:v1:literal-user-text" {
				t.Fatalf("decrypted literal prefix = %q, want enc:v1:literal-user-text", gotLiteral)
			}

			gotOpt, err := cipher.DecryptOptionalStringTx(ctx, tx, userA, envelope.FieldAAD(userA, "users", userA.String(), "bio"), encOpt)
			if err != nil {
				return err
			}
			if gotOpt == nil || *gotOpt != "Staff engineer reading philosophy" {
				t.Fatalf("decrypted optional bio = %v, want original", gotOpt)
			}

			// Simulate PostgreSQL JSONB whitespace formatting.
			formattedJSON := bytes.Replace(encJSON, []byte(`":"`), []byte(`": "`), 1)
			gotJSON, err := cipher.DecryptJSONBTx(ctx, tx, userA, envelope.FieldAAD(userA, "reflections", refID, "sections"), formattedJSON)
			if err != nil {
				return err
			}
			if string(gotJSON) != `{"what_stayed":"Focus beats speed"}` {
				t.Fatalf("decrypted JSONB = %s, want original", gotJSON)
			}

			gotBytes, err := cipher.DecryptBytesTx(ctx, tx, userA, envelope.FieldAAD(userA, "idempotency_keys", "key-12345678", "response_payload"), encBytes)
			if err != nil {
				return err
			}
			if string(gotBytes) != `{"note":"secret"}` {
				t.Fatalf("decrypted bytes = %s, want original", gotBytes)
			}

			// Wrong column / wrong row AAD must fail closed.
			if _, err := cipher.DecryptStringTx(ctx, tx, userA, envelope.FieldAAD(userA, "notes", uuid.NewV7().String(), "content"), encNote); !errors.Is(err, envelope.ErrDecryptFailed) {
				t.Fatalf("wrong row AAD error = %v, want ErrDecryptFailed", err)
			}
			if _, err := cipher.DecryptStringTx(ctx, tx, userA, envelope.FieldAAD(userA, "reflection_actions", noteID, "text"), encNote); !errors.Is(err, envelope.ErrDecryptFailed) {
				t.Fatalf("wrong table/column AAD error = %v, want ErrDecryptFailed", err)
			}
			return nil
		})
		if err != nil {
			t.Fatalf("decrypt snapshot tx: %v", err)
		}

		// Tenant B with its own DEK must not decrypt Tenant A's ciphertext.
		err = db.WithTenantWriteTx(ctx, pool, userB, func(tx pgx.Tx) error {
			keyB, err := cipher.WriteKeyTx(ctx, tx, userB)
			if err != nil {
				return err
			}
			if _, err := keyB.DecryptString(envelope.FieldAAD(userA, "notes", noteID, "content"), encNote); !errors.Is(err, envelope.ErrDecryptFailed) {
				t.Fatalf("cross-tenant decrypt error = %v, want ErrDecryptFailed", err)
			}
			return nil
		})
		if err != nil {
			t.Fatalf("tenant B isolation tx: %v", err)
		}
	})

	t.Run("caches unwrapped DEK within TTL and unwraps again after TTL expiry", func(t *testing.T) {
		userID := seedUser(t, pool)
		cw := &countingWrapper{inner: local}
		now := time.Date(2026, 12, 4, 14, 0, 0, 0, time.UTC)
		cipher, err := envelope.NewCipher(&envelope.Config{
			Wrapper:  cw,
			CacheTTL: 5 * time.Minute,
			Now:      func() time.Time { return now },
		})
		if err != nil {
			t.Fatalf("NewCipher: %v", err)
		}

		ctx := t.Context()
		aad := envelope.FieldAAD(userID, "notes", uuid.NewV7().String(), "content")
		var ct string
		err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			key, err := cipher.WriteKeyTx(ctx, tx, userID)
			if err != nil {
				return err
			}
			ct, err = key.EncryptString(aad, "cached dek check")
			return err
		})
		if err != nil {
			t.Fatalf("write tx: %v", err)
		}
		if cw.wrapCalls.Load() != 1 {
			t.Fatalf("wrapCalls = %d, want 1", cw.wrapCalls.Load())
		}

		// First read loads committed wrapped_dek and unwraps once.
		for range 3 {
			err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
				got, decErr := cipher.DecryptStringTx(ctx, tx, userID, aad, ct)
				if decErr != nil {
					return decErr
				}
				if got != "cached dek check" {
					t.Fatalf("got = %q, want cached dek check", got)
				}
				return nil
			})
			if err != nil {
				t.Fatalf("cached read: %v", err)
			}
		}
		if cw.unwrapCalls.Load() != 1 {
			t.Fatalf("unwrapCalls during TTL = %d, want 1", cw.unwrapCalls.Load())
		}

		// Advance past TTL: next read must unwrap again.
		now = now.Add(6 * time.Minute)
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			_, decErr := cipher.DecryptStringTx(ctx, tx, userID, aad, ct)
			return decErr
		})
		if err != nil {
			t.Fatalf("post-expiry read: %v", err)
		}
		if cw.unwrapCalls.Load() != 2 {
			t.Fatalf("unwrapCalls after TTL = %d, want 2", cw.unwrapCalls.Load())
		}
	})

	t.Run("crypto-shredding deletes user_keys and renders snapshotted ciphertext undecryptable", func(t *testing.T) {
		userID := seedUser(t, pool)
		cipher, err := envelope.NewCipher(&envelope.Config{Wrapper: local})
		if err != nil {
			t.Fatalf("NewCipher: %v", err)
		}

		ctx := t.Context()
		aad := envelope.FieldAAD(userID, "notes", uuid.NewV7().String(), "content")
		var snapshotCiphertext string
		err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			key, err := cipher.WriteKeyTx(ctx, tx, userID)
			if err != nil {
				return err
			}
			snapshotCiphertext, err = key.EncryptString(aad, "sensitive backup payload")
			return err
		})
		if err != nil {
			t.Fatalf("encrypt: %v", err)
		}

		// Warm cache before shredding to prove Evict clears cached DEK too.
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			_, decErr := cipher.DecryptStringTx(ctx, tx, userID, aad, snapshotCiphertext)
			return decErr
		})
		if err != nil {
			t.Fatalf("warm cache decrypt: %v", err)
		}

		err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			return cipher.DeleteUserKeyTx(ctx, tx, userID)
		})
		if err != nil {
			t.Fatalf("DeleteUserKeyTx: %v", err)
		}
		cipher.Evict(userID)

		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			_, decErr := cipher.DecryptStringTx(ctx, tx, userID, aad, snapshotCiphertext)
			return decErr
		})
		if !errors.Is(err, envelope.ErrKeyNotFound) {
			t.Fatalf("decrypt after crypto-shredding = %v, want ErrKeyNotFound", err)
		}
	})

	t.Run("does not cache newly generated DEK if transaction rolls back", func(t *testing.T) {
		userID := seedUser(t, pool)
		cipher, err := envelope.NewCipher(&envelope.Config{Wrapper: local})
		if err != nil {
			t.Fatalf("NewCipher: %v", err)
		}

		ctx := t.Context()
		aad := envelope.FieldAAD(userID, "notes", uuid.NewV7().String(), "content")
		var rolledBackCiphertext string
		errAbort := errors.New("rollback tx")

		err = db.WithTenantWriteTx(ctx, pool, userID, func(tx pgx.Tx) error {
			key, err := cipher.WriteKeyTx(ctx, tx, userID)
			if err != nil {
				return err
			}
			rolledBackCiphertext, err = key.EncryptString(aad, "rolled back secret")
			if err != nil {
				return err
			}
			// Simulate intra-tx second WriteKeyTx (saveIdempotencyTx) and ReadKeyTx (LoadProfileTx) before rollback.
			if _, err := cipher.WriteKeyTx(ctx, tx, userID); err != nil {
				return err
			}
			if _, err := cipher.ReadKeyTx(ctx, tx, userID); err != nil {
				return err
			}
			return errAbort
		})
		if !errors.Is(err, errAbort) {
			t.Fatalf("rollback tx err = %v, want %v", err, errAbort)
		}

		// Because user_keys insert rolled back, no cached DEK may remain.
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			_, decErr := cipher.DecryptStringTx(ctx, tx, userID, aad, rolledBackCiphertext)
			return decErr
		})
		if !errors.Is(err, envelope.ErrKeyNotFound) {
			t.Fatalf("decrypt rolled-back ciphertext = %v, want ErrKeyNotFound", err)
		}
	})

	t.Run("handles legacy plaintext rows transparently and fails closed when nil cipher sees ciphertext", func(t *testing.T) {
		userID := seedUser(t, pool)
		cipher, err := envelope.NewCipher(&envelope.Config{Wrapper: local})
		if err != nil {
			t.Fatalf("NewCipher: %v", err)
		}
		ctx := t.Context()
		aad := envelope.FieldAAD(userID, "notes", uuid.NewV7().String(), "content")

		// Legacy plaintext requires no user_keys row in read-only snapshot tx.
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			got, decErr := cipher.DecryptStringTx(ctx, tx, userID, aad, "legacy unencrypted note")
			if decErr != nil {
				return decErr
			}
			if got != "legacy unencrypted note" {
				t.Fatalf("got = %q, want legacy unencrypted note", got)
			}

			var nilCipher *envelope.Cipher
			gotNil, decErr := nilCipher.DecryptStringTx(ctx, tx, userID, aad, "legacy unencrypted note")
			if decErr != nil {
				return decErr
			}
			if gotNil != "legacy unencrypted note" {
				t.Fatalf("nilCipher legacy got = %q, want legacy unencrypted note", gotNil)
			}

			if _, decErr := nilCipher.DecryptStringTx(ctx, tx, userID, aad, "enc:v1:AAAA"); !errors.Is(decErr, envelope.ErrKeyNotFound) {
				t.Fatalf("nilCipher ciphertext error = %v, want ErrKeyNotFound", decErr)
			}
			if _, decErr := nilCipher.DecryptJSONBTx(ctx, tx, userID, aad, []byte(`{"_enc_v1":"AAAA"}`)); !errors.Is(decErr, envelope.ErrKeyNotFound) {
				t.Fatalf("nilCipher JSONB ciphertext error = %v, want ErrKeyNotFound", decErr)
			}
			if _, decErr := nilCipher.DecryptBytesTx(ctx, tx, userID, aad, []byte("enc:v1:AAAA")); !errors.Is(decErr, envelope.ErrKeyNotFound) {
				t.Fatalf("nilCipher bytes ciphertext error = %v, want ErrKeyNotFound", decErr)
			}
			return nil
		})
		if err != nil {
			t.Fatalf("legacy plaintext check: %v", err)
		}
	})

	t.Run("converges on one persisted DEK under concurrent first writes", func(t *testing.T) {
		userID := seedUser(t, pool)
		cipher, err := envelope.NewCipher(&envelope.Config{Wrapper: local})
		if err != nil {
			t.Fatalf("NewCipher: %v", err)
		}
		ctx := t.Context()

		const workers = 4
		ciphertexts := make([]string, workers)
		aads := make([]string, workers)
		errs := make([]error, workers)
		start := make(chan struct{})

		var wg sync.WaitGroup
		for i := range workers {
			aads[i] = envelope.FieldAAD(userID, "notes", uuid.NewV7().String(), "content")
			wg.Go(func() {
				<-start
				errs[i] = db.WithTenantTx(ctx, pool, userID, func(tx pgx.Tx) error {
					key, keyErr := cipher.WriteKeyTx(ctx, tx, userID)
					if keyErr != nil {
						return keyErr
					}
					ct, encErr := key.EncryptString(aads[i], "concurrent-note")
					if encErr != nil {
						return encErr
					}
					ciphertexts[i] = ct
					return nil
				})
			})
		}
		close(start)
		wg.Wait()

		for i, wErr := range errs {
			if wErr != nil {
				t.Fatalf("worker %d failed: %v", i, wErr)
			}
		}

		// Every concurrently encrypted value must decrypt with the single persisted user_keys row.
		cipher.Evict(userID)
		err = db.WithTenantSnapshotTx(ctx, pool, userID, func(tx pgx.Tx) error {
			for i := range workers {
				got, decErr := cipher.DecryptStringTx(ctx, tx, userID, aads[i], ciphertexts[i])
				if decErr != nil {
					return decErr
				}
				if got != "concurrent-note" {
					t.Fatalf("worker %d decrypted = %q, want concurrent-note", i, got)
				}
			}
			return nil
		})
		if err != nil {
			t.Fatalf("decrypt concurrent writes: %v", err)
		}
	})
}
