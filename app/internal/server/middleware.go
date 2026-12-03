package server

import (
	"crypto/rand"
	"encoding/hex"
	"log/slog"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const requestIDHeader = "X-Request-ID"

// validRequestID limits what we accept from clients so the value is safe to
// log and echo back (no log injection, bounded length).
var validRequestID = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)

// statusRecorder captures the status code and body size written by handlers.
type statusRecorder struct {
	http.ResponseWriter
	status int
	bytes  int
}

func (r *statusRecorder) WriteHeader(code int) {
	if r.status == 0 {
		r.status = code
	}
	r.ResponseWriter.WriteHeader(code)
}

func (r *statusRecorder) Write(b []byte) (int, error) {
	if r.status == 0 {
		r.status = http.StatusOK
	}
	n, err := r.ResponseWriter.Write(b)
	r.bytes += n
	return n, err
}

// Unwrap lets http.ResponseController reach the underlying writer.
func (r *statusRecorder) Unwrap() http.ResponseWriter { return r.ResponseWriter }

// routeLabel turns a ServeMux pattern such as "GET /{$}" into "/". Requests
// that matched no pattern get a single shared label to keep cardinality fixed.
func routeLabel(pattern string) string {
	if pattern == "" {
		return "unmatched"
	}
	if i := strings.IndexByte(pattern, ' '); i >= 0 {
		pattern = pattern[i+1:]
	}
	if p := strings.TrimSuffix(pattern, "{$}"); p != "" {
		return p
	}
	return "/"
}

// quietRoutes are high-frequency, low-value requests (probes and scrapes).
// They are logged at DEBUG unless they fail, so INFO logs stay readable.
var quietRoutes = map[string]bool{"/health": true, "/metrics": true}

// instrument wraps the router with request-ID propagation, panic recovery,
// Prometheus RED metrics and one structured access-log line per request.
func (s *Server) instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		reqID := r.Header.Get(requestIDHeader)
		if !validRequestID.MatchString(reqID) {
			reqID = newRequestID()
		}
		w.Header().Set(requestIDHeader, reqID)

		rec := &statusRecorder{ResponseWriter: w}
		s.metrics.inFlight.Inc()
		defer func() {
			s.metrics.inFlight.Dec()
			if p := recover(); p != nil {
				if p == http.ErrAbortHandler { //nolint:errorlint // sentinel compared by identity, as net/http does
					panic(p) // deliberate abort: let net/http close the connection
				}
				// Never crash the process on a handler bug; surface it as a 500.
				if rec.status == 0 {
					http.Error(rec, http.StatusText(http.StatusInternalServerError), http.StatusInternalServerError)
				}
				s.logger.Error("panic recovered", "request_id", reqID, "panic", p)
				rec.status = http.StatusInternalServerError
			}
			if rec.status == 0 {
				rec.status = http.StatusOK
			}
			s.observe(r, rec, reqID, time.Since(start))
		}()

		next.ServeHTTP(rec, r)
	})
}

func (s *Server) observe(r *http.Request, rec *statusRecorder, reqID string, elapsed time.Duration) {
	// r.Pattern is set by ServeMux (Go 1.23+) on the same *Request after routing.
	route := routeLabel(r.Pattern)
	method := r.Method
	status := strconv.Itoa(rec.status)

	s.metrics.requests.WithLabelValues(method, route, status).Inc()
	s.metrics.duration.WithLabelValues(method, route).Observe(elapsed.Seconds())
	if rec.status >= 500 {
		s.metrics.errors.WithLabelValues(method, route).Inc()
	}

	level := slog.LevelInfo
	switch {
	case rec.status >= 500:
		level = slog.LevelError
	case rec.status >= 400:
		level = slog.LevelWarn
	case quietRoutes[route]:
		level = slog.LevelDebug
	}
	s.logger.LogAttrs(r.Context(), level, "request completed",
		slog.String("request_id", reqID),
		slog.String("method", method),
		slog.String("path", r.URL.Path),
		slog.String("route", route),
		slog.Int("status", rec.status),
		slog.Float64("duration_ms", float64(elapsed.Microseconds())/1000),
		slog.Int("bytes", rec.bytes),
		slog.String("remote_ip", clientIP(r)),
		slog.String("user_agent", r.UserAgent()),
	)
}

func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func newRequestID() string {
	b := make([]byte, 8)
	_, _ = rand.Read(b) // crypto/rand.Read never returns an error on supported platforms.
	return hex.EncodeToString(b)
}
