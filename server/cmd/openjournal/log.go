package main

import (
	"fmt"
	"io"
	"net/http"
	"time"
)

// statusWriter records the status code the handler wrote.
type statusWriter struct {
	http.ResponseWriter
	status int
}

func (w *statusWriter) WriteHeader(code int) {
	w.status = code
	w.ResponseWriter.WriteHeader(code)
}

// Unwrap lets http.ResponseController reach the real writer.
func (w *statusWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

// requestLog logs one line per request: time, method, path (no query),
// status, duration in ms. It never logs headers, bodies, queries or tokens.
func requestLog(out io.Writer, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		sw := &statusWriter{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(sw, r)
		fmt.Fprintf(out, "%s %s %s %d %d\n", start.Format(time.RFC3339), r.Method, r.URL.Path,
			sw.status, time.Since(start).Milliseconds())
	})
}
