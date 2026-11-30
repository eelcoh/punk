package main

// The server: settings from the environment, Postgres, and HTTP on HOST:PORT.
//
// The app connects to DATABASE_URL and applies the migrations in migrations/ at the start.

import (
	"context"
	"log/slog"
	"net"
	"net/http"
	"os"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

func main() {
	settings, problems := ReadSettings(os.LookupEnv)
	if problems != nil {
		for _, problem := range problems {
			slog.Error("notes: " + problem)
		}
		os.Exit(1)
	}
	ctx := context.Background()
	url := getenv("DATABASE_URL", "postgres://localhost/notes")
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		slog.Error("notes: DATABASE_URL: " + err.Error())
		os.Exit(1)
	}
	applied, err := Migrate(ctx, pool)
	if err != nil {
		slog.Error("notes: migrations: " + err.Error())
		os.Exit(1)
	}
	for _, name := range applied {
		slog.Info("applied migration " + name)
	}

	app := &App{Settings: settings, Pool: pool, Now: time.Now}
	addr := net.JoinHostPort(getenv("HOST", "127.0.0.1"), getenv("PORT", "8080"))
	server := &http.Server{Addr: addr, Handler: app.Routes(), ReadHeaderTimeout: 10 * time.Second}
	slog.Info("listening on " + addr)
	if err := server.ListenAndServe(); err != nil {
		slog.Error("notes: " + err.Error())
		os.Exit(1)
	}
}

func getenv(name, fallback string) string {
	if value, ok := os.LookupEnv(name); ok {
		return value
	}
	return fallback
}
