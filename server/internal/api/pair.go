package api

import (
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

type pairRequest struct {
	Code       string `json:"code"`
	DeviceName string `json:"deviceName"`
}

func (s *server) pair(w http.ResponseWriter, r *http.Request) {
	var req pairRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	now := time.Now()
	locked, err := s.store.PairLocked(now)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	if locked {
		writeError(w, http.StatusTooManyRequests, "pairing_locked")
		return
	}
	name := strings.TrimSpace(req.DeviceName)
	if name == "" {
		name = "device"
	}
	id, token, err := s.store.RedeemInvite(req.Code, name, now)
	if errors.Is(err, store.ErrInviteInvalid) {
		_ = s.store.RecordFailedPair(now)
		writeError(w, http.StatusForbidden, "invalid_invite")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]string{"deviceId": id, "token": token})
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
