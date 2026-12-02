package auth

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"time"
	"uuid"

	"github.com/golang-jwt/jwt/v5"
)

const refreshTokenRandomBytes = 32

// ErrInvalidToken reports an expired, malformed, revoked, or unverifiable token.
var ErrInvalidToken = errors.New("invalid token")

// TokenSigner issues and verifies short-lived JWT access tokens.
type TokenSigner struct {
	method   jwt.SigningMethod
	privKey  crypto.Signer
	pubKey   crypto.PublicKey
	issuer   string
	audience string
	ttl      time.Duration
	now      func() time.Time
}

// NewTokenSigner parses a PKCS#8 Ed25519 or ECDSA P-256 PEM private key and configures JWT signing.
func NewTokenSigner(privateKeyPEM []byte, issuer, audience string, ttl time.Duration, now func() time.Time) (*TokenSigner, error) {
	if issuer == "" || audience == "" {
		return nil, errors.New("jwt issuer and audience are required")
	}
	if ttl <= 0 {
		return nil, errors.New("jwt ttl must be positive")
	}
	if now == nil {
		now = time.Now
	}

	block, _ := pem.Decode(privateKeyPEM)
	if block == nil {
		return nil, errors.New("decode jwt signing key pem: no pem block found")
	}

	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("parse pkcs8 signing key: %w", err)
	}

	var (
		method  jwt.SigningMethod
		privKey crypto.Signer
		pubKey  crypto.PublicKey
	)

	switch k := parsed.(type) {
	case ed25519.PrivateKey:
		method = jwt.SigningMethodEdDSA
		privKey = k
		pubKey = k.Public()
	case *ecdsa.PrivateKey:
		if k.Curve != elliptic.P256() {
			return nil, fmt.Errorf("unsupported ecdsa curve %s: require P-256", k.Curve.Params().Name)
		}
		method = jwt.SigningMethodES256
		privKey = k
		pubKey = &k.PublicKey
	default:
		return nil, fmt.Errorf("unsupported jwt signing key type %T: require Ed25519 or ECDSA P-256", parsed)
	}

	return &TokenSigner{
		method:   method,
		privKey:  privKey,
		pubKey:   pubKey,
		issuer:   issuer,
		audience: audience,
		ttl:      ttl,
		now:      now,
	}, nil
}

// TTL returns the configured access token lifetime.
func (s *TokenSigner) TTL() time.Duration {
	return s.ttl
}

// Issue signs a short-lived access JWT for userID.
func (s *TokenSigner) Issue(userID uuid.UUID) (string, error) {
	if userID == uuid.Nil() {
		return "", errors.New("cannot issue access token for nil user id")
	}

	issuedAt := s.now().UTC()
	claims := jwt.RegisteredClaims{
		Issuer:    s.issuer,
		Subject:   userID.String(),
		Audience:  jwt.ClaimStrings{s.audience},
		IssuedAt:  jwt.NewNumericDate(issuedAt),
		NotBefore: jwt.NewNumericDate(issuedAt),
		ExpiresAt: jwt.NewNumericDate(issuedAt.Add(s.ttl)),
		ID:        uuid.NewV7().String(),
	}

	signed, err := jwt.NewWithClaims(s.method, claims).SignedString(s.privKey)
	if err != nil {
		return "", fmt.Errorf("sign access jwt: %w", err)
	}

	return signed, nil
}

// Verify validates rawToken's signature, algorithm, issuer, audience, and expiry, returning the user UUID.
func (s *TokenSigner) Verify(rawToken string) (uuid.UUID, error) {
	if rawToken == "" {
		return uuid.Nil(), ErrInvalidToken
	}

	var claims jwt.RegisteredClaims
	parsed, err := jwt.ParseWithClaims(
		rawToken,
		&claims,
		func(*jwt.Token) (any, error) {
			return s.pubKey, nil
		},
		jwt.WithValidMethods([]string{s.method.Alg()}),
		jwt.WithIssuer(s.issuer),
		jwt.WithAudience(s.audience),
		jwt.WithExpirationRequired(),
		jwt.WithTimeFunc(s.now),
	)
	if err != nil || !parsed.Valid {
		return uuid.Nil(), ErrInvalidToken
	}

	userID, err := uuid.Parse(claims.Subject)
	if err != nil || userID == uuid.Nil() {
		return uuid.Nil(), ErrInvalidToken
	}

	return userID, nil
}

// GenerateRefreshToken creates a high-entropy opaque refresh token and its SHA-256 digest.
func GenerateRefreshToken() (raw string, hash []byte, err error) {
	buf := make([]byte, refreshTokenRandomBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", nil, fmt.Errorf("generate refresh token: %w", err)
	}

	raw = base64.RawURLEncoding.EncodeToString(buf)
	return raw, HashRefreshToken(raw), nil
}

// HashRefreshToken computes the SHA-256 digest stored in user_sessions.refresh_token_hash.
func HashRefreshToken(raw string) []byte {
	sum := sha256.Sum256([]byte(raw))
	return sum[:]
}
