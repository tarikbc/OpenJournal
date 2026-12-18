// Package api exposes the OpenJournal HTTP API.
package api

import (
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

// maxJSONBody is the largest JSON request body the API accepts.
const maxJSONBody = 2 << 20

var uuidRe = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// validID reports whether id is a lowercase canonical UUID.
func validID(id string) bool { return uuidRe.MatchString(id) }

type server struct {
	pairMu     sync.Mutex // serializes pair attempts so the lockout cannot be raced
	store      *store.Store
	version    string
	proofLimit *rateLimiter
}

// New returns the HTTP handler for the OpenJournal API.
func New(st *store.Store, version string) http.Handler {
	s := &server{store: st, version: version, proofLimit: newRateLimiter(proofFailuresPerMinute, time.Minute, maxTrackedClients)}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/health", s.health)
	mux.HandleFunc("POST /v1/pair", s.pair)
	mux.HandleFunc("POST /v1/proof", s.proof)
	mux.HandleFunc("GET /v1/keyring", s.getKeyring)
	mux.HandleFunc("PUT /v1/keyring", s.putKeyring)
	mux.HandleFunc("PUT /v1/entries/{id}", s.putEntry)
	mux.HandleFunc("GET /v1/changes", s.getChanges)
	mux.HandleFunc("PUT /v1/attachments/{id}", s.putAttachment)
	mux.HandleFunc("GET /v1/attachments/{id}", s.getAttachment)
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

// decodeJSON reads the request body into v, limited to maxJSONBody. On failure it
// writes 413 too_large or 400 bad_request and returns false.
func decodeJSON(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxJSONBody)).Decode(v); err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			writeError(w, http.StatusRequestEntityTooLarge, "too_large")
		} else {
			writeError(w, http.StatusBadRequest, "bad_request")
		}
		return false
	}
	return true
}

// auth requires a valid device token on every /v1/ path except health, pair and proof.
func (s *server) auth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p := r.URL.Path
		open := (r.Method == http.MethodGet && p == "/v1/health") ||
			(r.Method == http.MethodPost && (p == "/v1/pair" || p == "/v1/proof"))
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
