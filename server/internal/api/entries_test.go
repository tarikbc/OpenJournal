package api_test

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

const entryID = "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"

func putBody(rev int, blob []byte) string {
	return fmt.Sprintf(`{"revision":%d,"blob":%q}`, rev, base64.StdEncoding.EncodeToString(blob))
}

func TestEntriesHTTPConflictBody(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(1, []byte("a")), tok)
	if rec.Code != 200 || strings.TrimSpace(rec.Body.String()) != `{"revision":1,"seq":1}` {
		t.Fatalf("put: %d %s", rec.Code, rec.Body)
	}
	rec = do(h, "PUT", "/v1/entries/"+entryID, putBody(1, []byte("b")), tok)
	var conflict struct {
		Error           string `json:"error"`
		CurrentRevision int    `json:"currentRevision"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &conflict); err != nil || rec.Code != 409 ||
		conflict.Error != "conflict" || conflict.CurrentRevision != 1 {
		t.Fatalf("conflict: %d %s", rec.Code, rec.Body)
	}
	rec = do(h, "GET", "/v1/changes", "", tok)
	want := `{"changes":[{"id":"` + entryID + `","revision":1,"seq":1,"blob":"YQ=="}],"cursor":1,"more":false}`
	if rec.Code != 200 || strings.TrimSpace(rec.Body.String()) != want {
		t.Fatalf("changes: %d %s", rec.Code, rec.Body)
	}
	if rec := do(h, "GET", "/v1/changes", "", ""); rec.Code != 401 {
		t.Fatalf("unauth: %d", rec.Code)
	}
}

func TestEntryIDMustBeLowercaseUUID(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	for _, id := range []string{"abc", strings.ToUpper(entryID), "6f1c2c1e6a7b4c589a511f8f0a3b9d10", "..%2f..", entryID + "0"} {
		rec := do(h, "PUT", "/v1/entries/"+id, putBody(1, []byte("a")), tok)
		if rec.Code != 400 || !strings.Contains(rec.Body.String(), `"bad_request"`) {
			t.Fatalf("%s: %d %s", id, rec.Code, rec.Body)
		}
	}
}

func TestEntryRejectsBadBody(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	for _, body := range []string{`{"revision":0,"blob":"YQ=="}`, `{"revision":-1,"blob":"YQ=="}`, `{"revision":1,"blob":""}`, `{"revision":1}`, `nope`} {
		rec := do(h, "PUT", "/v1/entries/"+entryID, body, tok)
		if rec.Code != 400 || !strings.Contains(rec.Body.String(), `"bad_request"`) {
			t.Fatalf("%s: %d %s", body, rec.Code, rec.Body)
		}
	}
}

func TestEntryBlobTooLarge(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	if rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(1, make([]byte, 1<<20)), tok); rec.Code != 200 {
		t.Fatalf("1 MiB: %d %s", rec.Code, rec.Body)
	}
	rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(2, make([]byte, 1<<20+1)), tok)
	if rec.Code != 413 || !strings.Contains(rec.Body.String(), `"too_large"`) {
		t.Fatalf("too large: %d", rec.Code)
	}
}

func TestChangesLimitCapped(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	for i := 0; i < 1005; i++ {
		if _, err := st.PutEntry(fmt.Sprintf("00000000-0000-4000-8000-%012d", i), 1, []byte("x"), time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	rec := do(h, "GET", "/v1/changes?limit=5000", "", tok)
	var out struct {
		Changes []json.RawMessage `json:"changes"`
		More    bool              `json:"more"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil || rec.Code != 200 {
		t.Fatalf("%d %v", rec.Code, err)
	}
	if len(out.Changes) != 1000 || !out.More {
		t.Fatalf("got %d more=%v", len(out.Changes), out.More)
	}
}

func TestChangesBadParams(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	for _, q := range []string{"?limit=0", "?limit=-1", "?limit=x", "?since=-1", "?since=x"} {
		if rec := do(h, "GET", "/v1/changes"+q, "", tok); rec.Code != 400 {
			t.Fatalf("%s: %d", q, rec.Code)
		}
	}
}
