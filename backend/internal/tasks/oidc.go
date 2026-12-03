package tasks

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"

	"github.com/rustatian/reflection_read/backend/internal/auth"
)

const oidcHTTPTimeout = 10 * time.Second

var (
	// ErrUnauthenticated indicates a missing, malformed, expired, or untrusted OIDC Bearer token (HTTP 401).
	ErrUnauthenticated = errors.New("unauthenticated task caller")
	// ErrForbidden indicates a valid Google OIDC token whose service account identity is not allowed (HTTP 403).
	ErrForbidden = errors.New("forbidden task caller")
)

// OIDCVerifier verifies the Google-signed OIDC Bearer token attached by Cloud Tasks.
type OIDCVerifier interface {
	Verify(ctx context.Context, rawIDToken string) error
}

// OIDCVerifierConfig configures Google OIDC ID token verification for internal Cloud Tasks targets.
type OIDCVerifierConfig struct {
	Issuer        string
	JWKSURL       string
	Audience      string
	ExpectedEmail string
	HTTPClient    *http.Client
}

type jwksErrKey struct{}

// jwksKeySet preserves transient JWKS fetch errors before go-oidc formats them with %v.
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

// GoogleOIDCVerifier verifies Google OIDC tokens against cached Google JWKS keys and an expected invoker email.
type GoogleOIDCVerifier struct {
	verifier      *oidc.IDTokenVerifier
	expectedEmail string
	httpClient    *http.Client
}

// statusCheckTransport turns non-200 JWKS HTTP responses into transport errors so http.Client.Do
// wraps them in *url.Error for 503 outage detection inside go-oidc.
type statusCheckTransport struct {
	base http.RoundTripper
}

func (t statusCheckTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	base := t.base
	if base == nil {
		base = http.DefaultTransport
	}
	resp, err := base.RoundTrip(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		_ = resp.Body.Close()
		return nil, fmt.Errorf("jwks endpoint returned status %d", resp.StatusCode)
	}
	return resp, nil
}

// NewGoogleOIDCVerifier builds a Google OIDC verifier for Cloud Tasks HTTP requests.
func NewGoogleOIDCVerifier(ctx context.Context, cfg *OIDCVerifierConfig) *GoogleOIDCVerifier {
	if cfg == nil {
		cfg = &OIDCVerifierConfig{}
	}

	copied := http.Client{Timeout: oidcHTTPTimeout}
	if cfg.HTTPClient != nil {
		copied = *cfg.HTTPClient
	}
	copied.Transport = statusCheckTransport{base: copied.Transport}
	httpClient := &copied
	issuer := cmp.Or(strings.TrimSpace(cfg.Issuer), auth.DefaultGoogleIssuer)
	jwksURL := cmp.Or(strings.TrimSpace(cfg.JWKSURL), auth.DefaultGoogleJWKSURL)

	keySet := jwksKeySet{inner: oidc.NewRemoteKeySet(oidc.ClientContext(ctx, httpClient), jwksURL)}
	verifier := oidc.NewVerifier(issuer, keySet, &oidc.Config{
		ClientID: strings.TrimSpace(cfg.Audience),
	})

	return &GoogleOIDCVerifier{
		verifier:      verifier,
		expectedEmail: strings.TrimSpace(cfg.ExpectedEmail),
		httpClient:    httpClient,
	}
}

// Verify checks token signature, expiry, issuer, audience, verified email, and expected service account identity.
func (v *GoogleOIDCVerifier) Verify(ctx context.Context, rawIDToken string) error {
	if strings.TrimSpace(rawIDToken) == "" {
		return ErrUnauthenticated
	}

	var jwksErr error
	verifyCtx := context.WithValue(oidc.ClientContext(ctx, v.httpClient), jwksErrKey{}, &jwksErr)
	idToken, err := v.verifier.Verify(verifyCtx, rawIDToken)
	if err != nil {
		if jwksErr != nil {
			return fmt.Errorf("fetch google oidc jwks: %w", jwksErr)
		}
		return fmt.Errorf("%w: %w", ErrUnauthenticated, err)
	}

	var claims struct {
		Email         string `json:"email"`
		EmailVerified bool   `json:"email_verified"`
	}
	if err := idToken.Claims(&claims); err != nil {
		return fmt.Errorf("%w: decode claims: %w", ErrUnauthenticated, err)
	}
	if strings.TrimSpace(claims.Email) == "" {
		return fmt.Errorf("%w: email claim is empty", ErrUnauthenticated)
	}
	if !claims.EmailVerified || !strings.EqualFold(claims.Email, v.expectedEmail) {
		return ErrForbidden
	}

	return nil
}
