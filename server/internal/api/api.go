// Package api exposes the OpenJournal HTTP API.
package api

import (
	"encoding/json"
	"net/http"

	"github.com/tarikbc/openjournal/server/internal/store"
)

type server struct {
	store   *store.Store
	version string
}

// New returns the HTTP handler for the OpenJournal API.
func New(st *store.Store, version string) http.Handler {
	s := &server{store: st, version: version}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/health", s.health)
	mux.HandleFunc("POST /v1/pair", s.pair)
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
