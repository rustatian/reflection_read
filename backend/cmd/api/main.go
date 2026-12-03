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

	apiRoutes, cleanup, err := buildAPIRoutes(ctx, pool, logger)
	if err != nil {
		return err
	}
	if cleanup != nil {
		defer cleanup()
	}

	port := cmp.Or(strings.TrimSpace(os.Getenv("PORT")), "8080")
	srv := &http.Server{
		Addr:              ":" + port,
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

func buildAPIRoutes(ctx context.Context, pool *pgxpool.Pool, logger *slog.Logger) (func(*http.ServeMux), func(), error) {
	jwtKeyPEM := envPEM("JWT_SIGNING_KEY_PEM")
	rawEncKey := strings.TrimSpace(os.Getenv("TOKEN_ENCRYPTION_KEY_BASE64"))
	appleClientID := strings.TrimSpace(os.Getenv("APPLE_CLIENT_ID"))
	googleClientID := strings.TrimSpace(os.Getenv("GOOGLE_CLIENT_ID"))
	userMediaBucket := strings.TrimSpace(os.Getenv("USER_MEDIA_BUCKET"))
	signingSA := strings.TrimSpace(os.Getenv("GCS_SIGNING_SERVICE_ACCOUNT"))
	catalogCoversBucket := strings.TrimSpace(os.Getenv("CATALOG_COVERS_BUCKET"))
	isbndbAPIKey := strings.TrimSpace(os.Getenv("ISBNDB_API_KEY"))
	gcpProject := strings.TrimSpace(os.Getenv("GOOGLE_CLOUD_PROJECT"))
	gcpLocation := strings.TrimSpace(os.Getenv("GOOGLE_CLOUD_LOCATION"))
	geminiSkillModel := strings.TrimSpace(os.Getenv("GEMINI_SKILL_MODEL"))
	geminiAIModel := strings.TrimSpace(os.Getenv("GEMINI_AI_MODEL"))
	cloudTasksLocation := strings.TrimSpace(os.Getenv("CLOUD_TASKS_LOCATION"))
	cloudTasksQueue := strings.TrimSpace(os.Getenv("CLOUD_TASKS_QUEUE"))
	cloudTasksTargetURL := strings.TrimSpace(os.Getenv("CLOUD_TASKS_TARGET_URL"))
	cloudTasksInvokerEmail := strings.TrimSpace(os.Getenv("CLOUD_TASKS_INVOKER_EMAIL"))
	cloudTasksAudience := strings.TrimSpace(os.Getenv("CLOUD_TASKS_AUDIENCE"))

	if jwtKeyPEM == "" {
		if rawEncKey != "" || appleClientID != "" || googleClientID != "" || userMediaBucket != "" || catalogCoversBucket != "" || isbndbAPIKey != "" || cloudTasksTargetURL != "" || cloudTasksInvokerEmail != "" {
			return nil, nil, errors.New("JWT_SIGNING_KEY_PEM is required when auth, media, catalog, or task settings are configured")
		}
		return nil, nil, nil
	}
	if pool == nil {
		return nil, nil, errors.New("DATABASE_URL is required when JWT_SIGNING_KEY_PEM is configured")
	}

	signer, err := auth.NewTokenSigner(
		[]byte(jwtKeyPEM),
		cmp.Or(strings.TrimSpace(os.Getenv("JWT_ISSUER")), defaultJWTIssuer),
		cmp.Or(strings.TrimSpace(os.Getenv("JWT_AUDIENCE")), defaultJWTAudience),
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

	if rawEncKey != "" {
		encKey, err := base64.StdEncoding.DecodeString(rawEncKey)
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
	if appleClientID != "" {
		authCfg.AppleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultAppleIssuer, auth.DefaultAppleJWKSURL, appleClientID, nil)

		appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
			ClientID:      appleClientID,
			TeamID:        strings.TrimSpace(os.Getenv("APPLE_TEAM_ID")),
			KeyID:         strings.TrimSpace(os.Getenv("APPLE_KEY_ID")),
			PrivateKeyPEM: []byte(envPEM("APPLE_PRIVATE_KEY_PEM")),
		})
		if err != nil {
			return nil, nil, fmt.Errorf("configure apple client: %w", err)
		}
		if authCfg.TokenCipher == nil {
			return nil, nil, errors.New("TOKEN_ENCRYPTION_KEY_BASE64 is required when APPLE_CLIENT_ID is configured")
		}
		authCfg.AppleClient = appleClient
		meCfg.AppleRevoker = appleClient
	}

	if googleClientID != "" {
		authCfg.GoogleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultGoogleIssuer, auth.DefaultGoogleJWKSURL, googleClientID, nil)
	}

	var cleanups []func()
	closeAll := func() {
		for _, fn := range cleanups {
			fn()
		}
	}

	var mediaStore *media.GCSStore
	if userMediaBucket != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		openedMedia, err := media.NewGCSStore(openCtx, &media.GCSStoreConfig{
			Bucket:              userMediaBucket,
			ServiceAccountEmail: signingSA,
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
	if isbndbAPIKey != "" {
		provider, err := books.NewISBNdbProvider(&books.ISBNdbConfig{APIKey: isbndbAPIKey})
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("configure isbndb provider: %w", err)
		}
		bookCfg.Provider = provider
	}
	if catalogCoversBucket != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		catalogStore, err := media.NewCatalogStore(openCtx, &media.CatalogStoreConfig{
			Bucket: catalogCoversBucket,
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
	if gcpProject != "" {
		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		suggester, err := books.NewGeminiSkillSuggester(openCtx, &books.GeminiSkillConfig{
			Project:  gcpProject,
			Location: gcpLocation,
			Model:    geminiSkillModel,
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
	if cloudTasksTargetURL != "" || cloudTasksInvokerEmail != "" {
		if mediaStore == nil {
			closeAll()
			return nil, nil, errors.New("USER_MEDIA_BUCKET is required when Cloud Tasks settings are configured")
		}

		openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
		taskEnqueuer, err := tasks.NewCloudTasksEnqueuer(openCtx, &tasks.CloudTasksConfig{
			Project:      gcpProject,
			Location:     cloudTasksLocation,
			Queue:        cloudTasksQueue,
			TargetURL:    cloudTasksTargetURL,
			InvokerEmail: cloudTasksInvokerEmail,
			Audience:     cloudTasksAudience,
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
			Audience:      cmp.Or(cloudTasksAudience, strings.TrimRight(cloudTasksTargetURL, "/")),
			ExpectedEmail: cloudTasksInvokerEmail,
		})

		openCtx, cancel = context.WithTimeout(ctx, startupTimeout)
		transcriber, err := tasks.NewGeminiTranscriber(openCtx, &tasks.GeminiTranscribeConfig{
			Project:  gcpProject,
			Location: gcpLocation,
			Model:    geminiAIModel,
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

func envPEM(key string) string {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return ""
	}
	return strings.ReplaceAll(raw, `\n`, "\n")
}
