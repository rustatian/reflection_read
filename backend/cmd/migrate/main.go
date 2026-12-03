// Command migrate runs database migrations for Reflection Read.
package main

import (
	"context"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/rustatian/reflection_read/backend/internal/db"
)

const migrationTimeout = 2 * time.Minute

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(logger); err != nil {
		logger.Error("migration job failed", slog.Any("error", err))
		os.Exit(1)
	}
}

func run(logger *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	databaseURL, err := db.ResolveDatabaseURL(os.Getenv)
	if err != nil {
		return err
	}
	if databaseURL == "" {
		logger.Info("database url not configured; no migrations to apply")
		return nil
	}

	runCtx, cancel := context.WithTimeout(ctx, migrationTimeout)
	defer cancel()

	if err := db.Migrate(runCtx, databaseURL); err != nil {
		return err
	}

	logger.Info("database migrations applied")
	return nil
}
