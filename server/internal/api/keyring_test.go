package api_test

import (
	"net/http"
	"strings"
	"testing"
	"time"
)

func pairedToken(t *testing.T, st interface {
	CreateInvite(time.Time) (string, error)
	RedeemInvite(string, string, time.Time) (string, string, error)
}) string {
	t.Helper()
	code, err := st.CreateInvite(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	_, token, err := st.RedeemInvite(code, "test", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return token
}

func TestKeyringHTTP(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	if rec := do(h, "GET", "/v1/keyring", "", tok); rec.Code != 404 || !strings.Contains(rec.Body.String(), `"not_found"`) {
		t.Fatalf("get empty: %d %s", rec.Code, rec.Body)
	}
	body := `{"keyVersion":1,"wrapped":"AQID"}`
	if rec := do(h, "PUT", "/v1/keyring", body, tok); rec.Code != 201 {
		t.Fatalf("put: %d %s", rec.Code, rec.Body)
	}
	rec := do(h, "GET", "/v1/keyring", "", tok)
	if rec.Code != 200 || strings.TrimSpace(rec.Body.String()) != body {
		t.Fatalf("get: %d %s", rec.Code, rec.Body)
	}
	rec = do(h, "PUT", "/v1/keyring", body, tok)
	if rec.Code != 409 || strings.TrimSpace(rec.Body.String()) != `{"error":"exists"}` {
		t.Fatalf("second put: %d %s", rec.Code, rec.Body)
	}
	if rec := do(h, "GET", "/v1/keyring", "", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("unauth: %d", rec.Code)
	}
}

func TestKeyringRejectsEmptyWrapped(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	for _, body := range []string{
		`{"keyVersion":1,"wrapped":""}`,
		`{"keyVersion":1}`,
		`{"keyVersion":0,"wrapped":"AQID"}`,
		`not json`,
	} {
		if rec := do(h, "PUT", "/v1/keyring", body, tok); rec.Code != 400 || !strings.Contains(rec.Body.String(), `"bad_request"`) {
			t.Fatalf("%s: %d %s", body, rec.Code, rec.Body)
		}
	}
}

func TestKeyringTooLarge(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	body := `{"keyVersion":1,"wrapped":"` + strings.Repeat("A", 3<<20) + `"}`
	if rec := do(h, "PUT", "/v1/keyring", body, tok); rec.Code != 413 || !strings.Contains(rec.Body.String(), `"too_large"`) {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
}
