package api_test

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/api"
	"github.com/tarikbc/openjournal/server/internal/codes"
	"github.com/tarikbc/openjournal/server/internal/store"
)

const testNonce = "00112233445566778899aabbccddeeff"

// testHost is the Host the tests reach the server at.
const testHost = "journal.local:8097"

// newHomeAPI returns the home listener's handler, the only one that gives proofs.
func newHomeAPI(t *testing.T) (http.Handler, *store.Store) {
	t.Helper()
	h, st := newAPI(t)
	return api.Home(h), st
}

func postProof(h http.Handler, body, remote string) *httptest.ResponseRecorder {
	return postProofTo(h, testHost, body, remote)
}

func postProofTo(h http.Handler, host, body, remote string) *httptest.ResponseRecorder {
	req := httptest.NewRequest("POST", "/v1/proof", strings.NewReader(body))
	req.Host = host
	if remote != "" {
		req.RemoteAddr = remote
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func proofJSON(deviceID, nonce string) string {
	return fmt.Sprintf(`{"deviceId":%q,"nonce":%q}`, deviceID, nonce)
}

// expectedProof computes the proof as a device does: the HMAC key is the SHA-256 of the token it holds, and host is
// the address it asked.
func expectedProof(token, host, nonce, deviceID string) string {
	mac := hmac.New(sha256.New, codes.HashToken(token))
	mac.Write([]byte("openjournal-proof-v1|" + host + "|" + nonce + "|" + deviceID))
	return base64.StdEncoding.EncodeToString(mac.Sum(nil))
}

func pairDevice(t *testing.T, st *store.Store) (id, token string) {
	t.Helper()
	code, err := st.CreateInvite(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	id, token, err = st.RedeemInvite(code, "iPhone", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return id, token
}

func TestProofForPairedDevice(t *testing.T) {
	h, st := newHomeAPI(t)
	id, token := pairDevice(t, st)
	// No Authorization header: the device proves the server without sending its token.
	rec := postProof(h, proofJSON(id, testNonce), "")
	if rec.Code != 200 {
		t.Fatalf("status %d %s", rec.Code, rec.Body)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Fatalf("content-type %q", ct)
	}
	var out struct {
		Proof string `json:"proof"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	if out.Proof != expectedProof(token, testHost, testNonce, id) {
		t.Fatalf("proof %q", out.Proof)
	}
	// Another nonce gives another proof.
	other := postProof(h, proofJSON(id, strings.Repeat("ab", 16)), "")
	if other.Code != 200 || strings.Contains(other.Body.String(), out.Proof) {
		t.Fatalf("another nonce: %d %s", other.Code, other.Body)
	}
}

// TestProofVector is shared with the app's ProofVectorTests: both sides must compute the same proof.
func TestProofVector(t *testing.T) {
	got := expectedProof("token-1", "journal.local:8097", testNonce, "0123456789abcdef0123456789abcdef")
	if got != "VrwGcUGTOU7cB/Yq4VumtPP0KiHc1SWa2uxODRWqCQA=" {
		t.Fatalf("vector %q", got)
	}
}

// TestProofBindsTheHost: the proof names the host the server was reached at, so a proof made under another name
// (for example after a redirect) never verifies for the home address. A relay through the away address gets no proof
// at all (TestProofOnlyOnHomeListener).
func TestProofBindsTheHost(t *testing.T) {
	h, st := newHomeAPI(t)
	id, token := pairDevice(t, st)
	cases := []struct{ host, signed string }{
		{"Journal.LOCAL:8097", "journal.local:8097"},
		{"journal.local:80", "journal.local"},
		{"journal.local", "journal.local"},
		{"zima.example.com:8096", "zima.example.com:8096"},
		{"[FD00::1]:8097", "[fd00::1]:8097"},
	}
	for _, c := range cases {
		rec := postProofTo(h, c.host, proofJSON(id, testNonce), "")
		var out struct {
			Proof string `json:"proof"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil || rec.Code != 200 {
			t.Fatalf("%s: %d %s", c.host, rec.Code, rec.Body)
		}
		if out.Proof != expectedProof(token, c.signed, testNonce, id) {
			t.Fatalf("%s: proof not for %s", c.host, c.signed)
		}
		if c.signed != testHost && out.Proof == expectedProof(token, testHost, testNonce, id) {
			t.Fatalf("%s: proof also valid for the home host", c.host)
		}
	}
}

func TestProofRefusesUnknownRevokedAndMalformed(t *testing.T) {
	h, st := newHomeAPI(t)
	id, _ := pairDevice(t, st)
	bodies := []string{
		proofJSON("0123456789abcdef0123456789abcdef", testNonce), // unknown device
		proofJSON(id, strings.ToUpper(testNonce)),                // nonce not lowercase
		proofJSON(id, testNonce[:30]),                            // nonce too short
		proofJSON(id, testNonce+"00"),                            // nonce too long
		proofJSON(id, "zz112233445566778899aabbccddeeff"),        // nonce not hex
		proofJSON(strings.ToUpper(id), testNonce),                // device id not lowercase
		proofJSON("", testNonce),
		`{"deviceId":"` + id + `"}`,
		`not json`,
		``,
		`{"deviceId":"` + id + `","nonce":"` + testNonce + `","pad":"` + strings.Repeat("x", 5000) + `"}`,
	}
	for _, body := range bodies {
		rec := postProof(h, body, "")
		if rec.Code != 404 || strings.TrimSpace(rec.Body.String()) != `{"error":"not_found"}` {
			t.Fatalf("body %.60q: %d %s", body, rec.Code, rec.Body)
		}
	}
	if err := st.RevokeDevice(id, time.Now()); err != nil {
		t.Fatal(err)
	}
	if rec := postProof(h, proofJSON(id, testNonce), ""); rec.Code != 404 {
		t.Fatalf("revoked: %d", rec.Code)
	}
}

func TestProofRateLimitCountsFailures(t *testing.T) {
	h, st := newHomeAPI(t)
	id, _ := pairDevice(t, st)
	// Good proofs never use the budget: many devices behind one proxy address share it.
	for i := 0; i < 100; i++ {
		if rec := postProof(h, proofJSON(id, testNonce), "198.51.100.7:4000"); rec.Code != 200 {
			t.Fatalf("good proof %d: %d", i, rec.Code)
		}
	}
	unknown := proofJSON("0123456789abcdef0123456789abcdef", testNonce)
	for i := 0; i < 30; i++ {
		body := unknown
		if i%2 == 1 {
			body = `not json`
		}
		if rec := postProof(h, body, "198.51.100.7:4001"); rec.Code != 404 {
			t.Fatalf("failure %d: %d", i, rec.Code)
		}
	}
	// After 30 failures in the minute, even a good proof from that client is refused.
	rec := postProof(h, proofJSON(id, testNonce), "198.51.100.7:4002")
	if rec.Code != 429 || strings.TrimSpace(rec.Body.String()) != `{"error":"rate_limited"}` {
		t.Fatalf("after the limit: %d %s", rec.Code, rec.Body)
	}
	// Other clients are not limited; IPv6 clients are grouped by /64.
	if rec := postProof(h, proofJSON(id, testNonce), "198.51.100.8:4000"); rec.Code != 200 {
		t.Fatalf("other client: %d", rec.Code)
	}
	for i := 0; i < 30; i++ {
		postProof(h, unknown, fmt.Sprintf("[2001:db8:1:2::%x]:4000", i+1))
	}
	if rec := postProof(h, proofJSON(id, testNonce), "[2001:db8:1:2::ffff]:4000"); rec.Code != 429 {
		t.Fatalf("same /64: %d", rec.Code)
	}
	// The pairing lock does not apply to proofs.
	for i := 0; i < 10; i++ {
		do(h, "POST", "/v1/pair", `{"code":"WRONG000","deviceName":"x"}`, "")
	}
	if rec := postProof(h, proofJSON(id, testNonce), "198.51.100.9:4000"); rec.Code != 200 {
		t.Fatalf("after pairing lock: %d", rec.Code)
	}
}
