// Command api runs the Reflection Read HTTP API server.
package main

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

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
	logger := newCloudLogger(os.Stdout)
	if err := run(logger); err != nil {
		logger.Error("server exited with error", slog.Any("error", err))
		os.Exit(1)
	}
}

// newCloudLogger emits structured JSON using Cloud Logging severity keys.
// Cloud Logging LogSeverity: https://docs.cloud.google.com/logging/docs/reference/v2/rest/v2/LogEntry#logseverity
func newCloudLogger(w io.Writer) *slog.Logger {
	return slog.New(slog.NewJSONHandler(w, &slog.HandlerOptions{
		ReplaceAttr: func(groups []string, a slog.Attr) slog.Attr {
			if len(groups) > 0 || a.Key != slog.LevelKey {
				return a
			}
			a.Key = "severity"
			if lvl, ok := a.Value.Any().(slog.Level); ok && lvl == slog.LevelWarn {
				a.Value = slog.StringValue("WARNING")
			}
			return a
		},
	}))
}

func run(logger *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	cfg, err := loadAPIConfig(os.Getenv)
	if err != nil {
		return err
	}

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
