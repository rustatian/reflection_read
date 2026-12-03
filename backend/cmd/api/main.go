// Command api runs the Reflection Read HTTP API server.
package main

import (
	"cmp"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"slices"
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

	app, err := newAPIApp(ctx, cfg, pool, logger)
	if err != nil {
		return err
	}
	defer func() {
		if closeErr := app.Close(); closeErr != nil {
			logger.Warn("failed to close api resources", slog.Any("error", closeErr))
		}
	}()

	srv := &http.Server{
		Addr:              ":" + cfg.Port,
		Handler:           app.Handler(pinger),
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

type apiApp struct {
	signer           *auth.TokenSigner
	authSvc          *auth.Service
	meSvc            *me.Service
	bookSvc          *books.Service
	libSvc           *library.Service
	insightSvc       *insights.Service
	syncSvc          *deltas.Service
	taskOIDCVerifier tasks.OIDCVerifier
	transcribeWorker *tasks.TranscribeWorker
	logger           *slog.Logger
	closers          []io.Closer
}

func (a *apiApp) Handler(pinger func(context.Context) error) http.Handler {
	if a.signer == nil {
		return server.NewHandler(pinger)
	}
	return server.NewHandler(pinger, func(mux *http.ServeMux) {
		auth.RegisterConnectRoutes(mux, a.authSvc, a.signer)
		me.RegisterConnectRoutes(mux, a.meSvc, a.signer)
		books.RegisterConnectRoutes(mux, a.bookSvc, a.signer, a.meSvc, a.logger)
		library.RegisterConnectRoutes(mux, a.libSvc, a.signer, a.meSvc, a.logger)
		insights.RegisterConnectRoutes(mux, a.insightSvc, a.signer, a.meSvc, a.logger)
		deltas.RegisterConnectRoutes(mux, a.syncSvc, a.signer)
		if a.taskOIDCVerifier != nil && a.transcribeWorker != nil {
			tasks.RegisterTranscribeRoute(mux, a.taskOIDCVerifier, a.logger, a.transcribeWorker.Handle)
		}
	})
}

func (a *apiApp) Close() error {
	var errs []error
	for _, c := range slices.Backward(a.closers) {
		errs = append(errs, c.Close())
	}
	return errors.Join(errs...)
}

func newAPIApp(ctx context.Context, cfg *apiConfig, pool *pgxpool.Pool, logger *slog.Logger) (*apiApp, error) {
	if err := cfg.validate(pool != nil); err != nil {
		return nil, err
	}
	if cfg.JWTKeyPEM == "" {
		return &apiApp{logger: logger}, nil
	}

	app := &apiApp{logger: logger}
	ok := false
	defer func() {
		if !ok {
			if closeErr := app.Close(); closeErr != nil {
				logger.Warn("failed to close api resources after startup error", slog.Any("error", closeErr))
			}
		}
	}()

	signer, err := auth.NewTokenSigner(
		[]byte(cfg.JWTKeyPEM),
		cfg.JWTIssuer,
		cfg.JWTAudience,
		auth.DefaultAccessTTL,
		time.Now,
	)
	if err != nil {
		return nil, fmt.Errorf("configure jwt signer: %w", err)
	}
	app.signer = signer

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
			return nil, fmt.Errorf("decode TOKEN_ENCRYPTION_KEY_BASE64: %w", err)
		}
		cipher, err := auth.NewTokenCipher(encKey)
		if err != nil {
			return nil, fmt.Errorf("configure token cipher: %w", err)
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
			return nil, fmt.Errorf("configure apple client: %w", err)
		}
		authCfg.AppleClient = appleClient
		meCfg.AppleRevoker = appleClient
	}

	if cfg.GoogleClientID != "" {
		authCfg.GoogleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultGoogleIssuer, auth.DefaultGoogleJWKSURL, cfg.GoogleClientID, nil)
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
			return nil, fmt.Errorf("configure user media store: %w", err)
		}
		mediaStore = openedMedia
		app.closers = append(app.closers, mediaStore)
		meCfg.Media = mediaStore
		libCfg.Media = mediaStore
		libCfg.AudioObjects = mediaStore
		insightCfg.Media = mediaStore
		syncCfg.Media = mediaStore
		authCfg.SignAvatarURL = func(signCtx context.Context, objectKey string) (string, error) {
			return mediaStore.SignGetURL(signCtx, objectKey, time.Now().UTC().Add(me.DefaultAvatarDownloadTTL))
		}
	}

	bookCfg := books.ServiceConfig{
		Pool:   pool,
		Logger: logger,
	}
	if cfg.ISBNdbAPIKey != "" {
		provider, err := books.NewISBNdbProvider(&books.ISBNdbConfig{APIKey: cfg.ISBNdbAPIKey})
		if err != nil {
			return nil, fmt.Errorf("configure isbndb provider: %w", err)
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
			return nil, fmt.Errorf("configure catalog cover store: %w", err)
		}
		app.closers = append(app.closers, catalogStore)
		bookCfg.Covers = catalogStore
		libCfg.CatalogCovers = catalogStore
		insightCfg.CatalogCovers = catalogStore
		syncCfg.CatalogCovers = catalogStore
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
			return nil, fmt.Errorf("configure gemini skill suggester: %w", err)
		}
		bookCfg.Suggester = suggester
	}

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
			return nil, fmt.Errorf("configure cloud tasks enqueuer: %w", err)
		}
		app.closers = append(app.closers, taskEnqueuer)
		libCfg.TranscribeEnqueuer = taskEnqueuer

		// Use context.Background so SIGTERM does not cancel in-flight JWKS refreshes during srv.Shutdown drain.
		app.taskOIDCVerifier = tasks.NewGoogleOIDCVerifier(context.Background(), &tasks.OIDCVerifierConfig{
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
			return nil, fmt.Errorf("configure gemini transcriber: %w", err)
		}

		app.transcribeWorker = tasks.NewTranscribeWorker(&tasks.TranscribeWorkerConfig{
			Pool:        pool,
			Objects:     mediaStore,
			Transcriber: transcriber,
			Logger:      logger,
		})
	}

	app.authSvc = auth.NewService(authCfg)
	app.meSvc = me.NewService(&meCfg)
	app.bookSvc = books.NewService(&bookCfg)
	if bookCfg.Covers != nil {
		libCfg.CoverEnsurer = app.bookSvc
	}
	app.libSvc = library.NewService(&libCfg)
	app.insightSvc = insights.NewService(&insightCfg)
	app.syncSvc = deltas.NewService(&syncCfg)

	ok = true
	return app, nil
}
