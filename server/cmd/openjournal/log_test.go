package main

import (
	"bytes"
	"encoding/base64"
	"net/http/httptest"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/api"
	"github.com/tarikbc/openjournal/server/internal/store"
)

func TestRequestLogHasNoSecrets(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	var buf bytes.Buffer
	h := requestLog(&buf, api.New(st, "test"))

	code, _ := st.CreateInvite(time.Now())
	pair := httptest.NewRecorder()
	h.ServeHTTP(pair, httptest.NewRequest("POST", "/v1/pair?secret=q1",
		strings.NewReader(`{"code":"`+code+`","deviceName":"iPhone"}`)))
	if pair.Code != 201 {
		t.Fatalf("pair %d %s", pair.Code, pair.Body)
	}
	tok := regexp.MustCompile(`"token":"([^"]+)"`).FindStringSubmatch(pair.Body.String())[1]

	blob := base64.StdEncoding.EncodeToString([]byte("super secret diary text"))
	req := httptest.NewRequest("PUT", "/v1/entries/6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10?token="+tok,
		strings.NewReader(`{"revision":1,"blob":"`+blob+`"}`))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != 200 {
		t.Fatalf("put %d %s", rec.Code, rec.Body)
	}

	out := buf.String()
	for _, secret := range []string{tok, code, blob, "q1", "secret", "?", "Bearer", "iPhone"} {
		if strings.Contains(out, secret) {
			t.Fatalf("log leaks %q:\n%s", secret, out)
		}
	}
	line := regexp.MustCompile(`^\S+ (POST /v1/pair 201|PUT /v1/entries/[0-9a-f-]+ 200) \d+\n?$`)
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if len(lines) != 2 {
		t.Fatalf("want 2 lines:\n%s", out)
	}
	for _, l := range lines {
		if !line.MatchString(l) {
			t.Fatalf("bad line format: %q", l)
		}
		if _, err := time.Parse(time.RFC3339, strings.Fields(l)[0]); err != nil {
			t.Fatal(err)
		}
	}
}
