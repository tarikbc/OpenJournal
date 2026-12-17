package api_test

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/api"
	"github.com/tarikbc/openjournal/server/internal/store"
)

func newAPI(t *testing.T) (http.Handler, *store.Store) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	return api.New(st, "test"), st
}

func do(h http.Handler, method, path, body, token string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestPairThenAuthorized(t *testing.T) {
	h, st := newAPI(t)
	code, _ := st.CreateInvite(time.Now())
	rec := do(h, "POST", "/v1/pair", `{"code":"`+code+`","deviceName":"iPhone"}`, "")
	if rec.Code != 201 {
		t.Fatalf("pair %d %s", rec.Code, rec.Body)
	}
	var out struct {
		DeviceID string `json:"deviceId"`
		Token    string `json:"token"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil || out.DeviceID == "" || out.Token == "" {
		t.Fatalf("body %s", rec.Body)
	}
	// A valid token passes auth: the keyring route answers 404 (none stored), not 401.
	if got := do(h, "GET", "/v1/keyring", "", out.Token); got.Code == 401 {
		t.Fatalf("valid token rejected")
	}
	if got := do(h, "GET", "/v1/keyring", "", "wrong"); got.Code != 401 {
		t.Fatalf("bad token: %d", got.Code)
	}
}

func TestUnauthorizedWithoutToken(t *testing.T) {
	h, _ := newAPI(t)
	rec := do(h, "GET", "/v1/keyring", "", "")
	if rec.Code != 401 || strings.TrimSpace(rec.Body.String()) != `{"error":"unauthorized"}` {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
	if rec := do(h, "GET", "/v1/health", "", ""); rec.Code != 200 {
		t.Fatalf("health %d", rec.Code)
	}
}

func TestPairLockedAfterTenFailures(t *testing.T) {
	h, st := newAPI(t)
	valid, _ := st.CreateInvite(time.Now())
	for i := 0; i < 10; i++ {
		if rec := do(h, "POST", "/v1/pair", `{"code":"WRONG000","deviceName":"x"}`, ""); rec.Code != 403 {
			t.Fatalf("attempt %d: %d", i, rec.Code)
		}
	}
	rec := do(h, "POST", "/v1/pair", `{"code":"`+valid+`","deviceName":"x"}`, "")
	if rec.Code != 429 || !strings.Contains(rec.Body.String(), "pairing_locked") {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
}

func TestPairRejectsBadDeviceNames(t *testing.T) {
	h, st := newAPI(t)
	for _, name := range []string{`a\nb`, `\u001b[31mred`, strings.Repeat("a", 65), "", "   "} {
		code, _ := st.CreateInvite(time.Now())
		rec := do(h, "POST", "/v1/pair", `{"code":"`+code+`","deviceName":"`+name+`"}`, "")
		if rec.Code != 400 {
			t.Fatalf("name %q: %d", name, rec.Code)
		}
	}
	code, _ := st.CreateInvite(time.Now())
	if rec := do(h, "POST", "/v1/pair", `{"code":"`+code+`","deviceName":"`+strings.Repeat("a", 64)+`"}`, ""); rec.Code != 201 {
		t.Fatalf("64 chars: %d", rec.Code)
	}
}

func TestConcurrentWrongGuessesLockAtTen(t *testing.T) {
	h, st := newAPI(t)
	var wg sync.WaitGroup
	var mu sync.Mutex
	counts := map[int]int{}
	for i := 0; i < 30; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			rec := do(h, "POST", "/v1/pair", `{"code":"WRONG000","deviceName":"x"}`, "")
			mu.Lock()
			counts[rec.Code]++
			mu.Unlock()
		}()
	}
	wg.Wait()
	if counts[403] != 10 || counts[429] != 20 {
		t.Fatalf("counts %v", counts)
	}
	if l, _ := st.PairLocked(time.Now()); !l {
		t.Fatal("not locked")
	}
}

func TestNewInviteRecoversFromLockout(t *testing.T) {
	h, st := newAPI(t)
	for i := 0; i < 10; i++ {
		do(h, "POST", "/v1/pair", `{"code":"WRONG000","deviceName":"x"}`, "")
	}
	code, _ := st.CreateInvite(time.Now())
	if rec := do(h, "POST", "/v1/pair", `{"code":"`+code+`","deviceName":"x"}`, ""); rec.Code != 201 {
		t.Fatalf("%d", rec.Code)
	}
}
