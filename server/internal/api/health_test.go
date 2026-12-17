package api_test

import (
	"net/http/httptest"
	"testing"

	"github.com/tarikbc/openjournal/server/internal/api"
)

func TestHealth(t *testing.T) {
	h := api.New(nil, "0.1.0")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("GET", "/v1/health", nil))
	if rec.Code != 200 {
		t.Fatalf("status %d", rec.Code)
	}
	if got := rec.Body.String(); got != `{"ok":true,"version":"0.1.0"}`+"\n" {
		t.Fatalf("body %q", got)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Fatalf("content-type %q", ct)
	}
}
