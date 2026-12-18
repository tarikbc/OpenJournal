package api

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

const (
	// proofContext starts every proof message, so a proof is never valid for another purpose.
	proofContext = "openjournal-proof-v1"
	// proofFailuresPerMinute is how many failed proof requests one client may make in a minute.
	proofFailuresPerMinute = 30
	// maxProofBody is the largest proof request body. A larger body is refused like a malformed one.
	maxProofBody = 1024
)

var hex32Re = regexp.MustCompile(`^[0-9a-f]{32}$`)

type proofRequest struct {
	DeviceID string `json:"deviceId"`
	Nonce    string `json:"nonce"`
}

// proof lets a paired device check that this server is its own server, without sending its token: the answer is an
// HMAC-SHA256 of the host it was reached at and the device's nonce, keyed with the token hash stored at pairing. The
// device computes the same key from the token it holds, and checks the proof against the address it asked, so a
// proof made under another name never verifies. Unknown, revoked and malformed requests all get the same 404, with
// no detail, and count toward the client's failure limit; good proofs do not.
//
// Only the home listener gives proofs (see Home). The Host header is the client's, so on the main (away) listener
// anyone who reaches it could ask under the home name and relay the proof to a fake home address on a network they
// control, then receive the token the device sends "home". There every request gets the unknown device's answer.
func (s *server) proof(w http.ResponseWriter, r *http.Request) {
	client, now := clientKey(r), time.Now()
	if !s.proofLimit.allow(client, now) {
		writeError(w, http.StatusTooManyRequests, "rate_limited")
		return
	}
	refuse := func() {
		s.proofLimit.fail(client, now)
		writeError(w, http.StatusNotFound, "not_found")
	}
	var req proofRequest
	err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxProofBody)).Decode(&req)
	if err != nil || !hex32Re.MatchString(req.DeviceID) || !hex32Re.MatchString(req.Nonce) {
		refuse()
		return
	}
	// After the same body checks, so the main listener's answer is the unknown device's in every way. It never
	// looks the device up, so known and unknown devices take the same path there.
	if !onHomeListener(r) {
		refuse()
		return
	}
	key, err := s.store.TokenHashForDevice(req.DeviceID)
	if errors.Is(err, store.ErrNotFound) {
		refuse()
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(proofContext + "|" + proofHost(r) + "|" + req.Nonce + "|" + req.DeviceID))
	writeJSON(w, http.StatusOK, map[string]string{"proof": base64.StdEncoding.EncodeToString(mac.Sum(nil))})
}

// proofHost is the host the request reached, as in its Host header: lowercase, without the scheme's default port.
func proofHost(r *http.Request) string {
	host := strings.ToLower(r.Host)
	defaultPort := ":80"
	if r.TLS != nil {
		defaultPort = ":443"
	}
	return strings.TrimSuffix(host, defaultPort)
}
