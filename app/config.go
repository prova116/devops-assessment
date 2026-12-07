package main

import (
	"fmt"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"time"
)

// version is injected at build time with -ldflags "-X main.version=<semver>".
var version = "dev"

// Config holds all runtime configuration. Every field is read from the
// environment so the same image runs unchanged in every environment.
type Config struct {
	Port            int
	LogLevel        slog.Level
	Environment     string
	Version         string
	ShutdownTimeout time.Duration
	// AdminToken guards the /admin/simulate-error endpoint. It is a secret and
	// is injected from a Kubernetes Secret / SSM parameter, never committed.
	// When empty the endpoint is disabled.
	AdminToken string
}

func getenv(key, def string) string {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		return v
	}
	return def
}

// LoadConfig reads configuration from environment variables and validates it.
func LoadConfig() (Config, error) {
	cfg := Config{
		Environment: getenv("APP_ENV", "development"),
		Version:     getenv("APP_VERSION", version),
		AdminToken:  os.Getenv("ADMIN_TOKEN"),
	}

	port, err := strconv.Atoi(getenv("PORT", "8080"))
	if err != nil || port < 1 || port > 65535 {
		return cfg, fmt.Errorf("invalid PORT %q", os.Getenv("PORT"))
	}
	cfg.Port = port

	if err := cfg.LogLevel.UnmarshalText([]byte(strings.ToUpper(getenv("LOG_LEVEL", "info")))); err != nil {
		return cfg, fmt.Errorf("invalid LOG_LEVEL %q: %w", os.Getenv("LOG_LEVEL"), err)
	}

	cfg.ShutdownTimeout, err = time.ParseDuration(getenv("SHUTDOWN_TIMEOUT", "15s"))
	if err != nil {
		return cfg, fmt.Errorf("invalid SHUTDOWN_TIMEOUT: %w", err)
	}
	return cfg, nil
}
