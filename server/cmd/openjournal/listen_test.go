package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/codes"
	"github.com/tarikbc/openjournal/server/internal/store"
)

// TestMain runs main itself when OPENJOURNAL_TEST_RUN_MAIN holds its arguments (see runMain).
func TestMain(m *testing.M) {
	if args, ok := os.LookupEnv("OPENJOURNAL_TEST_RUN_MAIN"); ok {
		os.Args = append([]string{"openjournal"}, strings.Fields(args)...)
		main()
		os.Exit(0)
	}
	os.Exit(m.Run())
}

// runMain runs main with args in a child process (this test binary), with env added to the environment, and returns
// its exit code and what it wrote to stderr.
func runMain(t *testing.T, env []string, args ...string) (int, string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0])
	cmd.Env = append(append(os.Environ(), "OPENJOURNAL_TEST_RUN_MAIN="+strings.Join(args, " ")), env...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	err := cmd.Run()
	var exit *exec.ExitError
	switch {
	case err == nil:
		return 0, stderr.String()
	case errors.As(err, &exit) && ctx.Err() == nil:
		return exit.ExitCode(), stderr.String()
	default:
		t.Fatalf("run main: %v\n%s", err, stderr.String())
		return 0, ""
	}
}

func TestListenAddrs(t *testing.T) {
	good := []struct{ listen, home, wantListen, wantHome string }{
		{"", "", ":8096", ""},
		{"127.0.0.1:9000", "", "127.0.0.1:9000", ""},
		{"", ":8097", ":8096", ":8097"},
		{"", "192.168.1.10:8097", ":8096", "192.168.1.10:8097"},
		{"", "[fd00::1]:8097", ":8096", "[fd00::1]:8097"},
		{"100.64.0.5:8096", "192.168.1.10:8096", "100.64.0.5:8096", "192.168.1.10:8096"},
	}
	for _, c := range good {
		t.Setenv("OPENJOURNAL_LISTEN", c.listen)
		t.Setenv("OPENJOURNAL_HOME_LISTEN", c.home)
		listen, home, err := listenAddrs()
		if err != nil || listen != c.wantListen || home != c.wantHome {
			t.Fatalf("%q %q: %q %q %v", c.listen, c.home, listen, home, err)
		}
	}
	t.Setenv("OPENJOURNAL_LISTEN", "")
	for _, home := range []string{"8097", "nonsense", "192.168.1.10", ":", ":0", ":65536", ":-1", ":http", " ", ":8096"} {
		t.Setenv("OPENJOURNAL_HOME_LISTEN", home)
		if _, _, err := listenAddrs(); err == nil || !strings.Contains(err.Error(), "OPENJOURNAL_HOME_LISTEN") {
			t.Fatalf("%q: %v", home, err)
		}
	}
}

// TestServeFailsOnBadHomeListen: a bad OPENJOURNAL_HOME_LISTEN stops the start with a message that names it, before
// the database is opened.
func TestServeFailsOnBadHomeListen(t *testing.T) {
	data := filepath.Join(t.TempDir(), "data")
	code, stderr := runMain(t, []string{
		"OPENJOURNAL_DATA=" + data, "OPENJOURNAL_LISTEN=127.0.0.1:0", "OPENJOURNAL_HOME_LISTEN=8097",
	}, "serve")
	if code == 0 || !strings.Contains(stderr, `OPENJOURNAL_HOME_LISTEN must be [host]:port`) ||
		!strings.Contains(stderr, `"8097"`) {
		t.Fatalf("exit %d: %s", code, stderr)
	}
	if _, err := os.Stat(data); !os.IsNotExist(err) {
		t.Fatalf("data directory made: %v", err)
	}
}

// TestServeFailsWhenAnAddressIsBusy: when either listener cannot bind, the process stops with a message that names
// its variable.
func TestServeFailsWhenAnAddressIsBusy(t *testing.T) {
	busy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	for _, c := range []struct{ listen, home, env string }{
		{"127.0.0.1:0", busy.Addr().String(), "OPENJOURNAL_HOME_LISTEN"},
		{busy.Addr().String(), "127.0.0.1:1", "OPENJOURNAL_LISTEN"},
	} {
		code, stderr := runMain(t, []string{
			"OPENJOURNAL_DATA=" + t.TempDir(), "OPENJOURNAL_LISTEN=" + c.listen, "OPENJOURNAL_HOME_LISTEN=" + c.home,
		}, "serve")
		if code == 0 || !strings.Contains(stderr, c.env+": listen tcp "+busy.Addr().String()) {
			t.Fatalf("%s busy: exit %d: %s", c.env, code, stderr)
		}
	}
}

func openTestStore(t *testing.T) *store.Store {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	return st
}

// startListeners binds and serves ls, and returns the base URL of each.
func startListeners(t *testing.T, ls []listener) []string {
	t.Helper()
	nls, err := bind(ls)
	if err != nil {
		t.Fatal(err)
	}
	var urls []string
	for i, l := range ls {
		go l.srv.Serve(nls[i])
		t.Cleanup(func() { l.srv.Close() })
		urls = append(urls, "http://"+nls[i].Addr().String())
	}
	return urls
}

// askProof posts a proof request to base, sent with the Host header host (the address of base when empty).
func askProof(t *testing.T, base, host, deviceID, nonce string) (int, string) {
	t.Helper()
	req, err := http.NewRequest("POST", base+"/v1/proof",
		strings.NewReader(`{"deviceId":"`+deviceID+`","nonce":"`+nonce+`"}`))
	if err != nil {
		t.Fatal(err)
	}
	if host != "" {
		req.Host = host
	}
	return send(t, req)
}

func get(t *testing.T, url string) (int, string) {
	t.Helper()
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		t.Fatal(err)
	}
	return send(t, req)
}

func send(t *testing.T, req *http.Request) (int, string) {
	t.Helper()
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	body, err := io.ReadAll(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	return res.StatusCode, strings.TrimSpace(string(body))
}

func pairForTest(t *testing.T, st *store.Store) (id, token string) {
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

const testNonce = "00112233445566778899aabbccddeeff"

// TestHomeListenerGivesProofs runs both listeners over TCP: only the home one gives proofs, the main one answers a
// paired device as an unknown one even when asked under the home address, and other routes answer the same on both.
func TestHomeListenerGivesProofs(t *testing.T) {
	st := openTestStore(t)
	ls := newListeners(st, "127.0.0.1:0", "127.0.0.1:0", io.Discard)
	if len(ls) != 2 || ls[0].env != "OPENJOURNAL_LISTEN" || ls[1].env != "OPENJOURNAL_HOME_LISTEN" {
		t.Fatalf("listeners %+v", ls)
	}
	for _, l := range ls {
		if l.srv.ReadHeaderTimeout != 10*time.Second || l.srv.IdleTimeout != 120*time.Second ||
			l.srv.ReadTimeout != 0 || l.srv.WriteTimeout != 0 {
			t.Fatalf("%s timeouts: %+v", l.env, l.srv)
		}
	}
	urls := startListeners(t, ls)
	mainURL, homeURL := urls[0], urls[1]
	homeHost := strings.TrimPrefix(homeURL, "http://")
	id, token := pairForTest(t, st)

	status, body := askProof(t, homeURL, "", id, testNonce)
	var out struct {
		Proof string `json:"proof"`
	}
	if err := json.Unmarshal([]byte(body), &out); status != 200 || err != nil {
		t.Fatalf("home: %d %s", status, body)
	}
	mac := hmac.New(sha256.New, codes.HashToken(token))
	mac.Write([]byte("openjournal-proof-v1|" + homeHost + "|" + testNonce + "|" + id))
	if out.Proof != base64.StdEncoding.EncodeToString(mac.Sum(nil)) {
		t.Fatalf("home: proof does not verify for %s", homeHost)
	}

	for _, host := range []string{"", homeHost} {
		status, body := askProof(t, mainURL, host, id, testNonce)
		if status != 404 || body != `{"error":"not_found"}` {
			t.Fatalf("main, Host %q: %d %s", host, status, body)
		}
	}

	for _, path := range []string{"/v1/health", "/v1/changes"} {
		ms, mb := get(t, mainURL+path)
		hs, hb := get(t, homeURL+path)
		if ms != hs || mb != hb {
			t.Fatalf("%s: main %d %s, home %d %s", path, ms, mb, hs, hb)
		}
	}

	// Both listeners share one failure limit: the main listener's refusals use up this client's budget at home too.
	for i := 2; i < 30; i++ {
		askProof(t, mainURL, "", id, testNonce)
	}
	if status, body := askProof(t, homeURL, "", id, testNonce); status != 429 || body != `{"error":"rate_limited"}` {
		t.Fatalf("home after 30 failures on main: %d %s", status, body)
	}
}

// TestNoHomeListenerNoProofs: without OPENJOURNAL_HOME_LISTEN there is one listener, and it gives no proofs.
func TestNoHomeListenerNoProofs(t *testing.T) {
	st := openTestStore(t)
	ls := newListeners(st, "127.0.0.1:0", "", io.Discard)
	if len(ls) != 1 || ls[0].env != "OPENJOURNAL_LISTEN" {
		t.Fatalf("listeners %+v", ls)
	}
	urls := startListeners(t, ls)
	id, _ := pairForTest(t, st)
	if status, body := askProof(t, urls[0], "", id, testNonce); status != 404 || body != `{"error":"not_found"}` {
		t.Fatalf("proof: %d %s", status, body)
	}
	if status, _ := get(t, urls[0]+"/v1/health"); status != 200 {
		t.Fatalf("health: %d", status)
	}
}
