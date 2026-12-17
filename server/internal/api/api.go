// Package api exposes the OpenJournal HTTP API.
package api

import (
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

type server struct {
	pairMu  sync.Mutex // serializes pair attempts so the lockout cannot be raced
	store   *store.Store
	version string
}

// New returns the HTTP handler for the OpenJournal API.
func New(st *store.Store, version string) http.Handler {
	s := &server{store: st, version: version}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/health", s.health)
	mux.HandleFunc("POST /v1/pair", s.pair)
	mux.HandleFunc("GET /v1/keyring", s.getKeyring)
	mux.HandleFunc("PUT /v1/keyring", s.putKeyring)
	return s.auth(mux)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"error": code})
}

// auth requires a valid device token on every /v1/ path except health and pair.
func (s *server) auth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p := r.URL.Path
		open := (r.Method == http.MethodGet && p == "/v1/health") || (r.Method == http.MethodPost && p == "/v1/pair")
		if open || !strings.HasPrefix(p, "/v1/") {
			next.ServeHTTP(w, r)
			return
		}
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || token == "" {
			writeError(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		if _, err := s.store.DeviceForToken(token, time.Now()); err != nil {
			if errors.Is(err, store.ErrUnauthorized) {
				writeError(w, http.StatusUnauthorized, "unauthorized")
			} else {
				writeError(w, http.StatusInternalServerError, "internal")
			}
			return
		}
		next.ServeHTTP(w, r)
	})
}
