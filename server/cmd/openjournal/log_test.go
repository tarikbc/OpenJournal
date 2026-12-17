package main

import (
	"bytes"
	"encoding/base64"
	"io"
	"net/http"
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

func TestRequestLogPathCannotForgeLines(t *testing.T) {
	var buf bytes.Buffer
	h := requestLog(&buf, http.NotFoundHandler())
	for _, p := range []string{"/x%0A2026-01-01T00:00:00Z%20GET%20/v1/health%20200%200", "/y%0D%0Az"} {
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", p, nil))
	}
	out := buf.String()
	if strings.Count(out, "\n") != 2 || strings.Contains(out, "\r") {
		t.Fatalf("forged lines: %q", out)
	}
	for _, l := range strings.Split(strings.TrimSpace(out), "\n") {
		if len(strings.Fields(l)) != 5 {
			t.Fatalf("line has wrong field count: %q", l)
		}
	}
}

func TestStatusWriterKeepsFlusher(t *testing.T) {
	rec := httptest.NewRecorder()
	var w http.ResponseWriter = &statusWriter{ResponseWriter: rec, status: 200}
	f, ok := w.(http.Flusher)
	if !ok {
		t.Fatal("statusWriter is not an http.Flusher")
	}
	f.Flush()
	if !rec.Flushed {
		t.Fatal("flush did not reach the recorder")
	}
	rf, ok := w.(io.ReaderFrom)
	if !ok {
		t.Fatal("statusWriter is not an io.ReaderFrom")
	}
	if n, err := rf.ReadFrom(strings.NewReader("abc")); n != 3 || err != nil || rec.Body.String() != "abc" {
		t.Fatalf("ReadFrom: %d %v %q", n, err, rec.Body)
	}
}
