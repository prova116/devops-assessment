package main

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func testServer(t *testing.T, cfg Config) (*Server, *bytes.Buffer) {
	t.Helper()
	if cfg.Version == "" {
		cfg.Version = "1.2.3-test"
	}
	if cfg.Environment == "" {
		cfg.Environment = "test"
	}
	buf := &bytes.Buffer{}
	logger := slog.New(slog.NewJSONHandler(buf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	return NewServer(cfg, logger), buf
}

func do(t *testing.T, h http.Handler, method, path string, hdr map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, nil)
	for k, v := range hdr {
		req.Header.Set(k, v)
	}
	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, req)
	return rr
}

func TestRoot(t *testing.T) {
	s, _ := testServer(t, Config{})
	rr := do(t, s.Handler(), http.MethodGet, "/", nil)

	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rr.Code)
	}
	if ct := rr.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("Content-Type = %q", ct)
	}
	var body map[string]string
	if err := json.Unmarshal(rr.Body.Bytes(), &body); err != nil {
		t.Fatalf("invalid JSON: %v", err)
	}
	want := map[string]string{"message": "Hello from DevOps Task!", "status": "running", "version": "1.2.3-test"}
	for k, v := range want {
		if body[k] != v {
			t.Errorf("body[%q] = %q, want %q", k, body[k], v)
		}
	}
}

func TestUnknownRouteIs404(t *testing.T) {
	s, _ := testServer(t, Config{})
	if rr := do(t, s.Handler(), http.MethodGet, "/does-not-exist", nil); rr.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", rr.Code)
	}
}

func TestHealth(t *testing.T) {
	s, _ := testServer(t, Config{})
	h := s.Handler()

	if rr := do(t, h, http.MethodGet, "/health", nil); rr.Code != http.StatusOK {
		t.Fatalf("healthy status = %d, want 200", rr.Code)
	}

	s.SetReady(false)
	rr := do(t, h, http.MethodGet, "/health", nil)
	if rr.Code != http.StatusServiceUnavailable {
		t.Fatalf("draining status = %d, want 503", rr.Code)
	}
	if !strings.Contains(rr.Body.String(), "draining") {
		t.Errorf("body = %q, want draining", rr.Body.String())
	}
}

func TestMetricsExposesRequestCountErrorsAndHistogram(t *testing.T) {
	s, _ := testServer(t, Config{AdminToken: "s3cret"})
	h := s.Handler()

	do(t, h, http.MethodGet, "/", nil)
	do(t, h, http.MethodGet, "/random/path/123", nil)
	do(t, h, http.MethodPost, "/admin/simulate-error", map[string]string{"X-Admin-Token": "s3cret"})

	rr := do(t, h, http.MethodGet, "/metrics", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rr.Code)
	}
	body, _ := io.ReadAll(rr.Body)
	out := string(body)

	for _, want := range []string{
		`http_requests_total{code="200",method="GET",route="GET /{$}"} 1`,
		`http_requests_total{code="404",method="GET",route="unmatched"} 1`,
		`http_request_errors_total{method="POST",route="POST /admin/simulate-error"} 1`,
		`http_request_duration_seconds_bucket{method="GET",route="GET /{$}",le="+Inf"} 1`,
		`app_build_info{environment="test",version="1.2.3-test"} 1`,
	} {
		if !strings.Contains(out, want) {
			t.Errorf("metrics output missing %q", want)
		}
	}
	if strings.Contains(out, "/random/path/123") {
		t.Error("raw request path leaked into metric labels (cardinality risk)")
	}
}

func TestSimulateError(t *testing.T) {
	t.Run("disabled without token", func(t *testing.T) {
		s, _ := testServer(t, Config{})
		if rr := do(t, s.Handler(), http.MethodPost, "/admin/simulate-error", nil); rr.Code != http.StatusNotFound {
			t.Fatalf("status = %d, want 404", rr.Code)
		}
	})
	t.Run("wrong token", func(t *testing.T) {
		s, _ := testServer(t, Config{AdminToken: "s3cret"})
		rr := do(t, s.Handler(), http.MethodPost, "/admin/simulate-error", map[string]string{"X-Admin-Token": "nope"})
		if rr.Code != http.StatusUnauthorized {
			t.Fatalf("status = %d, want 401", rr.Code)
		}
	})
	t.Run("valid token", func(t *testing.T) {
		s, _ := testServer(t, Config{AdminToken: "s3cret"})
		rr := do(t, s.Handler(), http.MethodPost, "/admin/simulate-error", map[string]string{"X-Admin-Token": "s3cret"})
		if rr.Code != http.StatusInternalServerError {
			t.Fatalf("status = %d, want 500", rr.Code)
		}
	})
}

func TestStructuredLogs(t *testing.T) {
	s, buf := testServer(t, Config{})
	do(t, s.Handler(), http.MethodGet, "/", map[string]string{"X-Request-ID": "abc123"})

	var entry map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(buf.Bytes()), &entry); err != nil {
		t.Fatalf("log line is not JSON: %v (%q)", err, buf.String())
	}
	for k, want := range map[string]any{"level": "INFO", "path": "/", "status": float64(200), "request_id": "abc123"} {
		if entry[k] != want {
			t.Errorf("log[%q] = %v, want %v", k, entry[k], want)
		}
	}
}

func TestLoadConfig(t *testing.T) {
	t.Setenv("PORT", "9090")
	t.Setenv("LOG_LEVEL", "debug")
	t.Setenv("APP_ENV", "staging")
	cfg, err := LoadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Port != 9090 || cfg.LogLevel != slog.LevelDebug || cfg.Environment != "staging" {
		t.Errorf("unexpected config: %+v", cfg)
	}
}

func TestLoadConfigDefaults(t *testing.T) {
	for _, k := range []string{"PORT", "LOG_LEVEL", "APP_ENV", "SHUTDOWN_TIMEOUT"} {
		t.Setenv(k, "")
	}
	cfg, err := LoadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Port != 8080 || cfg.LogLevel != slog.LevelInfo || cfg.Environment != "development" {
		t.Errorf("unexpected defaults: %+v", cfg)
	}
}

func TestLoadConfigInvalid(t *testing.T) {
	cases := map[string][2]string{
		"bad port":      {"PORT", "abc"},
		"port range":    {"PORT", "70000"},
		"bad log level": {"LOG_LEVEL", "verbose"},
		"bad timeout":   {"SHUTDOWN_TIMEOUT", "soon"},
	}
	for name, kv := range cases {
		t.Run(name, func(t *testing.T) {
			t.Setenv(kv[0], kv[1])
			if _, err := LoadConfig(); err == nil {
				t.Fatalf("expected error for %s=%s", kv[0], kv[1])
			}
		})
	}
}
