package main

import (
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
)

// Metrics groups the application's Prometheus collectors. A dedicated registry
// (instead of the global default) keeps tests isolated and the output explicit.
type Metrics struct {
	Registry *prometheus.Registry
	Requests *prometheus.CounterVec
	Errors   *prometheus.CounterVec
	Latency  *prometheus.HistogramVec
	InFlight prometheus.Gauge
	Info     *prometheus.GaugeVec
}

// NewMetrics registers all collectors. Labels are deliberately bounded:
// "route" is the matched route pattern (never the raw URL), so a scanner hitting
// random paths cannot explode the time-series count.
func NewMetrics(cfg Config) *Metrics {
	reg := prometheus.NewRegistry()
	m := &Metrics{
		Registry: reg,
		Requests: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_requests_total",
			Help: "Total HTTP requests processed, by method, route and status code.",
		}, []string{"method", "route", "code"}),
		Errors: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_request_errors_total",
			Help: "Total HTTP requests that returned a 5xx status code.",
		}, []string{"method", "route"}),
		Latency: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name:    "http_request_duration_seconds",
			Help:    "HTTP request latency in seconds.",
			Buckets: []float64{.001, .0025, .005, .01, .025, .05, .1, .25, .5, 1, 2.5, 5},
		}, []string{"method", "route"}),
		InFlight: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "http_requests_in_flight",
			Help: "Number of HTTP requests currently being served.",
		}),
		Info: prometheus.NewGaugeVec(prometheus.GaugeOpts{
			Name: "app_build_info",
			Help: "Build and environment information (always 1).",
		}, []string{"version", "environment"}),
	}
	reg.MustRegister(
		m.Requests, m.Errors, m.Latency, m.InFlight, m.Info,
		collectors.NewGoCollector(),
		collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}),
	)
	m.Info.WithLabelValues(cfg.Version, cfg.Environment).Set(1)
	return m
}
