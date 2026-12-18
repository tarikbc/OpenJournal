package api_test

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/api"
)

// sameAnswer fails the test unless a and b have the same status, headers and body.
func sameAnswer(t *testing.T, what string, a, b *httptest.ResponseRecorder) {
	t.Helper()
	if a.Code != b.Code || a.Body.String() != b.Body.String() || !reflect.DeepEqual(a.Header(), b.Header()) {
		t.Fatalf("%s: %d %v %q, other %d %v %q", what, a.Code, a.Header(), a.Body, b.Code, b.Header(), b.Body)
	}
}

// TestProofOnlyOnHomeListener: the Host header is the client's, so someone who reaches the main (away) listener could
// ask for a proof under the home name and relay it to a fake home address. The main listener therefore never gives
// one: it answers a paired device exactly as it answers an unknown device, under any Host.
func TestProofOnlyOnHomeListener(t *testing.T) {
	main, st := newAPI(t)
	home := api.Home(main)
	id, token := pairDevice(t, st)
	valid := proofJSON(id, testNonce)
	unknown := proofJSON("0123456789abcdef0123456789abcdef", testNonce)

	rec := postProof(home, valid, "")
	var out struct {
		Proof string `json:"proof"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil || rec.Code != 200 {
		t.Fatalf("home: %d %s", rec.Code, rec.Body)
	}
	if out.Proof != expectedProof(token, testHost, testNonce, id) {
		t.Fatalf("home: proof %q", out.Proof)
	}

	want := postProof(main, unknown, "")
	if want.Code != 404 || strings.TrimSpace(want.Body.String()) != `{"error":"not_found"}` {
		t.Fatalf("main, unknown device: %d %s", want.Code, want.Body)
	}
	sameAnswer(t, "unknown device, main and home", want, postProof(home, unknown, ""))
	for _, host := range []string{testHost, "zima.example.com:8096", "127.0.0.1:8097", ""} {
		got := postProofTo(main, host, valid, "")
		sameAnswer(t, "main, paired device, Host "+host, got, want)
		if strings.Contains(got.Body.String(), out.Proof) || strings.Contains(got.Body.String(), "proof") {
			t.Fatalf("main, Host %s: proof leaked: %s", host, got.Body)
		}
	}
}

// TestProofOnMainListenerCountsFailures: a refused proof on the main listener is a failure like an unknown device,
// counted by the same limiter the home listener uses.
func TestProofOnMainListenerCountsFailures(t *testing.T) {
	main, st := newAPI(t)
	home := api.Home(main)
	id, _ := pairDevice(t, st)
	valid := proofJSON(id, testNonce)
	for i := 0; i < 30; i++ {
		if rec := postProof(main, valid, "198.51.100.7:4000"); rec.Code != 404 {
			t.Fatalf("main %d: %d %s", i, rec.Code, rec.Body)
		}
	}
	for name, h := range map[string]http.Handler{"main": main, "home": home} {
		rec := postProof(h, valid, "198.51.100.7:4001")
		if rec.Code != 429 || strings.TrimSpace(rec.Body.String()) != `{"error":"rate_limited"}` {
			t.Fatalf("%s after 30 failures: %d %s", name, rec.Code, rec.Body)
		}
	}
	// Other clients are not limited.
	if rec := postProof(home, valid, "198.51.100.8:4000"); rec.Code != 200 {
		t.Fatalf("other client at home: %d %s", rec.Code, rec.Body)
	}
}

// TestRoutesSameOnBothListeners: every route but the proof answers the same on both listeners, from one store.
func TestRoutesSameOnBothListeners(t *testing.T) {
	main, st := newAPI(t)
	home := api.Home(main)
	_, token := pairDevice(t, st)

	// An entry stored through one listener is in the changes of the other.
	if rec := do(home, "PUT", "/v1/entries/"+entryID, putBody(1, []byte("a")), token); rec.Code != 200 {
		t.Fatalf("put at home: %d %s", rec.Code, rec.Body)
	}
	cases := []struct{ method, path, body, token string }{
		{"GET", "/v1/health", "", ""},
		{"GET", "/v1/changes", "", token},
		{"GET", "/v1/changes", "", ""},
		{"GET", "/v1/changes", "", "wrong"},
		{"GET", "/v1/keyring", "", token},
		{"GET", "/v1/keyring", "", ""},
		{"GET", "/v1/attachments/" + entryID, "", token},
		{"GET", "/v1/proof", "", ""},
		{"GET", "/v1/nothing", "", token},
		{"DELETE", "/v1/changes", "", token},
		{"POST", "/v1/pair", `{"code":"WRONG000","deviceName":"x"}`, ""},
		{"POST", "/v1/pair", `not json`, ""},
	}
	for _, c := range cases {
		m := do(main, c.method, c.path, c.body, c.token)
		h := do(home, c.method, c.path, c.body, c.token)
		sameAnswer(t, c.method+" "+c.path+" token="+c.token, m, h)
	}
	if rec := do(main, "GET", "/v1/changes", "", token); !strings.Contains(rec.Body.String(), entryID) {
		t.Fatalf("changes on main: %s", rec.Body)
	}

	// Pairing works on both.
	for name, h := range map[string]http.Handler{"main": main, "home": home} {
		code, err := st.CreateInvite(time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if rec := do(h, "POST", "/v1/pair", `{"code":"`+code+`","deviceName":"iPhone"}`, ""); rec.Code != 201 {
			t.Fatalf("pair on %s: %d %s", name, rec.Code, rec.Body)
		}
	}
}
