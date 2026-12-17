package api

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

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
	name := strings.TrimSpace(req.DeviceName)
	if !validDeviceName(name) {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	s.pairMu.Lock()
	defer s.pairMu.Unlock()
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
	id, token, err := s.store.RedeemInvite(req.Code, name, now)
	if errors.Is(err, store.ErrInviteInvalid) {
		if err := s.store.RecordFailedPair(now); err != nil {
			log.Printf("record failed pair: %v", err)
			writeError(w, http.StatusInternalServerError, "internal")
			return
		}
		writeError(w, http.StatusForbidden, "invalid_invite")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]string{"deviceId": id, "token": token})
}

// validDeviceName accepts 1-64 characters with no control characters.
func validDeviceName(n string) bool {
	if c := utf8.RuneCountInString(n); c < 1 || c > 64 {
		return false
	}
	return strings.IndexFunc(n, unicode.IsControl) < 0
}
