package api_test

import (
	"bytes"
	"crypto/rand"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	"github.com/tarikbc/openjournal/server/internal/api"
	"github.com/tarikbc/openjournal/server/internal/store"
)

const attachmentID = "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"

func putAttachmentReq(path string, body io.Reader, token string) *http.Request {
	req := httptest.NewRequest("PUT", path, body)
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/octet-stream")
	return req
}

func TestAttachmentRoundTrip(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	data := make([]byte, 3<<20)
	rand.Read(data)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, putAttachmentReq("/v1/attachments/"+attachmentID, bytes.NewReader(data), tok))
	if rec.Code != 201 {
		t.Fatalf("put: %d %s", rec.Code, rec.Body)
	}
	rec = do(h, "GET", "/v1/attachments/"+attachmentID, "", tok)
	if rec.Code != 200 || !bytes.Equal(rec.Body.Bytes(), data) {
		t.Fatalf("get: %d, %d bytes", rec.Code, rec.Body.Len())
	}
	if rec.Header().Get("Content-Type") != "application/octet-stream" || rec.Header().Get("Content-Length") != "3145728" {
		t.Fatalf("headers: %v", rec.Header())
	}
	if rec := do(h, "GET", "/v1/attachments/6f1c2c1e-6a7b-4c58-9a51-000000000000", "", tok); rec.Code != 404 {
		t.Fatalf("missing: %d", rec.Code)
	}
	if rec := do(h, "GET", "/v1/attachments/"+attachmentID, "", ""); rec.Code != 401 {
		t.Fatalf("unauth: %d", rec.Code)
	}
}

func TestAttachmentImmutable(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	if rec := do(h, "PUT", "/v1/attachments/"+attachmentID, "first", tok); rec.Code != 201 {
		t.Fatalf("first: %d", rec.Code)
	}
	rec := do(h, "PUT", "/v1/attachments/"+attachmentID, "second", tok)
	if rec.Code != 409 || !strings.Contains(rec.Body.String(), `"exists"`) {
		t.Fatalf("second: %d %s", rec.Code, rec.Body)
	}
	if rec := do(h, "GET", "/v1/attachments/"+attachmentID, "", tok); rec.Body.String() != "first" {
		t.Fatalf("body changed: %q", rec.Body)
	}
}

func TestAttachmentBadIDAndEmptyBody(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	for _, id := range []string{"abc", strings.ToUpper(attachmentID), "..%2f..", attachmentID + "0"} {
		if rec := do(h, "PUT", "/v1/attachments/"+id, "x", tok); rec.Code != 400 || !strings.Contains(rec.Body.String(), `"bad_request"`) {
			t.Fatalf("put %s: %d %s", id, rec.Code, rec.Body)
		}
		if rec := do(h, "GET", "/v1/attachments/"+id, "", tok); rec.Code != 400 {
			t.Fatalf("get %s: %d", id, rec.Code)
		}
	}
	rec := do(h, "PUT", "/v1/attachments/"+attachmentID, "", tok)
	if rec.Code != 400 || !strings.Contains(rec.Body.String(), `"bad_request"`) {
		t.Fatalf("empty: %d %s", rec.Code, rec.Body)
	}
}

// zeroReader yields endless zero bytes without holding them in memory.
type zeroReader struct{}

func (zeroReader) Read(p []byte) (int, error) { clear(p); return len(p), nil }

func TestAttachmentTooLarge(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(filepath.Join(dir, "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	h := api.New(st, "test")
	tok := pairedToken(t, st)

	const limit = 50 << 20
	body := io.LimitReader(zeroReader{}, limit+1)
	var before, after runtime.MemStats
	runtime.GC()
	runtime.ReadMemStats(&before)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, putAttachmentReq("/v1/attachments/"+attachmentID, body, tok))
	runtime.ReadMemStats(&after)

	if rec.Code != 413 || !strings.Contains(rec.Body.String(), `"too_large"`) {
		t.Fatalf("status: %d %s", rec.Code, rec.Body)
	}
	if grew := int64(after.HeapAlloc) - int64(before.HeapAlloc); grew > 16<<20 {
		t.Fatalf("heap grew by %d bytes: body was buffered", grew)
	}
	var left []string
	filepath.WalkDir(filepath.Join(dir, "attachments"), func(p string, d os.DirEntry, _ error) error {
		if d != nil && !d.IsDir() {
			left = append(left, p)
		}
		return nil
	})
	if len(left) != 0 {
		t.Fatalf("files left: %v", left)
	}
	if rec := do(h, "GET", "/v1/attachments/"+attachmentID, "", tok); rec.Code != 404 {
		t.Fatalf("get after too large: %d", rec.Code)
	}
}

func TestAttachmentConcurrentPutsOneWinner(t *testing.T) {
	h, st := newAPI(t)
	tok := pairedToken(t, st)
	const n = 10
	codes := make([]int, n)
	bodies := make([][]byte, n)
	var wg sync.WaitGroup
	for i := range n {
		bodies[i] = bytes.Repeat([]byte{byte('a' + i)}, 1<<20)
		wg.Add(1)
		go func() {
			defer wg.Done()
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, putAttachmentReq("/v1/attachments/"+attachmentID, bytes.NewReader(bodies[i]), tok))
			codes[i] = rec.Code
		}()
	}
	wg.Wait()
	winner, created, conflicts := -1, 0, 0
	for i, c := range codes {
		switch c {
		case 201:
			created++
			winner = i
		case 409:
			conflicts++
		default:
			t.Fatalf("put %d: unexpected %d", i, c)
		}
	}
	if created != 1 || conflicts != n-1 {
		t.Fatalf("created %d, conflicts %d", created, conflicts)
	}
	rec := do(h, "GET", "/v1/attachments/"+attachmentID, "", tok)
	if rec.Code != 200 || !bytes.Equal(rec.Body.Bytes(), bodies[winner]) {
		t.Fatalf("stored bytes are not the winner's (%d)", rec.Code)
	}
}
