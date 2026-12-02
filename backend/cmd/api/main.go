// Command api runs the Reflection Read HTTP API server.
package main

import (
	"cmp"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/server"
)

const (
	readHeaderTimeout  = 10 * time.Second
	idleTimeout        = 60 * time.Second
	shutdownTimeout    = 10 * time.Second
	startupTimeout     = 10 * time.Second
	defaultJWTIssuer   = "reflection-read"
	defaultJWTAudience = "reflection-read-ios"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(logger); err != nil {
		logger.Error("server exited with error", slog.Any("error", err))
		os.Exit(1)
	}
}

func run(logger *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	var (
		pool   *pgxpool.Pool
		pinger func(context.Context) error
	)
	if databaseURL := strings.TrimSpace(os.Getenv("DATABASE_URL")); databaseURL != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		opened, err := db.Open(openCtx, databaseURL)
		cancel()
		if err != nil {
			return err
		}
		defer opened.Close()
		pool = opened
		pinger = pool.Ping
	}

	authRoutes, err := buildAuthRoutes(pool, logger)
	if err != nil {
		return err
	}

	port := cmp.Or(strings.TrimSpace(os.Getenv("PORT")), "8080")
	srv := &http.Server{
		Addr:              ":" + port,
		Handler:           server.NewHandler(pinger, authRoutes),
		Protocols:         server.NewProtocols(),
		ReadHeaderTimeout: readHeaderTimeout,
		IdleTimeout:       idleTimeout,
	}

	errCh := make(chan error, 1)
	go func() {
		logger.Info("api server listening", slog.String("addr", srv.Addr))
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
		close(errCh)
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
		logger.Info("shutting down api server")
		shutdownCtx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
		defer cancel()
		return srv.Shutdown(shutdownCtx)
	}
}

func buildAuthRoutes(pool *pgxpool.Pool, logger *slog.Logger) (func(*http.ServeMux), error) {
	jwtKeyPEM := envPEM("JWT_SIGNING_KEY_PEM")
	rawEncKey := strings.TrimSpace(os.Getenv("TOKEN_ENCRYPTION_KEY_BASE64"))
	appleClientID := strings.TrimSpace(os.Getenv("APPLE_CLIENT_ID"))
	googleClientID := strings.TrimSpace(os.Getenv("GOOGLE_CLIENT_ID"))

	if jwtKeyPEM == "" {
		if rawEncKey != "" || appleClientID != "" || googleClientID != "" {
			return nil, errors.New("JWT_SIGNING_KEY_PEM is required when auth provider settings are configured")
		}
		return nil, nil
	}
	if pool == nil {
		return nil, errors.New("DATABASE_URL is required when JWT_SIGNING_KEY_PEM is configured")
	}

	signer, err := auth.NewTokenSigner(
		[]byte(jwtKeyPEM),
		cmp.Or(strings.TrimSpace(os.Getenv("JWT_ISSUER")), defaultJWTIssuer),
		cmp.Or(strings.TrimSpace(os.Getenv("JWT_AUDIENCE")), defaultJWTAudience),
		auth.DefaultAccessTTL,
		time.Now,
	)
	if err != nil {
		return nil, fmt.Errorf("configure jwt signer: %w", err)
	}

	cfg := auth.ServiceConfig{
		Pool:        pool,
		TokenSigner: signer,
		RefreshTTL:  auth.DefaultRefreshTTL,
		Logger:      logger,
	}

	if rawEncKey != "" {
		encKey, err := base64.StdEncoding.DecodeString(rawEncKey)
		if err != nil {
			return nil, fmt.Errorf("decode TOKEN_ENCRYPTION_KEY_BASE64: %w", err)
		}
		cipher, err := auth.NewTokenCipher(encKey)
		if err != nil {
			return nil, fmt.Errorf("configure token cipher: %w", err)
		}
		cfg.TokenCipher = cipher
	}

	// Use context.Background so SIGTERM does not cancel in-flight JWKS refreshes during srv.Shutdown drain.
	if appleClientID != "" {
		cfg.AppleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultAppleIssuer, auth.DefaultAppleJWKSURL, appleClientID, nil)

		appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
			ClientID:      appleClientID,
			TeamID:        strings.TrimSpace(os.Getenv("APPLE_TEAM_ID")),
			KeyID:         strings.TrimSpace(os.Getenv("APPLE_KEY_ID")),
			PrivateKeyPEM: []byte(envPEM("APPLE_PRIVATE_KEY_PEM")),
		})
		if err != nil {
			return nil, fmt.Errorf("configure apple client: %w", err)
		}
		if cfg.TokenCipher == nil {
			return nil, errors.New("TOKEN_ENCRYPTION_KEY_BASE64 is required when APPLE_CLIENT_ID is configured")
		}
		cfg.AppleClient = appleClient
	}

	if googleClientID != "" {
		cfg.GoogleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultGoogleIssuer, auth.DefaultGoogleJWKSURL, googleClientID, nil)
	}

	svc := auth.NewService(cfg)
	return func(mux *http.ServeMux) {
		auth.RegisterConnectRoutes(mux, svc, signer)
	}, nil
}

func envPEM(key string) string {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return ""
	}
	return strings.ReplaceAll(raw, `\n`, "\n")
}
