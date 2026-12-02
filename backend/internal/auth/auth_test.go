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

	"github.com/golang-jwt/jwt/v5"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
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

func TestAuthHTTPFlows(t *testing.T) {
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

	mux := http.NewServeMux()
	auth.RegisterRoutes(mux, svc, signer)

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

	postJSON := func(target string, bearer string, body any) *httptest.ResponseRecorder {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		req := httptest.NewRequestWithContext(t.Context(), http.MethodPost, target, bytes.NewReader(raw))
		req.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			req.Header.Set("Authorization", "Bearer "+bearer)
		}
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		return rec
	}

	type authResp struct {
		AccessToken  string `json:"access_token"`
		TokenType    string `json:"token_type"`
		ExpiresIn    int    `json:"expires_in"`
		RefreshToken string `json:"refresh_token"`
		User         struct {
			ID          string `json:"id"`
			DisplayName string `json:"display_name"`
			Entitlement struct {
				Tier   string `json:"tier"`
				Status string `json:"status"`
			} `json:"entitlement"`
			Quota struct {
				VoiceMinutesLimit int `json:"voice_minutes_limit"`
				ReflectionsLimit  int `json:"reflections_limit"`
			} `json:"quota"`
		} `json:"user"`
	}

	t.Run("apple sign-in stores encrypted refresh token and reuses user on returning login", func(t *testing.T) {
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

		rec := postJSON("/v1/auth/apple", "", map[string]any{
			"id_token":           idToken,
			"authorization_code": "code-1",
			"nonce":              rawNonce,
			"display_name":       "Olga",
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200 (body: %s)", rec.Code, rec.Body.String())
		}

		var first authResp
		if err := json.Unmarshal(rec.Body.Bytes(), &first); err != nil {
			t.Fatalf("unmarshal response: %v", err)
		}
		cleanupUser(first.User.ID)

		if first.TokenType != "Bearer" || first.ExpiresIn != 900 || first.RefreshToken == "" {
			t.Fatalf("unexpected token fields: %+v", first)
		}
		if first.User.DisplayName != "Olga" || first.User.Entitlement.Tier != "free" || first.User.Quota.VoiceMinutesLimit != 10 {
			t.Fatalf("unexpected user fields: %+v", first.User)
		}
		if !bytes.Contains(rec.Body.Bytes(), []byte(`"focus_skills":[]`)) {
			t.Fatalf("expected focus_skills to marshal as empty array [], body: %s", rec.Body.String())
		}

		uid, err := signer.Verify(first.AccessToken)
		if err != nil || uid.String() != first.User.ID {
			t.Fatalf("access token verify: uid=%s err=%v want=%s", uid, err, first.User.ID)
		}

		// Verify Apple refresh token is stored encrypted and decrypts cleanly.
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

		// Returning sign-in reuses the same user ID and updates the encrypted Apple refresh token.
		rec2 := postJSON("/v1/auth/apple", "", map[string]any{
			"id_token":           idToken,
			"authorization_code": "code-2",
			"nonce":              rawNonce,
		})
		if rec2.Code != http.StatusOK {
			t.Fatalf("second apple login status = %d, want 200 (body: %s)", rec2.Code, rec2.Body.String())
		}
		var second authResp
		if err := json.Unmarshal(rec2.Body.Bytes(), &second); err != nil {
			t.Fatalf("unmarshal second response: %v", err)
		}
		if second.User.ID != first.User.ID {
			t.Fatalf("returning login user ID = %s, want %s", second.User.ID, first.User.ID)
		}
		if cc := rec2.Header().Get("Cache-Control"); cc != "no-store" {
			t.Fatalf("Cache-Control = %q, want %q", cc, "no-store")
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

	t.Run("google sign-in, token rotation, reuse family revocation, and logout", func(t *testing.T) {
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

		rec := postJSON("/v1/auth/google", "", map[string]any{
			"id_token": idToken,
			"nonce":    rawNonce,
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("google login status = %d, want 200 (body: %s)", rec.Code, rec.Body.String())
		}
		var login authResp
		if err := json.Unmarshal(rec.Body.Bytes(), &login); err != nil {
			t.Fatalf("unmarshal google login: %v", err)
		}
		cleanupUser(login.User.ID)

		// Rotate refresh token 1 -> refresh token 2.
		rotRec := postJSON("/v1/auth/refresh", "", map[string]any{
			"refresh_token": login.RefreshToken,
		})
		if rotRec.Code != http.StatusOK {
			t.Fatalf("refresh status = %d, want 200 (body: %s)", rotRec.Code, rotRec.Body.String())
		}
		var rotated authResp
		if err := json.Unmarshal(rotRec.Body.Bytes(), &rotated); err != nil {
			t.Fatalf("unmarshal rotated: %v", err)
		}
		if rotated.RefreshToken == login.RefreshToken {
			t.Fatal("refresh token must rotate on every refresh")
		}

		// Replaying already-rotated refresh token 1 must fail with 401 AND revoke the whole family.
		reuseRec := postJSON("/v1/auth/refresh", "", map[string]any{
			"refresh_token": login.RefreshToken,
		})
		if reuseRec.Code != http.StatusUnauthorized {
			t.Fatalf("reuse status = %d, want 401", reuseRec.Code)
		}

		// Now refresh token 2 (same family) must ALSO fail with 401.
		revokedRec := postJSON("/v1/auth/refresh", "", map[string]any{
			"refresh_token": rotated.RefreshToken,
		})
		if revokedRec.Code != http.StatusUnauthorized {
			t.Fatalf("family-revoked token status = %d, want 401", revokedRec.Code)
		}

		// Sign in again to test authenticated logout.
		rec2 := postJSON("/v1/auth/google", "", map[string]any{
			"id_token": idToken,
			"nonce":    rawNonce,
		})
		if rec2.Code != http.StatusOK {
			t.Fatalf("second google login status = %d, want 200", rec2.Code)
		}
		var login2 authResp
		if err := json.Unmarshal(rec2.Body.Bytes(), &login2); err != nil {
			t.Fatalf("unmarshal login2: %v", err)
		}

		// Unauthenticated logout must fail with 401.
		noAuthLogout := postJSON("/v1/auth/logout", "", map[string]any{
			"refresh_token": login2.RefreshToken,
		})
		if noAuthLogout.Code != http.StatusUnauthorized {
			t.Fatalf("unauthenticated logout status = %d, want 401", noAuthLogout.Code)
		}

		// Authenticated logout returns 204 and revokes refresh token.
		logoutRec := postJSON("/v1/auth/logout", login2.AccessToken, map[string]any{
			"refresh_token": login2.RefreshToken,
		})
		if logoutRec.Code != http.StatusNoContent {
			t.Fatalf("logout status = %d, want 204 (body: %s)", logoutRec.Code, logoutRec.Body.String())
		}

		afterLogout := postJSON("/v1/auth/refresh", "", map[string]any{
			"refresh_token": login2.RefreshToken,
		})
		if afterLogout.Code != http.StatusUnauthorized {
			t.Fatalf("refresh after logout status = %d, want 401", afterLogout.Code)
		}
	})

	t.Run("validation and error cases", func(t *testing.T) {
		badCases := []struct {
			name       string
			path       string
			bearer     string
			body       any
			wantStatus int
		}{
			{
				name:       "apple rejects missing fields",
				path:       "/v1/auth/apple",
				body:       map[string]any{"id_token": ""},
				wantStatus: http.StatusBadRequest,
			},
			{
				name:       "google rejects missing nonce",
				path:       "/v1/auth/google",
				body:       map[string]any{"id_token": "abc"},
				wantStatus: http.StatusBadRequest,
			},
			{
				name:       "refresh rejects unknown token",
				path:       "/v1/auth/refresh",
				body:       map[string]any{"refresh_token": "unknown-refresh-token-1234567890"},
				wantStatus: http.StatusUnauthorized,
			},
			{
				name:       "refresh rejects short token",
				path:       "/v1/auth/refresh",
				body:       map[string]any{"refresh_token": "short"},
				wantStatus: http.StatusBadRequest,
			},
			{
				name:       "apple rejects forged id token",
				path:       "/v1/auth/apple",
				body:       map[string]any{"id_token": "forged.jwt.token", "authorization_code": "code-1", "nonce": "nonce-12345678"},
				wantStatus: http.StatusUnauthorized,
			},
			{
				name: "apple rejects invalid authorization code",
				path: "/v1/auth/apple",
				body: map[string]any{
					"id_token": signRSAIDToken(t, appleRSA, "apple-1", jwt.MapClaims{
						"iss":   "https://appleid.apple.com",
						"aud":   "com.rustatian.reflectionread",
						"sub":   "apple-bad-code-" + uuid.NewV7().String(),
						"nonce": sha256Hex("nonce-bad-code-123"),
						"iat":   time.Now().Unix(),
						"exp":   time.Now().Add(10 * time.Minute).Unix(),
					}),
					"authorization_code": "bad-code",
					"nonce":              "nonce-bad-code-123",
				},
				wantStatus: http.StatusUnauthorized,
			},
			{
				name:       "google rejects unknown json field",
				path:       "/v1/auth/google",
				body:       map[string]any{"id_token": "abc", "nonce": "nonce-12345678", "extra": true},
				wantStatus: http.StatusBadRequest,
			},
		}

		for _, tc := range badCases {
			t.Run(tc.name, func(t *testing.T) {
				rec := postJSON(tc.path, tc.bearer, tc.body)
				if rec.Code != tc.wantStatus {
					t.Fatalf("status = %d, want %d (body: %s)", rec.Code, tc.wantStatus, rec.Body.String())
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
}

func TestRequireAuth(t *testing.T) {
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
		name       string
		authHeader string
		wantStatus int
		wantUserID uuid.UUID
	}{
		{name: "missing header", authHeader: "", wantStatus: http.StatusUnauthorized},
		{name: "non-bearer scheme", authHeader: "Basic dXNlcjpwYXNz", wantStatus: http.StatusUnauthorized},
		{name: "empty bearer token", authHeader: "Bearer ", wantStatus: http.StatusUnauthorized},
		{name: "token with extra whitespace", authHeader: "Bearer " + validToken + " extra", wantStatus: http.StatusUnauthorized},
		{name: "invalid jwt", authHeader: "Bearer forged.jwt.token", wantStatus: http.StatusUnauthorized},
		{name: "expired jwt", authHeader: "Bearer " + expiredToken, wantStatus: http.StatusUnauthorized},
		{name: "valid bearer token", authHeader: "Bearer " + validToken, wantStatus: http.StatusOK, wantUserID: userID},
		{name: "case-insensitive bearer scheme", authHeader: "bearer " + validToken, wantStatus: http.StatusOK, wantUserID: userID},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var gotUserID uuid.UUID
			protected := auth.RequireAuth(signer)(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				uid, ok := auth.UserIDFromContext(r.Context())
				if !ok {
					http.Error(w, "missing user id", http.StatusInternalServerError)
					return
				}
				gotUserID = uid
				w.WriteHeader(http.StatusOK)
			}))

			req := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/v1/me", nil)
			if tc.authHeader != "" {
				req.Header.Set("Authorization", tc.authHeader)
			}
			rec := httptest.NewRecorder()
			protected.ServeHTTP(rec, req)

			if rec.Code != tc.wantStatus {
				t.Fatalf("status = %d, want %d (body: %s)", rec.Code, tc.wantStatus, rec.Body.String())
			}
			if tc.wantStatus == http.StatusOK && gotUserID != tc.wantUserID {
				t.Fatalf("context userID = %s, want %s", gotUserID, tc.wantUserID)
			}
		})
	}
}
