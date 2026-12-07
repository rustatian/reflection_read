package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/rustatian/reflection_read/backend/internal/ai"
	"github.com/rustatian/reflection_read/backend/internal/auth"
	"github.com/rustatian/reflection_read/backend/internal/billing"
	"github.com/rustatian/reflection_read/backend/internal/books"
	"github.com/rustatian/reflection_read/backend/internal/deltas"
	"github.com/rustatian/reflection_read/backend/internal/me"
	"github.com/rustatian/reflection_read/backend/internal/media"
	"github.com/rustatian/reflection_read/backend/internal/server"
	"github.com/rustatian/reflection_read/backend/internal/vault"
)

type apiApp struct {
	signer     *auth.TokenSigner
	authSvc    *auth.Service
	meSvc      *me.Service
	bookSvc    *books.Service
	syncSvc    *deltas.Service
	billingSvc *billing.Service
	vaultSvc   *vault.Service
	aiSvc      *ai.Service
	logger     *slog.Logger
	closers    []io.Closer
}

type appDeps struct {
	auth    auth.ServiceConfig
	me      me.ServiceConfig
	books   books.ServiceConfig
	sync    deltas.ServiceConfig
	billing billing.ServiceConfig
	vault   vault.ServiceConfig
	ai      ai.ServiceConfig
}

func newAppDeps(pool *pgxpool.Pool, logger *slog.Logger, limits apiLimits) *appDeps {
	return &appDeps{
		auth: auth.ServiceConfig{
			Pool:        pool,
			QuotaLimits: limits.quota,
			RefreshTTL:  auth.DefaultRefreshTTL,
			Logger:      logger,
		},
		me: me.ServiceConfig{
			Pool:        pool,
			QuotaLimits: limits.quota,
			Logger:      logger,
		},
		books: books.ServiceConfig{
			Pool:   pool,
			Logger: logger,
		},
		sync: deltas.ServiceConfig{
			Pool:        pool,
			QuotaLimits: limits.quota,
			Logger:      logger,
		},
		billing: billing.ServiceConfig{
			Pool:        pool,
			QuotaLimits: limits.quota,
			Logger:      logger,
		},
		vault: vault.ServiceConfig{
			Pool:   pool,
			Logger: logger,
		},
		ai: ai.ServiceConfig{
			Pool:                   pool,
			FreeVoiceMinutesLimit:  limits.quota.FreeVoiceMinutes,
			ProVoiceMinutesLimit:   limits.quota.ProVoiceMinutes,
			FreeReflectionsLimit:   limits.quota.FreeReflections,
			ProReflectionsLimit:    limits.quota.ProReflections,
			FreeInsightsLimit:      limits.quota.FreeInsights,
			ProInsightsLimit:       limits.quota.ProInsights,
			FreeNoteSummariesLimit: limits.quota.FreeNoteSummaries,
			ProNoteSummariesLimit:  limits.quota.ProNoteSummaries,
			FreeNoteQuestionsLimit: limits.quota.FreeNoteQuestions,
			ProNoteQuestionsLimit:  limits.quota.ProNoteQuestions,
			DailyAICostLimitMicros: limits.dailyAICostLimitMicros,
			Logger:                 logger,
		},
	}
}

func newAPIApp(ctx context.Context, cfg *apiConfig, pool *pgxpool.Pool, logger *slog.Logger) (*apiApp, error) {
	if err := cfg.validate(pool != nil); err != nil {
		return nil, err
	}
	if cfg.JWTKeyPEM == "" {
		return &apiApp{logger: logger}, nil
	}

	limits, err := cfg.parseLimits()
	if err != nil {
		return nil, err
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

	deps := newAppDeps(pool, logger, limits)
	if err := app.initAuth(cfg, deps); err != nil {
		return nil, err
	}
	if err := app.initMedia(ctx, cfg, deps); err != nil {
		return nil, err
	}
	if err := app.initBooks(cfg, deps); err != nil {
		return nil, err
	}
	if err := app.initAI(ctx, cfg, deps); err != nil {
		return nil, err
	}
	if err := app.initBilling(cfg, deps); err != nil {
		return nil, err
	}

	app.authSvc = auth.NewService(&deps.auth)
	app.meSvc = me.NewService(&deps.me)
	app.bookSvc = books.NewService(&deps.books)
	app.syncSvc = deltas.NewService(&deps.sync)
	app.billingSvc = billing.NewService(&deps.billing)
	app.vaultSvc = vault.NewService(&deps.vault)
	app.aiSvc = ai.NewService(&deps.ai)

	ok = true
	return app, nil
}

func (a *apiApp) Handler(pinger func(context.Context) error) http.Handler {
	if a.signer == nil {
		return server.NewHandler(pinger)
	}
	return server.NewHandler(pinger, func(mux *http.ServeMux) {
		auth.RegisterConnectRoutes(mux, a.authSvc, a.signer)
		me.RegisterConnectRoutes(mux, a.meSvc, a.signer)
		books.RegisterConnectRoutes(mux, a.bookSvc, a.signer)
		deltas.RegisterConnectRoutes(mux, a.syncSvc, a.signer)
		billing.RegisterConnectRoutes(mux, a.billingSvc, a.signer)
		vault.RegisterConnectRoutes(mux, a.vaultSvc, a.signer)
		ai.RegisterConnectRoutes(mux, a.aiSvc, a.signer, a.meSvc, a.logger)
		if a.billingSvc != nil && a.billingSvc.HasWebhookSecret() {
			billing.RegisterWebhookRoute(mux, a.billingSvc, a.logger)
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

func (a *apiApp) initAuth(cfg *apiConfig, deps *appDeps) error {
	signer, err := auth.NewTokenSigner(
		[]byte(cfg.JWTKeyPEM),
		cfg.JWTIssuer,
		cfg.JWTAudience,
		auth.DefaultAccessTTL,
		time.Now,
	)
	if err != nil {
		return fmt.Errorf("configure jwt signer: %w", err)
	}
	a.signer = signer
	deps.auth.TokenSigner = signer

	if cfg.TokenEncryptionKeyB64 != "" {
		encKey, err := base64.StdEncoding.DecodeString(cfg.TokenEncryptionKeyB64)
		if err != nil {
			return fmt.Errorf("decode TOKEN_ENCRYPTION_KEY_BASE64: %w", err)
		}
		cipher, err := auth.NewTokenCipher(encKey)
		if err != nil {
			return fmt.Errorf("configure token cipher: %w", err)
		}
		deps.auth.TokenCipher = cipher
		deps.me.TokenCipher = cipher
	}

	// Use context.Background so SIGTERM does not cancel in-flight JWKS refreshes during srv.Shutdown drain.
	if cfg.AppleClientID != "" {
		deps.auth.AppleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultAppleIssuer, auth.DefaultAppleJWKSURL, cfg.AppleClientID, nil)

		appleClient, err := auth.NewAppleClient(auth.AppleClientConfig{
			ClientID:      cfg.AppleClientID,
			TeamID:        cfg.AppleTeamID,
			KeyID:         cfg.AppleKeyID,
			PrivateKeyPEM: []byte(cfg.ApplePrivateKeyPEM),
		})
		if err != nil {
			return fmt.Errorf("configure apple client: %w", err)
		}
		deps.auth.AppleClient = appleClient
		deps.me.AppleRevoker = appleClient
	}

	if cfg.GoogleClientID != "" {
		deps.auth.GoogleVerifier = auth.NewRemoteOIDCVerifier(context.Background(), auth.DefaultGoogleIssuer, auth.DefaultGoogleJWKSURL, cfg.GoogleClientID, nil)
	}
	return nil
}

func (a *apiApp) initMedia(ctx context.Context, cfg *apiConfig, deps *appDeps) error {
	if cfg.UserMediaBucket == "" {
		return nil
	}

	openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
	mediaStore, err := media.NewGCSStore(openCtx, &media.GCSStoreConfig{
		Bucket:              cfg.UserMediaBucket,
		ServiceAccountEmail: cfg.SigningServiceAccount,
	})
	cancel()
	if err != nil {
		return fmt.Errorf("configure user media store: %w", err)
	}

	a.closers = append(a.closers, mediaStore)
	deps.me.Media = mediaStore
	deps.sync.Media = mediaStore
	return nil
}

func (a *apiApp) initBooks(cfg *apiConfig, deps *appDeps) error {
	if cfg.ISBNdbAPIKey != "" {
		provider, err := books.NewISBNdbProvider(&books.ISBNdbConfig{APIKey: cfg.ISBNdbAPIKey})
		if err != nil {
			return fmt.Errorf("configure isbndb provider: %w", err)
		}
		deps.books.Provider = provider
	}
	deps.books.CatalogCoversBucket = cfg.CatalogCoversBucket
	return nil
}

func (a *apiApp) initAI(ctx context.Context, cfg *apiConfig, deps *appDeps) error {
	if cfg.GCPProject == "" {
		return nil
	}

	openCtx, cancel := context.WithTimeout(ctx, startupTimeout)
	provider, err := ai.NewGeminiClient(openCtx, &ai.GeminiConfig{
		Project:    cfg.GCPProject,
		Location:   cfg.GCPLocation,
		AIModel:    cfg.GeminiAIModel,
		SkillModel: cfg.GeminiSkillModel,
	})
	cancel()
	if err != nil {
		return fmt.Errorf("configure stateless ai gemini client: %w", err)
	}
	deps.ai.Provider = provider
	return nil
}

func (a *apiApp) initBilling(cfg *apiConfig, deps *appDeps) error {
	deps.billing.EntitlementID = cfg.RevenueCatEntitlementID
	deps.billing.EntitlementLookupKey = cfg.RevenueCatEntitlementLookupKey
	deps.billing.WebhookSecret = cfg.RevenueCatWebhookSecret

	if cfg.RevenueCatAPIKey == "" {
		return nil
	}

	rcClient, err := billing.NewRevenueCatClient(&billing.RevenueCatConfig{
		APIKey:               cfg.RevenueCatAPIKey,
		ProjectID:            cfg.RevenueCatProjectID,
		EntitlementID:        cfg.RevenueCatEntitlementID,
		EntitlementLookupKey: cfg.RevenueCatEntitlementLookupKey,
	})
	if err != nil {
		return fmt.Errorf("configure revenuecat client: %w", err)
	}
	deps.billing.RevenueCat = rcClient
	deps.me.BillingDeleter = rcClient
	return nil
}
