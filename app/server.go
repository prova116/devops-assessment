package main

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"log/slog"
	"net/http"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// Server wires configuration, logging, metrics and HTTP routes together.
type Server struct {
	cfg     Config
	log     *slog.Logger
	metrics *Metrics
	mux     *http.ServeMux
	// ready flips to false when SIGTERM is received so /health starts failing
	// and load balancers / kube-proxy stop sending new traffic before shutdown.
	ready atomic.Bool
}

// NewServer builds the HTTP server and registers routes.
func NewServer(cfg Config, logger *slog.Logger) *Server {
	s := &Server{cfg: cfg, log: logger, metrics: NewMetrics(cfg), mux: http.NewServeMux()}
	s.ready.Store(true)

	s.mux.HandleFunc("GET /{$}", s.handleRoot)
	s.mux.HandleFunc("GET /health", s.handleHealth)
	s.mux.Handle("GET /metrics", promhttp.HandlerFor(s.metrics.Registry, promhttp.HandlerOpts{}))
	s.mux.HandleFunc("POST /admin/simulate-error", s.handleSimulateError)
	return s
}

// Handler returns the root handler including the observability middleware.
func (s *Server) Handler() http.Handler { return s.instrument(s.mux) }

// SetReady marks the instance ready or draining.
func (s *Server) SetReady(v bool) { s.ready.Store(v) }

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func (s *Server) handleRoot(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{
		"message": "Hello from DevOps Task!",
		"status":  "running",
		"version": s.cfg.Version,
	})
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	if !s.ready.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok", "version": s.cfg.Version})
}

// handleSimulateError returns a 500 so the error-rate alert and the
// "investigate an error spike" walkthrough can be exercised. It is disabled
// unless ADMIN_TOKEN is set, and requires that token in X-Admin-Token.
func (s *Server) handleSimulateError(w http.ResponseWriter, r *http.Request) {
	if s.cfg.AdminToken == "" {
		http.NotFound(w, r)
		return
	}
	got := r.Header.Get("X-Admin-Token")
	if subtle.ConstantTimeCompare([]byte(got), []byte(s.cfg.AdminToken)) != 1 {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return
	}
	s.log.ErrorContext(r.Context(), "simulated failure requested", "reason", "admin/simulate-error")
	writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "simulated internal error"})
}

// statusRecorder captures the status code written by the wrapped handler.
type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func newRequestID() string {
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// instrument records Prometheus metrics and emits one structured log line per
// request.
func (s *Server) instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		s.metrics.InFlight.Inc()
		defer s.metrics.InFlight.Dec()

		// Use the matched route pattern as the metric label, not r.URL.Path,
		// to keep label cardinality bounded.
		route := "unmatched"
		if _, pattern := s.mux.Handler(r); pattern != "" {
			route = pattern
		}

		reqID := r.Header.Get("X-Request-ID")
		if reqID == "" {
			reqID = newRequestID()
		}
		w.Header().Set("X-Request-ID", reqID)

		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)

		elapsed := time.Since(start)
		code := strconv.Itoa(rec.status)
		s.metrics.Requests.WithLabelValues(r.Method, route, code).Inc()
		s.metrics.Latency.WithLabelValues(r.Method, route).Observe(elapsed.Seconds())
		if rec.status >= 500 {
			s.metrics.Errors.WithLabelValues(r.Method, route).Inc()
		}

		level := slog.LevelInfo
		switch {
		case rec.status >= 500:
			level = slog.LevelError
		case rec.status >= 400:
			level = slog.LevelWarn
		case r.URL.Path == "/health" || r.URL.Path == "/metrics":
			// Probes and scrapes fire every few seconds; keep them out of INFO.
			level = slog.LevelDebug
		}
		s.log.LogAttrs(r.Context(), level, "http request",
			slog.String("request_id", reqID),
			slog.String("method", r.Method),
			slog.String("path", r.URL.Path),
			slog.String("route", route),
			slog.Int("status", rec.status),
			slog.Float64("duration_ms", float64(elapsed.Microseconds())/1000),
			slog.String("remote_addr", r.RemoteAddr),
			slog.String("user_agent", r.UserAgent()),
		)
	})
}
