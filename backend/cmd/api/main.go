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
	"github.com/rustatian/reflection_read/backend/internal/books"
	"github.com/rustatian/reflection_read/backend/internal/db"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/insights"
	"github.com/rustatian/reflection_read/backend/internal/library"
	"github.com/rustatian/reflection_read/backend/internal/me"
	"github.com/rustatian/reflection_read/backend/internal/media"
	"github.com/rustatian/reflection_read/backend/internal/server"
	"github.com/rustatian/reflection_read/backend/internal/tasks"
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

	cfg := loadAPIConfig()

	var (
		pool   *pgxpool.Pool
		pinger func(context.Context) error
	)
	if cfg.DatabaseURL != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		opened, err := db.Open(openCtx, cfg.DatabaseURL)
		cancel()
		if err != nil {
			return err
		}
		defer opened.Close()
		pool = opened
		pinger = pool.Ping
	}

	apiRoutes, cleanup, err := buildAPIRoutes(ctx, cfg, pool, logger)
	if err != nil {
		return err
	}
	if cleanup != nil {
		defer cleanup()
	}

	srv := &http.Server{
		Addr:              ":" + cfg.Port,
		Handler:           server.NewHandler(pinger, apiRoutes),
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

func buildAPIRoutes(ctx context.Context, cfg *apiConfig, pool *pgxpool.Pool, logger *slog.Logger) (func(*http.ServeMux), func(), error) {
	if err := cfg.validate(pool != nil); err != nil {
		return nil, nil, err
	}
	if cfg.JWTKeyPEM == "" {
		return nil, nil, nil
	}

	signer, err := auth.NewTokenSigner(
		[]byte(cfg.JWTKeyPEM),
		cfg.JWTIssuer,
		cfg.JWTAudience,
		auth.DefaultAccessTTL,
		time.Now,
	)
	if err != nil {
		return nil, nil, fmt.Errorf("configure jwt signer: %w", err)
	}

	authCfg := auth.ServiceConfig{
		Pool:        pool,
		TokenSigner: signer,
		RefreshTTL:  auth.DefaultRefreshTTL,
		Logger:      logger,
	}
	meCfg := me.ServiceConfig{
		Pool:   pool,
		Logger: logger,
	}
	libCfg := library.ServiceConfig{
		Pool:   pool,
		Logger: logger,
	}
	insightCfg := insights.ServiceConfig{
		Pool:   pool,
		Logger: logger,
	}
	syncCfg := deltas.ServiceConfig{
		Pool:   pool,
		Logger: logger,
	}

	if cfg.TokenEncryptionKeyB64 != "" {
		encKey, err := base64.StdEncoding.DecodeString(cfg.TokenEncryptionKeyB64)
		if err != nil {
			return nil, nil, fmt.Errorf("decode TOKEN_ENCRYPTION_KEY_BASE64: %w", err)
		}
		cipher, err := auth.NewTokenCipher(encKey)
		if err != nil {
			return nil, nil, fmt.Errorf("configure token cipher: %w", err)
		}
		authCfg.TokenCipher = cipher
		meCfg.TokenCipher = cipher
	}

	// Use context.Background so SIGTERM does not cancel in-flight JWKS refreshes during srv.Shutdown drain.
	if cfg.AppleClientID != "" {
		authCfg.AppleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultAppleIssuer, auth.DefaultAppleJWKSURL, cfg.AppleClientID, nil)

		appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
			ClientID:      cfg.AppleClientID,
			TeamID:        cfg.AppleTeamID,
			KeyID:         cfg.AppleKeyID,
			PrivateKeyPEM: []byte(cfg.ApplePrivateKeyPEM),
		})
		if err != nil {
			return nil, nil, fmt.Errorf("configure apple client: %w", err)
		}
		authCfg.AppleClient = appleClient
		meCfg.AppleRevoker = appleClient
	}

	if cfg.GoogleClientID != "" {
		authCfg.GoogleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultGoogleIssuer, auth.DefaultGoogleJWKSURL, cfg.GoogleClientID, nil)
	}

	var cleanups []func()
	closeAll := func() {
		for _, fn := range cleanups {
			fn()
		}
	}

	var mediaStore *media.GCSStore
	if cfg.UserMediaBucket != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		openedMedia, err := media.NewGCSStore(openCtx, &media.GCSStoreConfig{
			Bucket:              cfg.UserMediaBucket,
			ServiceAccountEmail: cfg.SigningServiceAccount,
		})
		cancel()
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("configure user media store: %w", err)
		}
		mediaStore = openedMedia
		meCfg.Media = mediaStore
		libCfg.Media = mediaStore
		libCfg.AudioObjects = mediaStore
		insightCfg.Media = mediaStore
		syncCfg.Media = mediaStore
		authCfg.SignAvatarURL = func(signCtx context.Context, objectKey string) (string, error) {
			return mediaStore.SignGetURL(signCtx, objectKey, time.Now().UTC().Add(me.DefaultAvatarDownloadTTL))
		}
		cleanups = append(cleanups, func() {
			if closeErr := mediaStore.Close(); closeErr != nil {
				logger.Warn("failed to close user media store", slog.Any("error", closeErr))
			}
		})
	}

	bookCfg := books.ServiceConfig{
		Pool:   pool,
		Logger: logger,
	}
	if cfg.ISBNdbAPIKey != "" {
		provider, err := books.NewISBNdbProvider(&books.ISBNdbConfig{APIKey: cfg.ISBNdbAPIKey})
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("configure isbndb provider: %w", err)
		}
		bookCfg.Provider = provider
	}
	if cfg.CatalogCoversBucket != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		catalogStore, err := media.NewCatalogStore(openCtx, &media.CatalogStoreConfig{
			Bucket: cfg.CatalogCoversBucket,
		})
		cancel()
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("configure catalog cover store: %w", err)
		}
		bookCfg.Covers = catalogStore
		libCfg.CatalogCovers = catalogStore
		insightCfg.CatalogCovers = catalogStore
		syncCfg.CatalogCovers = catalogStore
		cleanups = append(cleanups, func() {
			if closeErr := catalogStore.Close(); closeErr != nil {
				logger.Warn("failed to close catalog cover store", slog.Any("error", closeErr))
			}
		})
	}
	if cfg.GCPProject != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		suggester, err := books.NewGeminiSkillSuggester(openCtx, &books.GeminiSkillConfig{
			Project:  cfg.GCPProject,
			Location: cfg.GCPLocation,
			Model:    cfg.GeminiSkillModel,
		})
		cancel()
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("configure gemini skill suggester: %w", err)
		}
		bookCfg.Suggester = suggester
	}

	var (
		taskOIDCVerifier tasks.OIDCVerifier
		transcribeWorker *tasks.TranscribeWorker
	)
	if cfg.hasCloudTasksConfig() {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		taskEnqueuer, err := tasks.NewCloudTasksEnqueuer(openCtx, &tasks.CloudTasksConfig{
			Project:      cfg.GCPProject,
			Location:     cfg.CloudTasksLocation,
			Queue:        cfg.CloudTasksQueue,
			TargetURL:    cfg.CloudTasksTargetURL,
			InvokerEmail: cfg.CloudTasksInvokerEmail,
			Audience:     cfg.CloudTasksAudience,
		})
		cancel()
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("configure cloud tasks enqueuer: %w", err)
		}
		libCfg.TranscribeEnqueuer = taskEnqueuer
		cleanups = append(cleanups, func() {
			if closeErr := taskEnqueuer.Close(); closeErr != nil {
				logger.Warn("failed to close cloud tasks enqueuer", slog.Any("error", closeErr))
			}
		})

		// Use context.Background so SIGTERM does not cancel in-flight JWKS refreshes during srv.Shutdown drain.
		taskOIDCVerifier = tasks.NewGoogleOIDCVerifier(context.Background(), &tasks.OIDCVerifierConfig{
			Audience:      cmp.Or(cfg.CloudTasksAudience, strings.TrimRight(cfg.CloudTasksTargetURL, "/")),
			ExpectedEmail: cfg.CloudTasksInvokerEmail,
		})

		openCtx, cancel = context.WithTimeout(ctx, startupTimeout)
		transcriber, err := tasks.NewGeminiTranscriber(openCtx, &tasks.GeminiTranscribeConfig{
			Project:  cfg.GCPProject,
			Location: cfg.GCPLocation,
			Model:    cfg.GeminiAIModel,
		})
		cancel()
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("configure gemini transcriber: %w", err)
		}

		transcribeWorker = tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
			Pool:        pool,
			Objects:     mediaStore,
			Transcriber: transcriber,
			Logger:      logger,
		})
	}

	authSvc := auth.NewService(authCfg)
	meSvc := me.NewService(&meCfg)
	bookSvc := books.NewService(&bookCfg)
	if bookCfg.Covers != nil {
		libCfg.CoverEnsurer = bookSvc
	}
	libSvc := library.NewService(&libCfg)
	insightSvc := insights.NewService(&insightCfg)
	syncSvc := deltas.NewService(&syncCfg)
	return func(mux *http.ServeMux) {
		auth.RegisterConnectRoutes(mux, authSvc, signer)
		me.RegisterConnectRoutes(mux, meSvc, signer)
		books.RegisterConnectRoutes(mux, bookSvc, signer, meSvc, logger)
		library.RegisterConnectRoutes(mux, libSvc, signer, meSvc, logger)
		insights.RegisterConnectRoutes(mux, insightSvc, signer, meSvc, logger)
		deltas.RegisterConnectRoutes(mux, syncSvc, signer)
		if taskOIDCVerifier != nil && transcribeWorker != nil {
			tasks.RegisterTranscribeRoute(mux, taskOIDCVerifier, logger, transcribeWorker.Handle)
		}
	}, closeAll, nil
}
