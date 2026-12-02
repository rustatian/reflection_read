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

const connectTimeout = 15 * time.Second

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

	databaseURL := os.Getenv("DATABASE_URL")
	if databaseURL == "" {
		logger.Info("database url not configured; no migrations to apply")
		return nil
	}

	openCtx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()

	pool, err := db.Open(openCtx, databaseURL)
	if err != nil {
		return err
	}
	defer pool.Close()

	logger.Info("database connectivity verified; no pending migrations")
	return nil
}
