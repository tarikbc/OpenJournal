package store_test

import (
	"path/filepath"
	"regexp"
	"testing"

	"github.com/tarikbc/openjournal/server/internal/store"
)

var feedIDRe = regexp.MustCompile(`^[0-9a-f]{32}$`)

func TestFeedIDCreatedOnceAndKept(t *testing.T) {
	path := filepath.Join(t.TempDir(), "t.sqlite")
	st, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	id1, err := st.FeedID()
	if err != nil || !feedIDRe.MatchString(id1) {
		t.Fatalf("feed id %q err=%v", id1, err)
	}
	st.Close()

	st, err = store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if id2, err := st.FeedID(); err != nil || id2 != id1 {
		t.Fatalf("reopen: %q, want %q (err=%v)", id2, id1, err)
	}

	other := openTemp(t)
	if id3, _ := other.FeedID(); id3 == id1 {
		t.Fatal("two databases share a feed id")
	}
}
