// Package api exposes the OpenJournal HTTP API.
package api

import (
	"context"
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

// New returns the HTTP handler for the OpenJournal API, as the main listener (OPENJOURNAL_LISTEN) serves it: every
// route, but POST /v1/proof never gives a proof there. Wrap it with Home for the home listener.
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

// homeListenerKey marks, in a request's context, a request that reached the home listener.
type homeListenerKey struct{}

// Home returns the handler for the home listener (OPENJOURNAL_HOME_LISTEN): h, the handler New returned for the main
// listener, with the same routes, where POST /v1/proof also gives proofs. Serve the same h on the main listener, so
// both listeners share one store, one proof failure limit and one pairing lock.
//
// Only this wrapper tells a request that it reached the home listener. The Host header, the other headers and the
// remote address are the client's, so they never decide it: someone who reaches the main (away) listener must not get
// a proof by naming the home address.
func Home(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), homeListenerKey{}, true)))
	})
}

// onHomeListener reports whether r reached the home listener (see Home).
func onHomeListener(r *http.Request) bool {
	home, _ := r.Context().Value(homeListenerKey{}).(bool)
	return home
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
