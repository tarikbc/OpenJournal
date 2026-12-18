package api

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"regexp"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

const (
	// proofContext starts every proof message, so a proof is never valid for another purpose.
	proofContext = "openjournal-proof-v1"
	// proofLimitPerMinute is how many proof requests one client IP may send in a minute.
	proofLimitPerMinute = 30
	// maxProofBody is the largest proof request body. A larger body is refused like a malformed one.
	maxProofBody = 1024
)

var hex32Re = regexp.MustCompile(`^[0-9a-f]{32}$`)

type proofRequest struct {
	DeviceID string `json:"deviceId"`
	Nonce    string `json:"nonce"`
}

// proof lets a paired device check that this server is its own server, without sending its token: the answer is an
// HMAC-SHA256 of the device's nonce, keyed with the token hash stored at pairing. The device computes the same key
// from the token it holds. Unknown, revoked and malformed requests all get the same 404, with no detail.
func (s *server) proof(w http.ResponseWriter, r *http.Request) {
	if !s.proofLimit.allow(clientIP(r), time.Now()) {
		writeError(w, http.StatusTooManyRequests, "rate_limited")
		return
	}
	var req proofRequest
	err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxProofBody)).Decode(&req)
	if err != nil || !hex32Re.MatchString(req.DeviceID) || !hex32Re.MatchString(req.Nonce) {
		writeError(w, http.StatusNotFound, "not_found")
		return
	}
	key, err := s.store.TokenHashForDevice(req.DeviceID)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "not_found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(proofContext + "|" + req.Nonce + "|" + req.DeviceID))
	writeJSON(w, http.StatusOK, map[string]string{"proof": base64.StdEncoding.EncodeToString(mac.Sum(nil))})
}

// clientIP is the address the request came from, without the port.
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}
