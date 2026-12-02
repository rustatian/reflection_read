package auth

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
)

const (
	// DefaultGoogleIssuer is the OIDC issuer URL for Google Sign-In.
	DefaultGoogleIssuer = "https://accounts.google.com"
	// DefaultGoogleJWKSURL is the JWKS URL for Google OIDC ID tokens.
	DefaultGoogleJWKSURL = "https://www.googleapis.com/oauth2/v3/certs"

	oidcHTTPTimeout = 10 * time.Second
)

// OIDCClaims holds verified identity claims extracted from an Apple or Google ID token.
type OIDCClaims struct {
	Subject string
	Email   string
	Name    string
}

// OIDCVerifier verifies an upstream OIDC ID token and binds it to the caller's raw nonce.
type OIDCVerifier interface {
	Verify(ctx context.Context, rawIDToken, rawNonce string) (OIDCClaims, error)
}

type jwksErrKey struct{}

// jwksKeySet preserves typed JWKS fetch errors before go-oidc formats them with %v.
type jwksKeySet struct {
	inner oidc.KeySet
}

func (k jwksKeySet) VerifySignature(ctx context.Context, rawJWT string) ([]byte, error) {
	payload, err := k.inner.VerifySignature(ctx, rawJWT)
	if err != nil {
		if _, isURLErr := errors.AsType[*url.Error](err); isURLErr || errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
			if slot, ok := ctx.Value(jwksErrKey{}).(*error); ok {
				*slot = err
			}
		}
		return nil, err
	}
	return payload, nil
}

// RemoteOIDCVerifier verifies OIDC ID tokens using a cached remote JWKS key set.
type RemoteOIDCVerifier struct {
	verifier   *oidc.IDTokenVerifier
	httpClient *http.Client
}

// NewRemoteOIDCVerifier builds an OIDC ID token verifier backed by a cached remote JWKS URL.
func NewRemoteOIDCVerifier(ctx context.Context, issuer, jwksURL, clientID string, httpClient *http.Client) *RemoteOIDCVerifier {
	if httpClient == nil {
		httpClient = &http.Client{Timeout: oidcHTTPTimeout}
	}

	keySet := jwksKeySet{inner: oidc.NewRemoteKeySet(oidc.ClientContext(ctx, httpClient), jwksURL)}
	verifier := oidc.NewVerifier(issuer, keySet, &oidc.Config{
		ClientID: clientID,
	})

	return &RemoteOIDCVerifier{
		verifier:   verifier,
		httpClient: httpClient,
	}
}

// Verify validates the ID token signature, issuer, audience, expiry, and SHA-256 nonce hash.
func (v *RemoteOIDCVerifier) Verify(ctx context.Context, rawIDToken, rawNonce string) (OIDCClaims, error) {
	if rawIDToken == "" || rawNonce == "" {
		return OIDCClaims{}, ErrInvalidToken
	}

	var jwksErr error
	verifyCtx := context.WithValue(oidc.ClientContext(ctx, v.httpClient), jwksErrKey{}, &jwksErr)
	idToken, err := v.verifier.Verify(verifyCtx, rawIDToken)
	if err != nil {
		if jwksErr != nil {
			return OIDCClaims{}, fmt.Errorf("fetch oidc jwks: %w", jwksErr)
		}
		return OIDCClaims{}, fmt.Errorf("%w: verify oidc id token: %w", ErrInvalidToken, err)
	}

	sum := sha256.Sum256([]byte(rawNonce))
	expectedNonce := hex.EncodeToString(sum[:])
	if idToken.Nonce == "" || subtle.ConstantTimeCompare([]byte(idToken.Nonce), []byte(expectedNonce)) != 1 {
		return OIDCClaims{}, fmt.Errorf("%w: oidc nonce mismatch", ErrInvalidToken)
	}
	if idToken.Subject == "" {
		return OIDCClaims{}, fmt.Errorf("%w: oidc subject is empty", ErrInvalidToken)
	}

	var extra struct {
		Email string `json:"email"`
		Name  string `json:"name"`
	}
	if err := idToken.Claims(&extra); err != nil {
		return OIDCClaims{}, fmt.Errorf("%w: decode oidc claims: %w", ErrInvalidToken, err)
	}

	return OIDCClaims{
		Subject: idToken.Subject,
		Email:   extra.Email,
		Name:    extra.Name,
	}, nil
}
