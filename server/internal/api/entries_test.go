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

func feedID(t *testing.T, st interface{ FeedID() (string, error) }) string {
	t.Helper()
	id, err := st.FeedID()
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func TestEntriesHTTPConflictBody(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	feed := feedID(t, st)
	rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(1, []byte("a")), tok)
	if rec.Code != 200 || strings.TrimSpace(rec.Body.String()) != `{"feedId":"`+feed+`","revision":1,"seq":1}` {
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
	want := `{"changes":[{"id":"` + entryID + `","revision":1,"seq":1,"blob":"YQ=="}],"cursor":1,"feedId":"` + feed + `","more":false}`
	if rec.Code != 200 || strings.TrimSpace(rec.Body.String()) != want {
		t.Fatalf("changes: %d %s", rec.Code, rec.Body)
	}
	if rec := do(h, "GET", "/v1/changes", "", ""); rec.Code != 401 {
		t.Fatalf("unauth: %d", rec.Code)
	}
}

func TestEntryRevisionMustGrow(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	// A new id may start above 1, and a later save may skip revisions.
	for _, rev := range []int{5, 8} {
		if rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(rev, []byte{byte(rev)}), tok); rec.Code != 200 {
			t.Fatalf("revision %d: %d %s", rev, rec.Code, rec.Body)
		}
	}
	for _, rev := range []int{3, 8} {
		rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(rev, []byte("other")), tok)
		if rec.Code != 409 || strings.TrimSpace(rec.Body.String()) != `{"currentRevision":8,"error":"conflict"}` {
			t.Fatalf("revision %d: %d %s", rev, rec.Code, rec.Body)
		}
	}
}

func TestEntryRetryIsIdempotent(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	want := `{"feedId":"` + feedID(t, st) + `","revision":1,"seq":1}`
	for i := 0; i < 2; i++ {
		rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(1, []byte("sealed")), tok)
		if rec.Code != 200 || strings.TrimSpace(rec.Body.String()) != want {
			t.Fatalf("put %d: %d %s", i, rec.Code, rec.Body)
		}
	}
	rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(1, []byte("sealed2")), tok)
	if rec.Code != 409 || strings.TrimSpace(rec.Body.String()) != `{"currentRevision":1,"error":"conflict"}` {
		t.Fatalf("other blob: %d %s", rec.Code, rec.Body)
	}
}

func TestFeedIDStableAcrossResponses(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	var put, changes struct {
		FeedID string `json:"feedId"`
	}
	rec := do(h, "PUT", "/v1/entries/"+entryID, putBody(1, []byte("a")), tok)
	if err := json.Unmarshal(rec.Body.Bytes(), &put); err != nil || rec.Code != 200 {
		t.Fatalf("put: %d %s", rec.Code, rec.Body)
	}
	rec = do(h, "GET", "/v1/changes?since=5", "", tok) // an empty page also carries the feed id
	if err := json.Unmarshal(rec.Body.Bytes(), &changes); err != nil || rec.Code != 200 {
		t.Fatalf("changes: %d %s", rec.Code, rec.Body)
	}
	if put.FeedID == "" || put.FeedID != changes.FeedID || put.FeedID != feedID(t, st) {
		t.Fatalf("feed ids: put %q changes %q store %q", put.FeedID, changes.FeedID, feedID(t, st))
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
	for _, q := range []string{"?limit=0", "?limit=-1", "?limit=x", "?limit=1.5", "?limit=99999999999999999999",
		"?since=-1", "?since=x", "?since=99999999999999999999"} {
		if rec := do(h, "GET", "/v1/changes"+q, "", tok); rec.Code != 400 {
			t.Fatalf("%s: %d", q, rec.Code)
		}
	}
}
