package vault_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"sync"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/server"
	"github.com/rustatian/reflection_read/backend/internal/vault"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
)

var runMigrations = sync.OnceValue(func() error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	migratorDSN := cmp.Or(os.Getenv("MIGRATOR_DATABASE_URL"), defaultMigratorURL)
	return db.Migrate(ctx, migratorDSN)
})

func TestVaultInputValidation(t *testing.T) {
	validSalt := bytes.Repeat([]byte{0x11}, vault.RecoverySaltBytes)
	validWrapped := make([]byte, vault.WrappedMasterKeyV1Bytes)
	validWrapped[0] = vault.EnvelopeVersionV1

	svc := vault.NewService(&vault.ServiceConfig{Pool: &pgxpool.Pool{}})
	uid := uuid.NewV7()

	createCases := []struct {
		name  string
		input *vault.CreateVaultInput
	}{
		{name: "nil input", input: nil},
		{name: "unsupported vault version 0", input: &vault.CreateVaultInput{VaultVersion: 0, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt, WrappedMasterKey: validWrapped}},
		{name: "unsupported vault version 2", input: &vault.CreateVaultInput{VaultVersion: 2, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt, WrappedMasterKey: validWrapped}},
		{name: "unsupported kdf id", input: &vault.CreateVaultInput{VaultVersion: 1, KDFID: "pbkdf2-v1", RecoverySalt: validSalt, WrappedMasterKey: validWrapped}},
		{name: "short recovery salt", input: &vault.CreateVaultInput{VaultVersion: 1, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt[:16], WrappedMasterKey: validWrapped}},
		{name: "wrong wrapped key length", input: &vault.CreateVaultInput{VaultVersion: 1, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt, WrappedMasterKey: validWrapped[:60]}},
		{name: "wrong envelope version byte", input: &vault.CreateVaultInput{VaultVersion: 1, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt, WrappedMasterKey: append([]byte{0x02}, validWrapped[1:]...)}},
	}

	for _, tc := range createCases {
		t.Run("create_"+tc.name, func(t *testing.T) {
			_, err := svc.CreateVault(t.Context(), uid, tc.input)
			if !errors.Is(err, vault.ErrInvalidInput) {
				t.Fatalf("CreateVault(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}

	rotateCases := []struct {
		name  string
		input *vault.RotateRecoveryKeyInput
	}{
		{name: "nil input", input: nil},
		{name: "zero expected version", input: &vault.RotateRecoveryKeyInput{ExpectedRecoveryKeyVersion: 0, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt, WrappedMasterKey: validWrapped}},
		{name: "overflow expected version", input: &vault.RotateRecoveryKeyInput{ExpectedRecoveryKeyVersion: 1 << 31, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt, WrappedMasterKey: validWrapped}},
		{name: "unsupported kdf id", input: &vault.RotateRecoveryKeyInput{ExpectedRecoveryKeyVersion: 1, KDFID: "argon2id-v1", RecoverySalt: validSalt, WrappedMasterKey: validWrapped}},
		{name: "short salt", input: &vault.RotateRecoveryKeyInput{ExpectedRecoveryKeyVersion: 1, KDFID: vault.KDFIDHKDFSHA256V1, RecoverySalt: validSalt[:31], WrappedMasterKey: validWrapped}},
	}

	for _, tc := range rotateCases {
		t.Run("rotate_"+tc.name, func(t *testing.T) {
			_, err := svc.RotateRecoveryKey(t.Context(), uid, tc.input)
			if !errors.Is(err, vault.ErrInvalidInput) {
				t.Fatalf("RotateRecoveryKey(%s) error = %v, want ErrInvalidInput", tc.name, err)
			}
		})
	}
}

func TestVaultConnectUnauthenticatedAndInvalidInput(t *testing.T) {
	signer := newTestSigner(t)
	svc := vault.NewService(&vault.ServiceConfig{Pool: &pgxpool.Pool{}})
	ts := newH2CTestServer(t, server.NewHandler(nil, func(mux *http.ServeMux) {
		vault.RegisterConnectRoutes(mux, svc, signer)
	}))

	client := reflectionreadv1connect.NewVaultServiceClient(newH2CClient(), ts.URL)

	// Unauthenticated request is rejected before hitting service.
	_, err := client.GetVault(t.Context(), connect.NewRequest(&reflectionreadv1.GetVaultRequest{}))
	if got := connect.CodeOf(err); got != connect.CodeUnauthenticated {
		t.Fatalf("unauthenticated GetVault code = %v, want CodeUnauthenticated", got)
	}

	// Authenticated request with invalid payload maps to CodeInvalidArgument.
	uid := uuid.NewV7()
	token, err := signer.Issue(uid)
	if err != nil {
		t.Fatalf("Issue: %v", err)
	}

	req := connect.NewRequest(&reflectionreadv1.CreateVaultRequest{
		VaultVersion:     99,
		KdfId:            vault.KDFIDHKDFSHA256V1,
		RecoverySalt:     bytes.Repeat([]byte{0x01}, 32),
		WrappedMasterKey: bytes.Repeat([]byte{0x01}, 61),
	})
	req.Header().Set("Authorization", "Bearer "+token)
	_, err = client.CreateVault(t.Context(), req)
	if got := connect.CodeOf(err); got != connect.CodeInvalidArgument {
		t.Fatalf("invalid CreateVault code = %v, want CodeInvalidArgument", got)
	}
}

func TestVaultLifecycleAndTenantIsolation(t *testing.T) {
	pool := tryOpenAppPool(t)
	if pool == nil {
		t.Skip("local postgres is not running; skipping DB integration test")
	}

	signer := newTestSigner(t)
	svc := vault.NewService(&vault.ServiceConfig{Pool: pool})
	ts := newH2CTestServer(t, server.NewHandler(nil, func(mux *http.ServeMux) {
		vault.RegisterConnectRoutes(mux, svc, signer)
	}))

	client := reflectionreadv1connect.NewVaultServiceClient(newH2CClient(), ts.URL)
	userA := seedUser(t, pool)
	userB := seedUser(t, pool)
	tokenA := signToken(t, signer, userA)
	tokenB := signToken(t, signer, userB)

	// 1. GetVault before creation -> CodeNotFound.
	getReq := connect.NewRequest(&reflectionreadv1.GetVaultRequest{})
	getReq.Header().Set("Authorization", "Bearer "+tokenA)
	if _, err := client.GetVault(t.Context(), getReq); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("initial GetVault code = %v, want CodeNotFound", connect.CodeOf(err))
	}

	// 2. CreateVault succeeds once and rejects duplicate creation.
	salt1 := bytes.Repeat([]byte{0x22}, 32)
	wrapped1 := make([]byte, 61)
	wrapped1[0] = vault.EnvelopeVersionV1
	wrapped1[1] = 0xAA

	createReq := connect.NewRequest(&reflectionreadv1.CreateVaultRequest{
		VaultVersion:     1,
		KdfId:            vault.KDFIDHKDFSHA256V1,
		RecoverySalt:     salt1,
		WrappedMasterKey: wrapped1,
	})
	createReq.Header().Set("Authorization", "Bearer "+tokenA)
	createResp, err := client.CreateVault(t.Context(), createReq)
	if err != nil {
		t.Fatalf("CreateVault: %v", err)
	}
	if createResp.Msg.GetVault().GetRecoveryKeyVersion() != 1 {
		t.Fatalf("recovery_key_version = %d, want 1", createResp.Msg.GetVault().GetRecoveryKeyVersion())
	}

	dupReq := connect.NewRequest(&reflectionreadv1.CreateVaultRequest{
		VaultVersion:     1,
		KdfId:            vault.KDFIDHKDFSHA256V1,
		RecoverySalt:     salt1,
		WrappedMasterKey: wrapped1,
	})
	dupReq.Header().Set("Authorization", "Bearer "+tokenA)
	if _, err := client.CreateVault(t.Context(), dupReq); connect.CodeOf(err) != connect.CodeAlreadyExists {
		t.Fatalf("duplicate CreateVault code = %v, want CodeAlreadyExists", connect.CodeOf(err))
	}

	// 3. Tenant B cannot see Tenant A's vault (RLS isolation).
	getB := connect.NewRequest(&reflectionreadv1.GetVaultRequest{})
	getB.Header().Set("Authorization", "Bearer "+tokenB)
	if _, err := client.GetVault(t.Context(), getB); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("tenant B GetVault code = %v, want CodeNotFound", connect.CodeOf(err))
	}

	// 4. RotateRecoveryKey succeeds with version=1 -> version=2, and rejects stale version=1.
	salt2 := bytes.Repeat([]byte{0x33}, 32)
	wrapped2 := make([]byte, 61)
	wrapped2[0] = vault.EnvelopeVersionV1
	wrapped2[1] = 0xBB

	rotReq := connect.NewRequest(&reflectionreadv1.RotateRecoveryKeyRequest{
		ExpectedRecoveryKeyVersion: 1,
		KdfId:                      vault.KDFIDHKDFSHA256V1,
		RecoverySalt:               salt2,
		WrappedMasterKey:           wrapped2,
	})
	rotReq.Header().Set("Authorization", "Bearer "+tokenA)
	rotResp, err := client.RotateRecoveryKey(t.Context(), rotReq)
	if err != nil {
		t.Fatalf("RotateRecoveryKey: %v", err)
	}
	if rotResp.Msg.GetVault().GetRecoveryKeyVersion() != 2 {
		t.Fatalf("rotated version = %d, want 2", rotResp.Msg.GetVault().GetRecoveryKeyVersion())
	}
	if !bytes.Equal(rotResp.Msg.GetVault().GetRecoverySalt(), salt2) {
		t.Fatal("rotated recovery salt mismatch")
	}

	staleReq := connect.NewRequest(&reflectionreadv1.RotateRecoveryKeyRequest{
		ExpectedRecoveryKeyVersion: 1,
		KdfId:                      vault.KDFIDHKDFSHA256V1,
		RecoverySalt:               salt2,
		WrappedMasterKey:           wrapped2,
	})
	staleReq.Header().Set("Authorization", "Bearer "+tokenA)
	if _, err := client.RotateRecoveryKey(t.Context(), staleReq); connect.CodeOf(err) != connect.CodeFailedPrecondition {
		t.Fatalf("stale RotateRecoveryKey code = %v, want CodeFailedPrecondition", connect.CodeOf(err))
	}

	// 5. Rotating a non-existent vault returns CodeNotFound.
	rotB := connect.NewRequest(&reflectionreadv1.RotateRecoveryKeyRequest{
		ExpectedRecoveryKeyVersion: 1,
		KdfId:                      vault.KDFIDHKDFSHA256V1,
		RecoverySalt:               salt2,
		WrappedMasterKey:           wrapped2,
	})
	rotB.Header().Set("Authorization", "Bearer "+tokenB)
	if _, err := client.RotateRecoveryKey(t.Context(), rotB); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("missing vault RotateRecoveryKey code = %v, want CodeNotFound", connect.CodeOf(err))
	}

	// 6. Free user is denied CreateVault and RotateRecoveryKey with CodePermissionDenied,
	// while a downgraded user who already created a vault can still call GetVault.
	freeUser := seedUserWithEntitlement(t, pool, "free", "active")
	freeToken := signToken(t, signer, freeUser)

	freeCreate := connect.NewRequest(&reflectionreadv1.CreateVaultRequest{
		VaultVersion:     1,
		KdfId:            vault.KDFIDHKDFSHA256V1,
		RecoverySalt:     salt1,
		WrappedMasterKey: wrapped1,
	})
	freeCreate.Header().Set("Authorization", "Bearer "+freeToken)
	if _, err := client.CreateVault(t.Context(), freeCreate); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("Free CreateVault code = %v, want CodePermissionDenied", connect.CodeOf(err))
	}

	if err := db.WithTenantWriteTx(t.Context(), pool, userA, func(tx pgx.Tx) error {
		_, err := tx.Exec(t.Context(),
			"UPDATE entitlements SET tier = 'free', status = 'expired' WHERE user_id = $1",
			userA.String(),
		)
		return err
	}); err != nil {
		t.Fatalf("downgrade userA entitlement: %v", err)
	}

	downgradedRotate := connect.NewRequest(&reflectionreadv1.RotateRecoveryKeyRequest{
		ExpectedRecoveryKeyVersion: 2,
		KdfId:                      vault.KDFIDHKDFSHA256V1,
		RecoverySalt:               salt1,
		WrappedMasterKey:           wrapped1,
	})
	downgradedRotate.Header().Set("Authorization", "Bearer "+tokenA)
	if _, err := client.RotateRecoveryKey(t.Context(), downgradedRotate); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("Downgraded RotateRecoveryKey code = %v, want CodePermissionDenied", connect.CodeOf(err))
	}

	downgradedGet := connect.NewRequest(&reflectionreadv1.GetVaultRequest{})
	downgradedGet.Header().Set("Authorization", "Bearer "+tokenA)
	if _, err := client.GetVault(t.Context(), downgradedGet); err != nil {
		t.Fatalf("Downgraded GetVault failed: %v", err)
	}

	// 7. Deleted/non-existent user calling RotateRecoveryKey gets CodeNotFound, not CodePermissionDenied.
	missingUserToken := signToken(t, signer, uuid.NewV7())
	missingRotate := connect.NewRequest(&reflectionreadv1.RotateRecoveryKeyRequest{
		ExpectedRecoveryKeyVersion: 1,
		KdfId:                      vault.KDFIDHKDFSHA256V1,
		RecoverySalt:               salt1,
		WrappedMasterKey:           wrapped1,
	})
	missingRotate.Header().Set("Authorization", "Bearer "+missingUserToken)
	if _, err := client.RotateRecoveryKey(t.Context(), missingRotate); connect.CodeOf(err) != connect.CodeNotFound {
		t.Fatalf("Missing user RotateRecoveryKey code = %v, want CodeNotFound", connect.CodeOf(err))
	}
}

func tryOpenAppPool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	if err := runMigrations(); err != nil {
		return nil
	}
	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	pool, err := db.Open(t.Context(), appDSN)
	if err != nil {
		return nil
	}
	t.Cleanup(pool.Close)
	return pool
}

func seedUser(t *testing.T, pool *pgxpool.Pool) uuid.UUID {
	return seedUserWithEntitlement(t, pool, "pro", "active")
}

func seedUserWithEntitlement(t *testing.T, pool *pgxpool.Pool, tier, status string) uuid.UUID {
	t.Helper()
	uid := uuid.NewV7()
	if err := db.WithTenantTx(t.Context(), pool, uid, func(tx pgx.Tx) error {
		if _, err := tx.Exec(t.Context(), `INSERT INTO users (id) VALUES ($1)`, uid.String()); err != nil {
			return err
		}
		_, err := tx.Exec(t.Context(),
			`INSERT INTO entitlements (user_id, tier, status) VALUES ($1, $2, $3)`,
			uid.String(), tier, status,
		)
		return err
	}); err != nil {
		t.Fatalf("seed user: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = db.WithTenantTx(ctx, pool, uid, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `DELETE FROM users WHERE id = $1`, uid.String())
			return err
		})
	})
	return uid
}

func newTestSigner(t *testing.T) *auth.TokenSigner {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal ed25519 key: %v", err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	signer, err := auth.NewTokenSigner(pemBytes, "test-issuer", "test-aud", auth.DefaultAccessTTL, time.Now)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	return signer
}

func signToken(t *testing.T, signer *auth.TokenSigner, uid uuid.UUID) string {
	t.Helper()
	tok, err := signer.Issue(uid)
	if err != nil {
		t.Fatalf("Issue: %v", err)
	}
	return tok
}

func newH2CTestServer(t *testing.T, handler http.Handler) *httptest.Server {
	t.Helper()
	ts := httptest.NewUnstartedServer(handler)
	ts.Config.Protocols = server.NewProtocols()
	ts.Start()
	t.Cleanup(ts.Close)
	return ts
}

func newH2CClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetUnencryptedHTTP2(true)
	return &http.Client{
		Transport: &http.Transport{Protocols: protocols},
	}
}
