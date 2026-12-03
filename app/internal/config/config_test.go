package config

import (
	"log/slog"
	"strings"
	"testing"
	"time"
)

func env(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

func TestLoadDefaults(t *testing.T) {
	cfg, err := Load(env(nil))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.Port != 8080 || cfg.LogLevel != slog.LevelInfo || cfg.Environment != "development" ||
		cfg.ShutdownTimeout != 15*time.Second || cfg.MetricsToken != "" || cfg.EnableFaultInjection {
		t.Fatalf("unexpected defaults: %+v", cfg)
	}
}

func TestLoadOverrides(t *testing.T) {
	cfg, err := Load(env(map[string]string{
		"PORT":                   "9090",
		"LOG_LEVEL":              "DEBUG",
		"APP_ENV":                "production",
		"SHUTDOWN_TIMEOUT":       "3s",
		"METRICS_TOKEN":          "s3cret",
		"ENABLE_FAULT_INJECTION": "true",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.Port != 9090 || cfg.LogLevel != slog.LevelDebug || cfg.Environment != "production" ||
		cfg.ShutdownTimeout != 3*time.Second || cfg.MetricsToken != "s3cret" || !cfg.EnableFaultInjection {
		t.Fatalf("overrides not applied: %+v", cfg)
	}
}

func TestLoadReportsAllErrors(t *testing.T) {
	_, err := Load(env(map[string]string{
		"PORT":                   "99999",
		"LOG_LEVEL":              "loud",
		"SHUTDOWN_TIMEOUT":       "-1s",
		"ENABLE_FAULT_INJECTION": "maybe",
	}))
	if err == nil {
		t.Fatal("expected an error")
	}
	for _, key := range []string{"PORT", "LOG_LEVEL", "SHUTDOWN_TIMEOUT", "ENABLE_FAULT_INJECTION"} {
		if !strings.Contains(err.Error(), key) {
			t.Errorf("error should mention %s, got: %v", key, err)
		}
	}
}
