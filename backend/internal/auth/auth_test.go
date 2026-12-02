package auth_test

import (
	"bytes"
	"cmp"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json/v2"
	"encoding/pem"
	"errors"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
	"uuid"

	"connectrpc.com/connect"
	"github.com/golang-jwt/jwt/v5"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	reflectionreadv1 "github.com/rustatian/reflection_read/backend/gen/reflectionread/v1"
	"github.com/rustatian/reflection_read/backend/gen/reflectionread/v1/reflectionreadv1connect"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/server"
)

const (
	defaultMigratorURL = "postgres://migrator:migrator_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
	defaultAppUserURL  = "postgres://app_user:app_dev@127.0.0.1:5432/reflection_read?sslmode=disable"
)

var runAuthMigrations = sync.OnceValue(func() error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	migratorDSN := cmp.Or(os.Getenv("MIGRATOR_DATABASE_URL"), defaultMigratorURL)
	return db.Migrate(ctx, migratorDSN)
})

func openAuthAppPool(t *testing.T) *pgxpool.Pool {
	t.Helper()

	if err := runAuthMigrations(); err != nil {
		t.Fatalf("db.Migrate failed: %v", err)
	}

	appDSN := cmp.Or(os.Getenv("APP_DATABASE_URL"), defaultAppUserURL)
	pool, err := db.Open(t.Context(), appDSN)
	if err != nil {
		t.Fatalf("db.Open failed: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

func sha256Hex(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func generateEd25519PEM(t *testing.T) []byte {
	t.Helper()

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal ed25519 pkcs8: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func generateECDSAP256PEM(t *testing.T) (*ecdsa.PrivateKey, []byte) {
	t.Helper()

	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate p256 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal p256 pkcs8: %v", err)
	}
	return priv, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

type jwksKey struct {
	kid string
	key *rsa.PrivateKey
}

func newTestJWKSServer(t *testing.T, initial ...jwksKey) (*httptest.Server, func(jwksKey)) {
	t.Helper()

	var mu sync.RWMutex
	keys := slices.Clone(initial)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		mu.RLock()
		snapshot := slices.Clone(keys)
		mu.RUnlock()

		type jwk struct {
			Kty string `json:"kty"`
			Alg string `json:"alg"`
			Use string `json:"use"`
			Kid string `json:"kid"`
			N   string `json:"n"`
			E   string `json:"e"`
		}
		out := struct {
			Keys []jwk `json:"keys"`
		}{Keys: make([]jwk, 0, len(snapshot))}

		for _, k := range snapshot {
			out.Keys = append(out.Keys, jwk{
				Kty: "RSA",
				Alg: "RS256",
				Use: "sig",
				Kid: k.kid,
				N:   base64.RawURLEncoding.EncodeToString(k.key.N.Bytes()),
				E:   base64.RawURLEncoding.EncodeToString(big.NewInt(int64(k.key.E)).Bytes()),
			})
		}

		body, err := json.Marshal(out)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(body)
	}))
	t.Cleanup(srv.Close)

	addKey := func(k jwksKey) {
		mu.Lock()
		keys = append(keys, k)
		mu.Unlock()
	}
	return srv, addKey
}

func signRSAIDToken(t *testing.T, key *rsa.PrivateKey, kid string, claims jwt.MapClaims) string {
	t.Helper()

	tok := jwt.NewWithClaims(jwt.SigningMethodRS256, claims)
	tok.Header["kid"] = kid
	signed, err := tok.SignedString(key)
	if err != nil {
		t.Fatalf("sign rsa id token: %v", err)
	}
	return signed
}

func TestTokenCipher(t *testing.T) {
	t.Parallel()

	key := bytes.Repeat([]byte{0x42}, 32)
	cipher, err := auth.NewTokenCipher(key)
	if err != nil {
		t.Fatalf("NewTokenCipher failed: %v", err)
	}

	ct1, err := cipher.Encrypt("apple-refresh-token-secret")
	if err != nil {
		t.Fatalf("Encrypt #1 failed: %v", err)
	}
	ct2, err := cipher.Encrypt("apple-refresh-token-secret")
	if err != nil {
		t.Fatalf("Encrypt #2 failed: %v", err)
	}
	if bytes.Equal(ct1, ct2) {
		t.Fatal("distinct encryptions must use unique random nonces")
	}

	got, err := cipher.Decrypt(ct1)
	if err != nil {
		t.Fatalf("Decrypt failed: %v", err)
	}
	if got != "apple-refresh-token-secret" {
		t.Fatalf("Decrypt = %q, want %q", got, "apple-refresh-token-secret")
	}

	tampered := bytes.Clone(ct1)
	tampered[len(tampered)-1] ^= 0xff

	errorCases := []struct {
		name string
		run  func() error
	}{
		{
			name: "rejects non-32-byte key",
			run: func() error {
				_, err := auth.NewTokenCipher([]byte("short-key"))
				return err
			},
		},
		{
			name: "rejects truncated ciphertext",
			run: func() error {
				_, err := cipher.Decrypt([]byte("short"))
				return err
			},
		},
		{
			name: "rejects tampered ciphertext",
			run: func() error {
				_, err := cipher.Decrypt(tampered)
				return err
			},
		},
	}

	for _, tc := range errorCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if err := tc.run(); err == nil {
				t.Fatalf("%s: expected error, got nil", tc.name)
			}
		})
	}
}

func TestTokenSigner(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 2, 12, 0, 0, 0, time.UTC)
	edPEM := generateEd25519PEM(t)
	otherEdPEM := generateEd25519PEM(t)
	_, p256PEM := generateECDSAP256PEM(t)

	edSigner, err := auth.NewTokenSigner(edPEM, "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner(Ed25519): %v", err)
	}
	esSigner, err := auth.NewTokenSigner(p256PEM, "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner(ES256): %v", err)
	}
	otherSigner, err := auth.NewTokenSigner(otherEdPEM, "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner(other): %v", err)
	}
	expiredSigner, err := auth.NewTokenSigner(edPEM, "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return now.Add(-time.Hour) })
	if err != nil {
		t.Fatalf("NewTokenSigner(expired): %v", err)
	}
	wrongAudSigner, err := auth.NewTokenSigner(edPEM, "reflection-read", "other-audience", 15*time.Minute, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner(wrongAud): %v", err)
	}

	userID := uuid.NewV7()
	edValid, err := edSigner.Issue(userID)
	if err != nil {
		t.Fatalf("Issue(Ed25519): %v", err)
	}
	esValid, err := esSigner.Issue(userID)
	if err != nil {
		t.Fatalf("Issue(ES256): %v", err)
	}
	expiredToken, err := expiredSigner.Issue(userID)
	if err != nil {
		t.Fatalf("Issue(expired): %v", err)
	}
	wrongAudToken, err := wrongAudSigner.Issue(userID)
	if err != nil {
		t.Fatalf("Issue(wrongAud): %v", err)
	}
	otherKeyToken, err := otherSigner.Issue(userID)
	if err != nil {
		t.Fatalf("Issue(otherKey): %v", err)
	}
	hs256Token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, jwt.RegisteredClaims{
		Issuer:    "reflection-read",
		Subject:   userID.String(),
		Audience:  jwt.ClaimStrings{"reflection-read-ios"},
		ExpiresAt: jwt.NewNumericDate(now.Add(15 * time.Minute)),
	}).SignedString([]byte("hmac-secret"))
	if err != nil {
		t.Fatalf("sign hs256 token: %v", err)
	}

	cases := []struct {
		name    string
		signer  *auth.TokenSigner
		token   string
		wantErr bool
	}{
		{name: "Ed25519 accepts valid token", signer: edSigner, token: edValid},
		{name: "ES256 accepts valid token", signer: esSigner, token: esValid},
		{name: "Ed25519 rejects ES256 token", signer: edSigner, token: esValid, wantErr: true},
		{name: "ES256 rejects Ed25519 token", signer: esSigner, token: edValid, wantErr: true},
		{name: "rejects expired token", signer: edSigner, token: expiredToken, wantErr: true},
		{name: "rejects wrong audience", signer: edSigner, token: wrongAudToken, wantErr: true},
		{name: "rejects token signed by different key", signer: edSigner, token: otherKeyToken, wantErr: true},
		{name: "rejects HS256 algorithm confusion", signer: edSigner, token: hs256Token, wantErr: true},
		{name: "rejects malformed token", signer: edSigner, token: "not-a-jwt", wantErr: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			gotID, err := tc.signer.Verify(tc.token)
			if tc.wantErr {
				if !errors.Is(err, auth.ErrInvalidToken) {
					t.Fatalf("err = %v, want %v", err, auth.ErrInvalidToken)
				}
				return
			}
			if err != nil {
				t.Fatalf("Verify failed: %v", err)
			}
			if gotID != userID {
				t.Fatalf("userID = %s, want %s", gotID, userID)
			}
		})
	}
}

func TestRemoteOIDCVerifier(t *testing.T) {
	t.Parallel()

	key1, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate rsa key1: %v", err)
	}
	key2, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate rsa key2: %v", err)
	}
	untrustedKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate untrusted rsa key: %v", err)
	}

	jwksSrv, addKey := newTestJWKSServer(t, jwksKey{kid: "kid-1", key: key1})
	issuer := "https://accounts.example.test"
	clientID := "com.rustatian.reflectionread"
	rawNonce := "random-client-nonce-12345"
	hashedNonce := sha256Hex(rawNonce)

	verifier := auth.NewRemoteOIDCVerifier(t.Context(), issuer, jwksSrv.URL, clientID, jwksSrv.Client())
	now := time.Now()

	cases := []struct {
		name      string
		token     string
		nonce     string
		wantSub   string
		wantEmail string
		wantErr   bool
	}{
		{
			name: "verifies valid token with matching issuer, audience, expiry, and nonce",
			token: signRSAIDToken(t, key1, "kid-1", jwt.MapClaims{
				"iss":   issuer,
				"aud":   clientID,
				"sub":   "oidc-user-1",
				"email": "olga@example.com",
				"name":  "Olga",
				"nonce": hashedNonce,
				"iat":   now.Unix(),
				"exp":   now.Add(10 * time.Minute).Unix(),
			}),
			nonce:     rawNonce,
			wantSub:   "oidc-user-1",
			wantEmail: "olga@example.com",
		},
		{
			name: "rejects expired token",
			token: signRSAIDToken(t, key1, "kid-1", jwt.MapClaims{
				"iss":   issuer,
				"aud":   clientID,
				"sub":   "oidc-user-1",
				"nonce": hashedNonce,
				"iat":   now.Add(-2 * time.Hour).Unix(),
				"exp":   now.Add(-time.Hour).Unix(),
			}),
			nonce:   rawNonce,
			wantErr: true,
		},
		{
			name: "rejects wrong audience",
			token: signRSAIDToken(t, key1, "kid-1", jwt.MapClaims{
				"iss":   issuer,
				"aud":   "com.other.app",
				"sub":   "oidc-user-1",
				"nonce": hashedNonce,
				"iat":   now.Unix(),
				"exp":   now.Add(10 * time.Minute).Unix(),
			}),
			nonce:   rawNonce,
			wantErr: true,
		},
		{
			name: "rejects wrong issuer",
			token: signRSAIDToken(t, key1, "kid-1", jwt.MapClaims{
				"iss":   "https://evil.example.test",
				"aud":   clientID,
				"sub":   "oidc-user-1",
				"nonce": hashedNonce,
				"iat":   now.Unix(),
				"exp":   now.Add(10 * time.Minute).Unix(),
			}),
			nonce:   rawNonce,
			wantErr: true,
		},
		{
			name: "rejects nonce mismatch",
			token: signRSAIDToken(t, key1, "kid-1", jwt.MapClaims{
				"iss":   issuer,
				"aud":   clientID,
				"sub":   "oidc-user-1",
				"nonce": hashedNonce,
				"iat":   now.Unix(),
				"exp":   now.Add(10 * time.Minute).Unix(),
			}),
			nonce:   "wrong-nonce-value",
			wantErr: true,
		},
		{
			name: "rejects missing nonce claim",
			token: signRSAIDToken(t, key1, "kid-1", jwt.MapClaims{
				"iss": issuer,
				"aud": clientID,
				"sub": "oidc-user-1",
				"iat": now.Unix(),
				"exp": now.Add(10 * time.Minute).Unix(),
			}),
			nonce:   rawNonce,
			wantErr: true,
		},
		{
			name: "rejects forged signature",
			token: signRSAIDToken(t, untrustedKey, "kid-1", jwt.MapClaims{
				"iss":   issuer,
				"aud":   clientID,
				"sub":   "oidc-user-1",
				"nonce": hashedNonce,
				"iat":   now.Unix(),
				"exp":   now.Add(10 * time.Minute).Unix(),
			}),
			nonce:   rawNonce,
			wantErr: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			claims, err := verifier.Verify(t.Context(), tc.token, tc.nonce)
			if tc.wantErr {
				if !errors.Is(err, auth.ErrInvalidToken) {
					t.Fatalf("err = %v, want %v", err, auth.ErrInvalidToken)
				}
				return
			}
			if err != nil {
				t.Fatalf("Verify failed: %v", err)
			}
			if claims.Subject != tc.wantSub || claims.Email != tc.wantEmail {
				t.Fatalf("claims = %+v, want sub=%q email=%q", claims, tc.wantSub, tc.wantEmail)
			}
		})
	}

	t.Run("refetches JWKS on rotated key ID", func(t *testing.T) {
		addKey(jwksKey{kid: "kid-2", key: key2})
		rotatedToken := signRSAIDToken(t, key2, "kid-2", jwt.MapClaims{
			"iss":   issuer,
			"aud":   clientID,
			"sub":   "oidc-user-rotated",
			"nonce": hashedNonce,
			"iat":   now.Unix(),
			"exp":   now.Add(10 * time.Minute).Unix(),
		})
		claims, err := verifier.Verify(t.Context(), rotatedToken, rawNonce)
		if err != nil {
			t.Fatalf("Verify rotated key failed: %v", err)
		}
		if claims.Subject != "oidc-user-rotated" {
			t.Fatalf("sub = %q, want %q", claims.Subject, "oidc-user-rotated")
		}
	})

	t.Run("returns non-ErrInvalidToken when JWKS endpoint is unreachable", func(t *testing.T) {
		closedSrv := httptest.NewServer(http.NotFoundHandler())
		closedURL := closedSrv.URL
		closedClient := closedSrv.Client()
		closedSrv.Close()

		downVerifier := auth.NewRemoteOIDCVerifier(t.Context(), issuer, closedURL, clientID, closedClient)
		tok := signRSAIDToken(t, key1, "kid-1", jwt.MapClaims{
			"iss":   issuer,
			"aud":   clientID,
			"sub":   "oidc-user-down",
			"nonce": hashedNonce,
			"iat":   now.Unix(),
			"exp":   now.Add(10 * time.Minute).Unix(),
		})
		_, err := downVerifier.Verify(t.Context(), tok, rawNonce)
		if err == nil {
			t.Fatal("expected error for unreachable JWKS endpoint")
		}
		if errors.Is(err, auth.ErrInvalidToken) {
			t.Fatalf("unreachable JWKS error must not wrap ErrInvalidToken, got: %v", err)
		}
	})
}

func TestAppleClientExchange(t *testing.T) {
	t.Parallel()

	p8Key, p8PEM := generateECDSAP256PEM(t)

	appleSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		if err := r.ParseForm(); err != nil {
			http.Error(w, "bad form", http.StatusBadRequest)
			return
		}
		if r.FormValue("grant_type") != "authorization_code" || r.FormValue("client_id") != "com.rustatian.reflectionread" {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}

		// Verify Apple ES256 client_secret JWT claims, scalar aud string, and signature against the .p8 public key.
		clientSecret := r.FormValue("client_secret")
		parts := strings.Split(clientSecret, ".")
		if len(parts) != 3 {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}
		rawPayload, err := base64.RawURLEncoding.DecodeString(parts[1])
		if err != nil {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}
		var rawClaims map[string]any
		if err := json.Unmarshal(rawPayload, &rawClaims); err != nil {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}
		if audStr, ok := rawClaims["aud"].(string); !ok || audStr != auth.DefaultAppleIssuer {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}

		parsed, err := jwt.Parse(clientSecret, func(tok *jwt.Token) (any, error) {
			if tok.Method != jwt.SigningMethodES256 {
				return nil, errors.New("unexpected alg")
			}
			if tok.Header["kid"] != "KEYID12345" {
				return nil, errors.New("unexpected kid")
			}
			return &p8Key.PublicKey, nil
		}, jwt.WithIssuer("TEAMID1234"), jwt.WithSubject("com.rustatian.reflectionread"), jwt.WithAudience(auth.DefaultAppleIssuer))
		if err != nil || !parsed.Valid {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}

		switch r.FormValue("code") {
		case "valid-apple-code":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"access_token":"at","token_type":"Bearer","expires_in":3600,"refresh_token":"apple-rt-123"}`))
		case "invalid-client-code":
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
		case "upstream-500-code":
			http.Error(w, `{"error":"server_error"}`, http.StatusInternalServerError)
		default:
			http.Error(w, `{"error":"invalid_grant"}`, http.StatusBadRequest)
		}
	}))
	t.Cleanup(appleSrv.Close)

	client, err := auth.NewAppleClient(auth.AppleClientConfig{
		ClientID:      "com.rustatian.reflectionread",
		TeamID:        "TEAMID1234",
		KeyID:         "KEYID12345",
		PrivateKeyPEM: p8PEM,
		TokenEndpoint: appleSrv.URL,
		HTTPClient:    appleSrv.Client(),
	})
	if err != nil {
		t.Fatalf("NewAppleClient: %v", err)
	}

	cases := []struct {
		name           string
		code           string
		wantToken      string
		wantErr        bool
		wantInvalidTok bool
	}{
		{name: "valid authorization code returns refresh token", code: "valid-apple-code", wantToken: "apple-rt-123"},
		{name: "invalid_grant maps to ErrInvalidToken", code: "bad-code", wantErr: true, wantInvalidTok: true},
		{name: "invalid_client does not map to ErrInvalidToken", code: "invalid-client-code", wantErr: true, wantInvalidTok: false},
		{name: "upstream 500 does not map to ErrInvalidToken", code: "upstream-500-code", wantErr: true, wantInvalidTok: false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rt, err := client.ExchangeAuthorizationCode(t.Context(), tc.code)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error for %q, got nil", tc.code)
				}
				if gotInvalid := errors.Is(err, auth.ErrInvalidToken); gotInvalid != tc.wantInvalidTok {
					t.Fatalf("errors.Is(err, ErrInvalidToken) = %v, want %v (err: %v)", gotInvalid, tc.wantInvalidTok, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("ExchangeAuthorizationCode(%q): %v", tc.code, err)
			}
			if rt != tc.wantToken {
				t.Fatalf("refresh_token = %q, want %q", rt, tc.wantToken)
			}
		})
	}
}

func TestAppleClientRevoke(t *testing.T) {
	t.Parallel()

	p8Key, p8PEM := generateECDSAP256PEM(t)
	now := time.Date(2026, 12, 2, 12, 0, 0, 0, time.UTC)

	var called int
	appleSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		called++
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		if err := r.ParseForm(); err != nil {
			http.Error(w, "bad form", http.StatusBadRequest)
			return
		}
		if r.FormValue("client_id") != "com.rustatian.reflectionread" || r.FormValue("token_type_hint") != "refresh_token" {
			http.Error(w, `{"error":"invalid_request"}`, http.StatusBadRequest)
			return
		}

		clientSecret := r.FormValue("client_secret")
		parts := strings.Split(clientSecret, ".")
		if len(parts) != 3 {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}
		rawPayload, err := base64.RawURLEncoding.DecodeString(parts[1])
		if err != nil {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}
		var rawClaims map[string]any
		if err := json.Unmarshal(rawPayload, &rawClaims); err != nil {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}
		if audStr, ok := rawClaims["aud"].(string); !ok || audStr != auth.DefaultAppleIssuer {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}

		parsed, err := jwt.Parse(clientSecret, func(tok *jwt.Token) (any, error) {
			if tok.Method != jwt.SigningMethodES256 {
				return nil, errors.New("unexpected alg")
			}
			if tok.Header["kid"] != "KEYID12345" {
				return nil, errors.New("unexpected kid")
			}
			return &p8Key.PublicKey, nil
		}, jwt.WithIssuer("TEAMID1234"), jwt.WithSubject("com.rustatian.reflectionread"), jwt.WithAudience(auth.DefaultAppleIssuer), jwt.WithTimeFunc(func() time.Time { return now }))
		if err != nil || !parsed.Valid {
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
			return
		}

		switch r.FormValue("token") {
		case "valid-refresh-token":
			w.WriteHeader(http.StatusOK)
		case "invalid-client-token":
			http.Error(w, `{"error":"invalid_client"}`, http.StatusBadRequest)
		default:
			http.Error(w, `{"error":"server_error"}`, http.StatusInternalServerError)
		}
	}))
	t.Cleanup(appleSrv.Close)

	client, err := auth.NewAppleClient(auth.AppleClientConfig{
		ClientID:       "com.rustatian.reflectionread",
		TeamID:         "TEAMID1234",
		KeyID:          "KEYID12345",
		PrivateKeyPEM:  p8PEM,
		RevokeEndpoint: appleSrv.URL,
		HTTPClient:     appleSrv.Client(),
		Now:            func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewAppleClient: %v", err)
	}

	cases := []struct {
		name           string
		token          string
		wantErr        bool
		wantInvalidTok bool
	}{
		{name: "revokes valid refresh token", token: "valid-refresh-token"},
		{name: "rejects empty token without calling Apple", token: "", wantErr: true, wantInvalidTok: true},
		{name: "returns error on Apple 400", token: "invalid-client-token", wantErr: true},
		{name: "returns error on Apple 500", token: "server-error-token", wantErr: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			before := called
			err := client.RevokeRefreshToken(t.Context(), tc.token)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error for %q, got nil", tc.token)
				}
				if gotInvalid := errors.Is(err, auth.ErrInvalidToken); gotInvalid != tc.wantInvalidTok {
					t.Fatalf("errors.Is(err, ErrInvalidToken) = %v, want %v (err=%v)", gotInvalid, tc.wantInvalidTok, err)
				}
				if tc.token == "" && called != before {
					t.Fatalf("empty token triggered HTTP call to Apple")
				}
				return
			}
			if err != nil {
				t.Fatalf("RevokeRefreshToken(%q): %v", tc.token, err)
			}
		})
	}
}

func newAuthH2CClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetUnencryptedHTTP2(true)
	return &http.Client{
		Transport: &http.Transport{
			Protocols: protocols,
		},
	}
}

func TestAuthGRPCAndConnectFlows(t *testing.T) {
	appPool := openAuthAppPool(t)

	appleRSA, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate apple rsa: %v", err)
	}
	googleRSA, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate google rsa: %v", err)
	}

	appleJWKS, _ := newTestJWKSServer(t, jwksKey{kid: "apple-1", key: appleRSA})
	googleJWKS, _ := newTestJWKSServer(t, jwksKey{kid: "google-1", key: googleRSA})

	_, p8PEM := generateECDSAP256PEM(t)
	appleTokenSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := r.ParseForm(); err != nil || r.FormValue("code") == "bad-code" {
			http.Error(w, `{"error":"invalid_grant"}`, http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"refresh_token":"apple-rt-live-` + r.FormValue("code") + `"}`))
	}))
	t.Cleanup(appleTokenSrv.Close)

	appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
		ClientID:      "com.rustatian.reflectionread",
		TeamID:        "TEAMID1234",
		KeyID:         "KEYID12345",
		PrivateKeyPEM: p8PEM,
		TokenEndpoint: appleTokenSrv.URL,
		HTTPClient:    appleTokenSrv.Client(),
	})
	if err != nil {
		t.Fatalf("NewAppleClient: %v", err)
	}

	signer, err := auth.NewTokenSigner(generateEd25519PEM(t), "reflection-read", "reflection-read-ios", 15*time.Minute, time.Now)
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}

	cipher, err := auth.NewTokenCipher(bytes.Repeat([]byte{0x7a}, 32))
	if err != nil {
		t.Fatalf("NewTokenCipher: %v", err)
	}

	svc := auth.NewService(auth.ServiceConfig{
		Pool:           appPool,
		AppleVerifier:  auth.NewRemoteOIDCVerifier(t.Context(), "https://appleid.apple.com", appleJWKS.URL, "com.rustatian.reflectionread", appleJWKS.Client()),
		GoogleVerifier: auth.NewRemoteOIDCVerifier(t.Context(), "https://accounts.google.com", googleJWKS.URL, "google-ios-client-id", googleJWKS.Client()),
		AppleClient:    appleClient,
		TokenSigner:    signer,
		TokenCipher:    cipher,
		RefreshTTL:     60 * 24 * time.Hour,
	})

	apiSrv := httptest.NewUnstartedServer(server.NewHandler(appPool.Ping, func(mux *http.ServeMux) {
		auth.RegisterConnectRoutes(mux, svc, signer)
	}))
	apiSrv.Config.Protocols = server.NewProtocols()
	apiSrv.Start()
	t.Cleanup(apiSrv.Close)

	grpcClient := reflectionreadv1connect.NewAuthServiceClient(newAuthH2CClient(), apiSrv.URL, connect.WithGRPC())
	connectClient := reflectionreadv1connect.NewAuthServiceClient(apiSrv.Client(), apiSrv.URL)

	cleanupUser := func(userID string) {
		t.Cleanup(func() {
			parsed, err := uuid.Parse(userID)
			if err != nil {
				return
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			_ = db.WithTenantTx(ctx, appPool, parsed, func(tx pgx.Tx) error {
				_, err := tx.Exec(ctx, "DELETE FROM users")
				return err
			})
		})
	}

	t.Run("apple sign-in over gRPC stores encrypted refresh token and reuses user on returning login", func(t *testing.T) {
		rawNonce := "apple-nonce-123456"
		sub := "apple-sub-" + uuid.NewV7().String()
		idToken := signRSAIDToken(t, appleRSA, "apple-1", jwt.MapClaims{
			"iss":   "https://appleid.apple.com",
			"aud":   "com.rustatian.reflectionread",
			"sub":   sub,
			"email": "olga@privaterelay.appleid.com",
			"nonce": sha256Hex(rawNonce),
			"iat":   time.Now().Unix(),
			"exp":   time.Now().Add(10 * time.Minute).Unix(),
		})

		firstRes, err := grpcClient.SignInWithApple(t.Context(), connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{
			IdToken:           idToken,
			AuthorizationCode: "code-1",
			Nonce:             rawNonce,
			DisplayName:       new("Olga"),
		}))
		if err != nil {
			t.Fatalf("SignInWithApple failed: %v", err)
		}
		first := firstRes.Msg.GetSession()
		cleanupUser(first.GetUser().GetId())

		if first.GetTokenType() != "Bearer" || first.GetExpiresIn() != 900 || first.GetRefreshToken() == "" {
			t.Fatalf("unexpected token fields: %+v", first)
		}
		if first.GetUser().GetDisplayName() != "Olga" ||
			first.GetUser().GetEntitlement().GetTier() != reflectionreadv1.SubscriptionTier_SUBSCRIPTION_TIER_FREE ||
			first.GetUser().GetEntitlement().GetStatus() != reflectionreadv1.EntitlementStatus_ENTITLEMENT_STATUS_ACTIVE ||
			first.GetUser().GetQuota().GetVoiceMinutesLimit() != 10 ||
			first.GetUser().GetQuota().GetReflectionsLimit() != 2 {
			t.Fatalf("unexpected user profile: %+v", first.GetUser())
		}
		if cc := firstRes.Header().Get("Cache-Control"); cc != "no-store" {
			t.Fatalf("Cache-Control = %q, want %q", cc, "no-store")
		}

		uid, err := signer.Verify(first.GetAccessToken())
		if err != nil || uid.String() != first.GetUser().GetId() {
			t.Fatalf("access token verify: uid=%s err=%v want=%s", uid, err, first.GetUser().GetId())
		}

		var encrypted []byte
		err = db.WithTenantTx(t.Context(), appPool, uid, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(), "SELECT encrypted_apple_refresh_token FROM user_identities WHERE provider = 'apple'").Scan(&encrypted)
		})
		if err != nil {
			t.Fatalf("query encrypted_apple_refresh_token: %v", err)
		}
		decrypted, err := cipher.Decrypt(encrypted)
		if err != nil || decrypted != "apple-rt-live-code-1" {
			t.Fatalf("decrypted apple refresh token = %q (err=%v), want %q", decrypted, err, "apple-rt-live-code-1")
		}

		// Returning sign-in over Connect protocol reuses the same user ID and updates the encrypted token.
		secondRes, err := connectClient.SignInWithApple(t.Context(), connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{
			IdToken:           idToken,
			AuthorizationCode: "code-2",
			Nonce:             rawNonce,
		}))
		if err != nil {
			t.Fatalf("second SignInWithApple failed: %v", err)
		}
		if secondRes.Msg.GetSession().GetUser().GetId() != first.GetUser().GetId() {
			t.Fatalf("returning login user ID = %s, want %s", secondRes.Msg.GetSession().GetUser().GetId(), first.GetUser().GetId())
		}

		var updatedEncrypted []byte
		err = db.WithTenantTx(t.Context(), appPool, uid, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(), "SELECT encrypted_apple_refresh_token FROM user_identities WHERE provider = 'apple'").Scan(&updatedEncrypted)
		})
		if err != nil {
			t.Fatalf("query updated encrypted_apple_refresh_token: %v", err)
		}
		updatedDecrypted, err := cipher.Decrypt(updatedEncrypted)
		if err != nil || updatedDecrypted != "apple-rt-live-code-2" {
			t.Fatalf("updated apple refresh token = %q (err=%v), want %q", updatedDecrypted, err, "apple-rt-live-code-2")
		}
	})

	t.Run("google sign-in over gRPC, token rotation, reuse family revocation, and logout", func(t *testing.T) {
		rawNonce := "google-nonce-987654"
		sub := "google-sub-" + uuid.NewV7().String()
		idToken := signRSAIDToken(t, googleRSA, "google-1", jwt.MapClaims{
			"iss":   "https://accounts.google.com",
			"aud":   "google-ios-client-id",
			"sub":   sub,
			"email": "reader@gmail.com",
			"name":  "Valery",
			"nonce": sha256Hex(rawNonce),
			"iat":   time.Now().Unix(),
			"exp":   time.Now().Add(10 * time.Minute).Unix(),
		})

		loginRes, err := grpcClient.SignInWithGoogle(t.Context(), connect.NewRequest(&reflectionreadv1.SignInWithGoogleRequest{
			IdToken: idToken,
			Nonce:   rawNonce,
		}))
		if err != nil {
			t.Fatalf("SignInWithGoogle failed: %v", err)
		}
		login := loginRes.Msg.GetSession()
		cleanupUser(login.GetUser().GetId())

		// Rotate refresh token 1 -> refresh token 2.
		rotRes, err := grpcClient.RefreshSession(t.Context(), connect.NewRequest(&reflectionreadv1.RefreshSessionRequest{
			RefreshToken: login.GetRefreshToken(),
		}))
		if err != nil {
			t.Fatalf("RefreshSession failed: %v", err)
		}
		rotated := rotRes.Msg.GetSession()
		if rotated.GetRefreshToken() == login.GetRefreshToken() {
			t.Fatal("refresh token must rotate on every refresh")
		}

		// Replaying already-rotated refresh token 1 must fail with Unauthenticated AND revoke the family.
		if _, err := grpcClient.RefreshSession(t.Context(), connect.NewRequest(&reflectionreadv1.RefreshSessionRequest{
			RefreshToken: login.GetRefreshToken(),
		})); connect.CodeOf(err) != connect.CodeUnauthenticated {
			t.Fatalf("reuse code = %v (err=%v), want %v", connect.CodeOf(err), err, connect.CodeUnauthenticated)
		}

		// Refresh token 2 in the same family must also fail with Unauthenticated.
		if _, err := grpcClient.RefreshSession(t.Context(), connect.NewRequest(&reflectionreadv1.RefreshSessionRequest{
			RefreshToken: rotated.GetRefreshToken(),
		})); connect.CodeOf(err) != connect.CodeUnauthenticated {
			t.Fatalf("family-revoked code = %v (err=%v), want %v", connect.CodeOf(err), err, connect.CodeUnauthenticated)
		}

		// Sign in again to test authenticated logout.
		login2Res, err := grpcClient.SignInWithGoogle(t.Context(), connect.NewRequest(&reflectionreadv1.SignInWithGoogleRequest{
			IdToken: idToken,
			Nonce:   rawNonce,
		}))
		if err != nil {
			t.Fatalf("second SignInWithGoogle failed: %v", err)
		}
		login2 := login2Res.Msg.GetSession()

		// Unauthenticated logout must fail with Unauthenticated.
		if _, err := grpcClient.Logout(t.Context(), connect.NewRequest(&reflectionreadv1.LogoutRequest{
			RefreshToken: login2.GetRefreshToken(),
		})); connect.CodeOf(err) != connect.CodeUnauthenticated {
			t.Fatalf("unauthenticated logout code = %v (err=%v), want %v", connect.CodeOf(err), err, connect.CodeUnauthenticated)
		}

		// Authenticated logout revokes the refresh token family.
		logoutReq := connect.NewRequest(&reflectionreadv1.LogoutRequest{
			RefreshToken: login2.GetRefreshToken(),
		})
		logoutReq.Header().Set("Authorization", "Bearer "+login2.GetAccessToken())
		if _, err := grpcClient.Logout(t.Context(), logoutReq); err != nil {
			t.Fatalf("authenticated Logout failed: %v", err)
		}

		if _, err := grpcClient.RefreshSession(t.Context(), connect.NewRequest(&reflectionreadv1.RefreshSessionRequest{
			RefreshToken: login2.GetRefreshToken(),
		})); connect.CodeOf(err) != connect.CodeUnauthenticated {
			t.Fatalf("refresh after logout code = %v (err=%v), want %v", connect.CodeOf(err), err, connect.CodeUnauthenticated)
		}
	})

	t.Run("validation and error codes over gRPC", func(t *testing.T) {
		badCodeToken := signRSAIDToken(t, appleRSA, "apple-1", jwt.MapClaims{
			"iss":   "https://appleid.apple.com",
			"aud":   "com.rustatian.reflectionread",
			"sub":   "apple-bad-code-" + uuid.NewV7().String(),
			"nonce": sha256Hex("nonce-bad-code-123"),
			"iat":   time.Now().Unix(),
			"exp":   time.Now().Add(10 * time.Minute).Unix(),
		})

		badCases := []struct {
			name     string
			call     func(context.Context) error
			wantCode connect.Code
		}{
			{
				name: "apple rejects missing fields",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithApple(ctx, connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{}))
					return err
				},
				wantCode: connect.CodeInvalidArgument,
			},
			{
				name: "apple rejects display name over 120 runes",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithApple(ctx, connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{
						IdToken:           "abc",
						AuthorizationCode: "code-1",
						Nonce:             "nonce-12345678",
						DisplayName:       new(strings.Repeat("a", 121)),
					}))
					return err
				},
				wantCode: connect.CodeInvalidArgument,
			},
			{
				name: "google rejects empty id token",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithGoogle(ctx, connect.NewRequest(&reflectionreadv1.SignInWithGoogleRequest{
						Nonce: "nonce-12345678",
					}))
					return err
				},
				wantCode: connect.CodeInvalidArgument,
			},
			{
				name: "google rejects missing nonce",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithGoogle(ctx, connect.NewRequest(&reflectionreadv1.SignInWithGoogleRequest{
						IdToken: "abc",
					}))
					return err
				},
				wantCode: connect.CodeInvalidArgument,
			},
			{
				name: "apple rejects oversized payload",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithApple(ctx, connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{
						IdToken:           strings.Repeat("x", 70*1024),
						AuthorizationCode: "code-1",
						Nonce:             "nonce-12345678",
					}))
					return err
				},
				wantCode: connect.CodeResourceExhausted,
			},
			{
				name: "authenticated logout rejects short refresh token",
				call: func(ctx context.Context) error {
					tok, err := signer.Issue(uuid.NewV7())
					if err != nil {
						return err
					}
					req := connect.NewRequest(&reflectionreadv1.LogoutRequest{RefreshToken: "short"})
					req.Header().Set("Authorization", "Bearer "+tok)
					_, err = grpcClient.Logout(ctx, req)
					return err
				},
				wantCode: connect.CodeInvalidArgument,
			},
			{
				name: "google rejects whitespace-only nonce",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithGoogle(ctx, connect.NewRequest(&reflectionreadv1.SignInWithGoogleRequest{
						IdToken: "abc",
						Nonce:   "        ",
					}))
					return err
				},
				wantCode: connect.CodeInvalidArgument,
			},
			{
				name: "refresh rejects unknown token",
				call: func(ctx context.Context) error {
					_, err := grpcClient.RefreshSession(ctx, connect.NewRequest(&reflectionreadv1.RefreshSessionRequest{
						RefreshToken: "unknown-refresh-token-1234567890",
					}))
					return err
				},
				wantCode: connect.CodeUnauthenticated,
			},
			{
				name: "refresh rejects short token",
				call: func(ctx context.Context) error {
					_, err := grpcClient.RefreshSession(ctx, connect.NewRequest(&reflectionreadv1.RefreshSessionRequest{
						RefreshToken: "short",
					}))
					return err
				},
				wantCode: connect.CodeInvalidArgument,
			},
			{
				name: "apple rejects forged id token",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithApple(ctx, connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{
						IdToken:           "forged.jwt.token",
						AuthorizationCode: "code-1",
						Nonce:             "nonce-12345678",
					}))
					return err
				},
				wantCode: connect.CodeUnauthenticated,
			},
			{
				name: "apple rejects invalid authorization code",
				call: func(ctx context.Context) error {
					_, err := grpcClient.SignInWithApple(ctx, connect.NewRequest(&reflectionreadv1.SignInWithAppleRequest{
						IdToken:           badCodeToken,
						AuthorizationCode: "bad-code",
						Nonce:             "nonce-bad-code-123",
					}))
					return err
				},
				wantCode: connect.CodeUnauthenticated,
			},
		}

		for _, tc := range badCases {
			t.Run(tc.name, func(t *testing.T) {
				err := tc.call(t.Context())
				if got := connect.CodeOf(err); got != tc.wantCode {
					t.Fatalf("code = %v (err=%v), want %v", got, err, tc.wantCode)
				}
			})
		}
	})

	t.Run("expired refresh token is rejected", func(t *testing.T) {
		current := time.Date(2026, 12, 2, 12, 0, 0, 0, time.UTC)
		clockSvc := auth.NewService(auth.ServiceConfig{
			Pool:           appPool,
			GoogleVerifier: auth.NewRemoteOIDCVerifier(t.Context(), "https://accounts.google.com", googleJWKS.URL, "google-ios-client-id", googleJWKS.Client()),
			TokenSigner:    signer,
			RefreshTTL:     24 * time.Hour,
			Now:            func() time.Time { return current },
		})

		rawNonce := "google-exp-nonce-123"
		idToken := signRSAIDToken(t, googleRSA, "google-1", jwt.MapClaims{
			"iss":   "https://accounts.google.com",
			"aud":   "google-ios-client-id",
			"sub":   "google-exp-" + uuid.NewV7().String(),
			"nonce": sha256Hex(rawNonce),
			"iat":   time.Now().Unix(),
			"exp":   time.Now().Add(10 * time.Minute).Unix(),
		})

		resp, err := clockSvc.SignInWithGoogle(t.Context(), idToken, rawNonce)
		if err != nil {
			t.Fatalf("SignInWithGoogle: %v", err)
		}
		cleanupUser(resp.User.ID)

		current = current.Add(25 * time.Hour)
		if _, err := clockSvc.Refresh(t.Context(), resp.RefreshToken); !errors.Is(err, auth.ErrInvalidToken) {
			t.Fatalf("expired Refresh err = %v, want %v", err, auth.ErrInvalidToken)
		}
	})

	t.Run("signs avatar_url when avatar_gcs_key is set and degrades gracefully on signing failure", func(t *testing.T) {
		var failSign bool
		avatarSvc := auth.NewService(auth.ServiceConfig{
			Pool:           appPool,
			GoogleVerifier: auth.NewRemoteOIDCVerifier(t.Context(), "https://accounts.google.com", googleJWKS.URL, "google-ios-client-id", googleJWKS.Client()),
			TokenSigner:    signer,
			SignAvatarURL: func(_ context.Context, objectKey string) (string, error) {
				if failSign {
					return "", errors.New("iam signBlob unavailable")
				}
				return "https://storage.googleapis.com/reflection-read-user-media/" + objectKey + "?signed=1", nil
			},
		})

		rawNonce := "google-avatar-nonce-123"
		idToken := signRSAIDToken(t, googleRSA, "google-1", jwt.MapClaims{
			"iss":   "https://accounts.google.com",
			"aud":   "google-ios-client-id",
			"sub":   "google-avatar-" + uuid.NewV7().String(),
			"nonce": sha256Hex(rawNonce),
			"iat":   time.Now().Unix(),
			"exp":   time.Now().Add(10 * time.Minute).Unix(),
		})

		signedIn, err := avatarSvc.SignInWithGoogle(t.Context(), idToken, rawNonce)
		if err != nil {
			t.Fatalf("SignInWithGoogle: %v", err)
		}
		cleanupUser(signedIn.User.ID)

		uid, err := uuid.Parse(signedIn.User.ID)
		if err != nil {
			t.Fatalf("parse user id: %v", err)
		}
		avatarKey := "users/" + uid.String() + "/avatars/pic.webp"
		if err := db.WithTenantTx(t.Context(), appPool, uid, func(tx pgx.Tx) error {
			_, execErr := tx.Exec(t.Context(), "UPDATE users SET avatar_gcs_key = $2 WHERE id = $1", uid.String(), avatarKey)
			return execErr
		}); err != nil {
			t.Fatalf("set avatar_gcs_key: %v", err)
		}

		refreshed, err := avatarSvc.Refresh(t.Context(), signedIn.RefreshToken)
		if err != nil {
			t.Fatalf("Refresh with avatar: %v", err)
		}
		wantURL := "https://storage.googleapis.com/reflection-read-user-media/" + avatarKey + "?signed=1"
		if refreshed.User.AvatarURL == nil || *refreshed.User.AvatarURL != wantURL {
			t.Fatalf("AvatarURL = %v, want %q", refreshed.User.AvatarURL, wantURL)
		}

		failSign = true
		degraded, err := avatarSvc.Refresh(t.Context(), refreshed.RefreshToken)
		if err != nil {
			t.Fatalf("Refresh should succeed when avatar signing fails: %v", err)
		}
		if degraded.User.AvatarURL != nil {
			t.Fatalf("AvatarURL = %v, want nil on signing failure", degraded.User.AvatarURL)
		}
	})
}

type stubMeHandler struct {
	reflectionreadv1connect.UnimplementedMeServiceHandler
	onGetMe func(context.Context)
}

func (s *stubMeHandler) GetMe(ctx context.Context, _ *connect.Request[reflectionreadv1.GetMeRequest]) (*connect.Response[reflectionreadv1.GetMeResponse], error) {
	if s.onGetMe != nil {
		s.onGetMe(ctx)
	}
	return connect.NewResponse(&reflectionreadv1.GetMeResponse{}), nil
}

func TestAuthInterceptor(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 12, 2, 12, 0, 0, 0, time.UTC)
	pemKey := generateEd25519PEM(t)
	signer, err := auth.NewTokenSigner(pemKey, "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewTokenSigner: %v", err)
	}
	expiredSigner, err := auth.NewTokenSigner(pemKey, "reflection-read", "reflection-read-ios", 15*time.Minute, func() time.Time { return now.Add(-time.Hour) })
	if err != nil {
		t.Fatalf("NewTokenSigner(expired): %v", err)
	}

	userID := uuid.NewV7()
	validToken, err := signer.Issue(userID)
	if err != nil {
		t.Fatalf("Issue: %v", err)
	}
	expiredToken, err := expiredSigner.Issue(userID)
	if err != nil {
		t.Fatalf("Issue(expired): %v", err)
	}

	cases := []struct {
		name             string
		authHeader       string
		publicProcedures []string
		wantCode         connect.Code
		wantUserID       uuid.UUID
	}{
		{name: "missing header", authHeader: "", wantCode: connect.CodeUnauthenticated},
		{name: "non-bearer scheme", authHeader: "Basic dXNlcjpwYXNz", wantCode: connect.CodeUnauthenticated},
		{name: "empty bearer token", authHeader: "Bearer ", wantCode: connect.CodeUnauthenticated},
		{name: "token with extra whitespace", authHeader: "Bearer " + validToken + " extra", wantCode: connect.CodeUnauthenticated},
		{name: "invalid jwt", authHeader: "Bearer forged.jwt.token", wantCode: connect.CodeUnauthenticated},
		{name: "expired jwt", authHeader: "Bearer " + expiredToken, wantCode: connect.CodeUnauthenticated},
		{name: "valid bearer token", authHeader: "Bearer " + validToken, wantUserID: userID},
		{name: "case-insensitive bearer scheme", authHeader: "bearer " + validToken, wantUserID: userID},
		{name: "public procedure bypasses auth", publicProcedures: []string{reflectionreadv1connect.MeServiceGetMeProcedure}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var gotUserID uuid.UUID
			mux := http.NewServeMux()
			path, handler := reflectionreadv1connect.NewMeServiceHandler(
				&stubMeHandler{
					onGetMe: func(ctx context.Context) {
						if uid, ok := auth.UserIDFromContext(ctx); ok {
							gotUserID = uid
						}
					},
				},
				connect.WithInterceptors(auth.NewAuthInterceptor(signer, tc.publicProcedures...)),
			)
			mux.Handle(path, handler)

			srv := httptest.NewUnstartedServer(mux)
			srv.Config.Protocols = server.NewProtocols()
			srv.Start()
			t.Cleanup(srv.Close)

			client := reflectionreadv1connect.NewMeServiceClient(newAuthH2CClient(), srv.URL, connect.WithGRPC())
			req := connect.NewRequest(&reflectionreadv1.GetMeRequest{})
			if tc.authHeader != "" {
				req.Header().Set("Authorization", tc.authHeader)
			}

			_, err := client.GetMe(t.Context(), req)
			if tc.wantCode != 0 {
				if got := connect.CodeOf(err); got != tc.wantCode {
					t.Fatalf("code = %v (err=%v), want %v", got, err, tc.wantCode)
				}
				return
			}
			if err != nil {
				t.Fatalf("GetMe failed: %v", err)
			}
			if gotUserID != tc.wantUserID {
				t.Fatalf("context userID = %s, want %s", gotUserID, tc.wantUserID)
			}
		})
	}
}
