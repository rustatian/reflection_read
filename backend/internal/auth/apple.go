package auth

import (
	"cmp"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/x509"
	"encoding/json/v2"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

const (
	// DefaultAppleIssuer is the OIDC issuer URL for Sign in with Apple.
	DefaultAppleIssuer = "https://appleid.apple.com"
	// DefaultAppleJWKSURL is the JWKS URL for Sign in with Apple ID tokens.
	DefaultAppleJWKSURL = "https://appleid.apple.com/auth/keys"
	// DefaultAppleTokenEndpoint is the OAuth token endpoint for Sign in with Apple.
	DefaultAppleTokenEndpoint = "https://appleid.apple.com/auth/token"
	// DefaultAppleRevokeEndpoint is the OAuth token revocation endpoint for Sign in with Apple.
	DefaultAppleRevokeEndpoint = "https://appleid.apple.com/auth/revoke"

	appleClientSecretTTL = 5 * time.Minute
	appleHTTPTimeout     = 10 * time.Second
	maxAppleResponseSize = 1 << 20
)

// AppleClientConfig holds credentials and endpoint settings for Apple's REST API.
type AppleClientConfig struct {
	ClientID       string
	TeamID         string
	KeyID          string
	PrivateKeyPEM  []byte
	TokenEndpoint  string
	RevokeEndpoint string
	HTTPClient     *http.Client
	Now            func() time.Time
}

// AppleClient exchanges and revokes Sign in with Apple tokens using ES256 client secrets.
type AppleClient struct {
	clientID       string
	teamID         string
	keyID          string
	privateKey     *ecdsa.PrivateKey
	tokenEndpoint  string
	revokeEndpoint string
	httpClient     *http.Client
	now            func() time.Time
}

// NewAppleClient parses the PKCS#8 P-256 .p8 private key and builds an AppleClient.
func NewAppleClient(cfg AppleClientConfig) (*AppleClient, error) {
	if cfg.ClientID == "" || cfg.TeamID == "" || cfg.KeyID == "" {
		return nil, errors.New("apple client_id, team_id, and key_id are required")
	}

	block, _ := pem.Decode(cfg.PrivateKeyPEM)
	if block == nil {
		return nil, errors.New("decode apple private key pem: no pem block found")
	}

	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("parse apple pkcs8 private key: %w", err)
	}
	ecdsaKey, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || ecdsaKey.Curve != elliptic.P256() {
		return nil, errors.New("apple private key must be an ECDSA P-256 key")
	}

	httpClient := cfg.HTTPClient
	if httpClient == nil {
		httpClient = &http.Client{Timeout: appleHTTPTimeout}
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	return &AppleClient{
		clientID:       cfg.ClientID,
		teamID:         cfg.TeamID,
		keyID:          cfg.KeyID,
		privateKey:     ecdsaKey,
		tokenEndpoint:  cmp.Or(cfg.TokenEndpoint, DefaultAppleTokenEndpoint),
		revokeEndpoint: cmp.Or(cfg.RevokeEndpoint, DefaultAppleRevokeEndpoint),
		httpClient:     httpClient,
		now:            nowFn,
	}, nil
}

func (c *AppleClient) buildClientSecret(now time.Time) (string, error) {
	issuedAt := now.UTC()
	// Apple rejects array-encoded aud claims; MapClaims encodes aud as a scalar string.
	claims := jwt.MapClaims{
		"iss": c.teamID,
		"sub": c.clientID,
		"aud": DefaultAppleIssuer,
		"iat": issuedAt.Unix(),
		"exp": issuedAt.Add(appleClientSecretTTL).Unix(),
	}

	tok := jwt.NewWithClaims(jwt.SigningMethodES256, claims)
	tok.Header["kid"] = c.keyID

	signed, err := tok.SignedString(c.privateKey)
	if err != nil {
		return "", fmt.Errorf("sign apple client secret: %w", err)
	}
	return signed, nil
}

func (c *AppleClient) postForm(ctx context.Context, endpoint, op string, form url.Values) (int, []byte, string, error) {
	clientSecret, err := c.buildClientSecret(c.now())
	if err != nil {
		return 0, nil, "", err
	}
	form.Set("client_id", c.clientID)
	form.Set("client_secret", clientSecret)

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return 0, nil, "", fmt.Errorf("build apple %s request: %w", op, err)
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, nil, "", fmt.Errorf("call apple %s endpoint: %w", op, err)
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxAppleResponseSize))
		_ = resp.Body.Close()
	}()

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxAppleResponseSize))
	if err != nil {
		return 0, nil, "", fmt.Errorf("read apple %s response: %w", op, err)
	}

	var errCode string
	if resp.StatusCode != http.StatusOK {
		var errPayload struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(body, &errPayload)
		errCode = errPayload.Error
	}
	return resp.StatusCode, body, errCode, nil
}

// ExchangeAuthorizationCode swaps a one-time Apple authorization_code for an Apple refresh token.
func (c *AppleClient) ExchangeAuthorizationCode(ctx context.Context, code string) (string, error) {
	if code == "" {
		return "", ErrInvalidToken
	}

	status, body, errCode, err := c.postForm(ctx, c.tokenEndpoint, "token", url.Values{
		"grant_type": {"authorization_code"},
		"code":       {code},
	})
	if err != nil {
		return "", err
	}
	if status != http.StatusOK {
		if status == http.StatusBadRequest && errCode == "invalid_grant" {
			return "", fmt.Errorf("%w: apple authorization code rejected (invalid_grant)", ErrInvalidToken)
		}
		return "", fmt.Errorf("apple token endpoint returned status %d (%s)", status, cmp.Or(errCode, "unknown"))
	}

	var payload struct {
		RefreshToken string `json:"refresh_token"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return "", fmt.Errorf("decode apple token response: %w", err)
	}
	if payload.RefreshToken == "" {
		return "", errors.New("apple token response missing refresh_token")
	}

	return payload.RefreshToken, nil
}

// RevokeRefreshToken invalidates a user's Sign in with Apple refresh token during account deletion.
func (c *AppleClient) RevokeRefreshToken(ctx context.Context, refreshToken string) error {
	if refreshToken == "" {
		return ErrInvalidToken
	}

	status, _, errCode, err := c.postForm(ctx, c.revokeEndpoint, "revoke", url.Values{
		"token":           {refreshToken},
		"token_type_hint": {"refresh_token"},
	})
	if err != nil {
		return err
	}
	if status != http.StatusOK {
		return fmt.Errorf("apple revoke endpoint returned status %d (%s)", status, cmp.Or(errCode, "unknown"))
	}

	return nil
}
