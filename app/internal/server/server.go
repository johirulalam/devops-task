// Package server implements the HTTP API, its instrumentation and its
// graceful-shutdown lifecycle.
package server

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"

	"github.com/johirulalam/devops-task/internal/config"
)

// BuildInfo describes the running binary; it is reported by / and /metrics.
type BuildInfo struct {
	Version     string
	Commit      string
	GoVersion   string
	Environment string
}

// Server is the HTTP service.
type Server struct {
	cfg      config.Config
	info     BuildInfo
	logger   *slog.Logger
	metrics  *metrics
	registry *prometheus.Registry
	started  time.Time
	draining atomic.Bool
	handler  http.Handler
}

// New wires routes, metrics and middleware. A private Prometheus registry is
// used (instead of the global one) so tests can create servers in parallel.
func New(cfg config.Config, info BuildInfo, logger *slog.Logger) *Server {
	reg := prometheus.NewRegistry()
	s := &Server{
		cfg:      cfg,
		info:     info,
		logger:   logger,
		registry: reg,
		metrics:  newMetrics(reg, info),
		started:  time.Now(),
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", s.handleRoot)
	mux.HandleFunc("GET /health", s.handleHealth)
	mux.Handle("GET /metrics", s.metricsAuth(promhttp.HandlerFor(reg, promhttp.HandlerOpts{
		Registry:          reg,
		EnableOpenMetrics: true,
	})))
	if cfg.EnableFaultInjection {
		mux.HandleFunc("GET /fault", s.handleFault)
	}
	s.handler = s.instrument(mux)
	return s
}

// Handler returns the fully instrumented root handler.
func (s *Server) Handler() http.Handler { return s.handler }

// Run serves on ln until ctx is cancelled, then shuts down gracefully:
// /health starts returning 503 so load balancers stop routing new traffic,
// in-flight requests get up to ShutdownTimeout to finish, then Run returns.
func (s *Server) Run(ctx context.Context, ln net.Listener) error {
	srv := &http.Server{
		Handler:           s.handler,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		ErrorLog:          slog.NewLogLogger(s.logger.Handler(), slog.LevelWarn),
	}

	errCh := make(chan error, 1)
	go func() { errCh <- srv.Serve(ln) }()
	s.logger.Info("server started", "addr", ln.Addr().String())

	select {
	case err := <-errCh:
		return err // listener failed before any shutdown was requested
	case <-ctx.Done():
	}

	s.draining.Store(true)
	s.logger.Info("shutdown signal received, draining connections",
		"timeout", s.cfg.ShutdownTimeout.String())

	shutdownCtx, cancel := context.WithTimeout(context.Background(), s.cfg.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		_ = srv.Close()
		return err
	}
	if err := <-errCh; err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	s.logger.Info("server stopped gracefully")
	return nil
}

type rootResponse struct {
	Message string `json:"message"`
	Status  string `json:"status"`
	Version string `json:"version"`
}

func (s *Server) handleRoot(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, rootResponse{
		Message: "Hello from DevOps Task!",
		Status:  "running",
		Version: s.info.Version,
	})
}

type healthResponse struct {
	Status        string  `json:"status"`
	Version       string  `json:"version"`
	UptimeSeconds float64 `json:"uptime_seconds"`
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	resp := healthResponse{
		Status:        "ok",
		Version:       s.info.Version,
		UptimeSeconds: time.Since(s.started).Round(time.Second).Seconds(),
	}
	code := http.StatusOK
	if s.draining.Load() {
		resp.Status = "draining"
		code = http.StatusServiceUnavailable
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, code, resp)
}

// metricsAuth enforces a bearer token on /metrics when METRICS_TOKEN is set.
func (s *Server) metricsAuth(next http.Handler) http.Handler {
	if s.cfg.MetricsToken == "" {
		return next
	}
	want := []byte("Bearer " + s.cfg.MetricsToken)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got := []byte(r.Header.Get("Authorization"))
		if subtle.ConstantTimeCompare(got, want) != 1 {
			w.Header().Set("WWW-Authenticate", `Bearer realm="metrics"`)
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
			return
		}
		next.ServeHTTP(w, r)
	})
}

// handleFault returns a configurable 5xx after an optional delay. It exists
// only to demo dashboards/alerts locally and is not routed unless enabled.
//
//	GET /fault?status=503&delay=300ms
func (s *Server) handleFault(w http.ResponseWriter, r *http.Request) {
	status := http.StatusInternalServerError
	if v, err := strconv.Atoi(r.URL.Query().Get("status")); err == nil && v >= 500 && v <= 599 {
		status = v
	}
	if d, err := time.ParseDuration(r.URL.Query().Get("delay")); err == nil && d > 0 {
		select {
		case <-time.After(min(d, 5*time.Second)):
		case <-r.Context().Done():
		}
	}
	writeJSON(w, status, map[string]string{"error": "injected fault"})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
