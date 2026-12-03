// Package config loads runtime configuration from environment variables
// (12-factor). Nothing is read from files or flags so the same image runs
// unchanged in docker compose, on EC2, and in Kubernetes.
package config

import (
	"errors"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"time"
)

// Config is the fully validated runtime configuration.
type Config struct {
	Port            int
	LogLevel        slog.Level
	Environment     string
	ShutdownTimeout time.Duration
	// MetricsToken, when non-empty, requires "Authorization: Bearer <token>"
	// on /metrics. Sensitive: sourced from a Secret, never from a ConfigMap.
	MetricsToken string
	// EnableFaultInjection exposes GET /fault for demoing alerts/dashboards.
	// Off by default; never enable it in production.
	EnableFaultInjection bool
}

// Defaults applied when a variable is unset or empty.
const (
	DefaultPort            = 8080
	DefaultLogLevel        = "info"
	DefaultEnvironment     = "development"
	DefaultShutdownTimeout = 15 * time.Second
)

// Load builds a Config from the supplied lookup function (os.Getenv in
// production, a map in tests). All errors are collected so a misconfigured
// deployment reports every problem at once instead of one per restart.
func Load(getenv func(string) string) (Config, error) {
	cfg := Config{
		Port:            DefaultPort,
		Environment:     DefaultEnvironment,
		ShutdownTimeout: DefaultShutdownTimeout,
	}
	var errs []error

	if v := strings.TrimSpace(getenv("PORT")); v != "" {
		p, err := strconv.Atoi(v)
		if err != nil || p < 1 || p > 65535 {
			errs = append(errs, fmt.Errorf("PORT: %q is not a valid TCP port", v))
		} else {
			cfg.Port = p
		}
	}

	level := strings.TrimSpace(getenv("LOG_LEVEL"))
	if level == "" {
		level = DefaultLogLevel
	}
	if err := cfg.LogLevel.UnmarshalText([]byte(level)); err != nil {
		errs = append(errs, fmt.Errorf("LOG_LEVEL: %q must be one of debug, info, warn, error", level))
	}

	if v := strings.TrimSpace(getenv("APP_ENV")); v != "" {
		cfg.Environment = v
	}

	if v := strings.TrimSpace(getenv("SHUTDOWN_TIMEOUT")); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			errs = append(errs, fmt.Errorf("SHUTDOWN_TIMEOUT: %q must be a positive duration such as 15s", v))
		} else {
			cfg.ShutdownTimeout = d
		}
	}

	cfg.MetricsToken = getenv("METRICS_TOKEN")

	if v := strings.TrimSpace(getenv("ENABLE_FAULT_INJECTION")); v != "" {
		b, err := strconv.ParseBool(v)
		if err != nil {
			errs = append(errs, fmt.Errorf("ENABLE_FAULT_INJECTION: %q is not a boolean", v))
		} else {
			cfg.EnableFaultInjection = b
		}
	}

	return cfg, errors.Join(errs...)
}
