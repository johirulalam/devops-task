// Command server runs the HTTP service.
//
// Usage:
//
//	server               start the HTTP server (configured via env vars)
//	server healthcheck   probe http://127.0.0.1:$PORT/health; exit 0 if healthy
//
// The healthcheck subcommand exists because the runtime image is distroless:
// there is no shell, curl or wget for a Docker HEALTHCHECK to call.
package main

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/johirulalam/devops-task/internal/buildinfo"
	"github.com/johirulalam/devops-task/internal/config"
	"github.com/johirulalam/devops-task/internal/server"
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		os.Exit(healthcheck(os.Getenv))
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	if err := run(ctx, os.Getenv, os.Stdout); err != nil {
		// The logger may not exist yet (bad config), so emit JSON by hand.
		slog.New(slog.NewJSONHandler(os.Stderr, nil)).Error("fatal", "error", err.Error())
		os.Exit(1)
	}
}

func run(ctx context.Context, getenv func(string) string, out io.Writer) error {
	cfg, err := config.Load(getenv)
	if err != nil {
		return fmt.Errorf("invalid configuration: %w", err)
	}

	info := server.BuildInfo{
		Version:     buildinfo.Version,
		Commit:      buildinfo.Commit,
		GoVersion:   buildinfo.GoVersion(),
		Environment: cfg.Environment,
	}
	logger := newLogger(out, cfg.LogLevel, info)

	var lc net.ListenConfig
	ln, err := lc.Listen(ctx, "tcp", ":"+strconv.Itoa(cfg.Port))
	if err != nil {
		return fmt.Errorf("listen on port %d: %w", cfg.Port, err)
	}
	logger.Info("starting",
		"port", cfg.Port,
		"log_level", levelName(cfg.LogLevel),
		"metrics_auth", cfg.MetricsToken != "",
		"fault_injection", cfg.EnableFaultInjection,
		"commit", info.Commit,
		"build_date", buildinfo.Date,
	)
	return server.New(cfg, info, logger).Run(ctx, ln)
}

// newLogger emits one JSON object per line to stdout. Static fields that are
// useful on every line (service, version, env) are attached once here.
func newLogger(out io.Writer, level slog.Level, info server.BuildInfo) *slog.Logger {
	h := slog.NewJSONHandler(out, &slog.HandlerOptions{
		Level: level,
		ReplaceAttr: func(_ []string, a slog.Attr) slog.Attr {
			// Use conventional lower-case level names ("info", not "INFO") so
			// Loki label values are consistent with the LOG_LEVEL env var.
			if a.Key == slog.LevelKey {
				if lvl, ok := a.Value.Any().(slog.Level); ok {
					return slog.String(slog.LevelKey, levelName(lvl))
				}
			}
			return a
		},
	})
	return slog.New(h).With(
		slog.String("service", "devops-task"),
		slog.String("version", info.Version),
		slog.String("env", info.Environment),
	)
}

func levelName(l slog.Level) string {
	switch {
	case l >= slog.LevelError:
		return "error"
	case l >= slog.LevelWarn:
		return "warn"
	case l >= slog.LevelInfo:
		return "info"
	default:
		return "debug"
	}
}

func healthcheck(getenv func(string) string) int {
	port := getenv("PORT")
	if port == "" {
		port = strconv.Itoa(config.DefaultPort)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://127.0.0.1:"+port+"/health", nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, "healthcheck failed:", err)
		return 1
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		fmt.Fprintln(os.Stderr, "healthcheck failed:", err)
		return 1
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		fmt.Fprintln(os.Stderr, "healthcheck failed: status", resp.StatusCode)
		return 1
	}
	return 0
}
