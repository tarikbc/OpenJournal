package store_test

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

const attID = "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"

func TestPutOpenAttachment(t *testing.T) {
	st := openTemp(t)
	if err := st.PutAttachment(attID, strings.NewReader("hello"), 100, time.Now()); err != nil {
		t.Fatal(err)
	}
	rc, size, err := st.OpenAttachment(attID)
	if err != nil {
		t.Fatal(err)
	}
	defer rc.Close()
	got, _ := io.ReadAll(rc)
	if string(got) != "hello" || size != 5 {
		t.Fatalf("got %q size %d", got, size)
	}
	if err := st.PutAttachment(attID, strings.NewReader("other"), 100, time.Now()); !errors.Is(err, store.ErrExists) {
		t.Fatalf("second put: %v", err)
	}
	if _, _, err := st.OpenAttachment("00000000-0000-4000-8000-000000000000"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("missing: %v", err)
	}
}

func TestPutAttachmentTooLargeLeavesNothing(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(filepath.Join(dir, "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	err = st.PutAttachment(attID, bytes.NewReader(make([]byte, 11)), 10, time.Now())
	if !errors.Is(err, store.ErrTooLarge) {
		t.Fatalf("err: %v", err)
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
	if _, _, err := st.OpenAttachment(attID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("open: %v", err)
	}
}

func TestPutAttachmentEmpty(t *testing.T) {
	st := openTemp(t)
	if err := st.PutAttachment(attID, strings.NewReader(""), 10, time.Now()); !errors.Is(err, store.ErrEmpty) {
		t.Fatalf("err: %v", err)
	}
}
