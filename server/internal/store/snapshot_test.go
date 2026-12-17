package store_test

import (
	"database/sql"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

func countEntries(t *testing.T, path string) int {
	t.Helper()
	db, err := sql.Open("sqlite", "file:"+path+"?mode=ro")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var n int
	if err := db.QueryRow(`SELECT COUNT(*) FROM entries`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestSnapshotKeepsNewestSeven(t *testing.T) {
	st := openTemp(t)
	dir := filepath.Join(t.TempDir(), "snapshots") // missing on purpose
	day := time.Date(2026, 12, 1, 12, 0, 0, 0, time.Local)
	for i := 0; i < 9; i++ {
		if _, err := st.Snapshot(dir, day.AddDate(0, 0, i), 7); err != nil {
			t.Fatal(err)
		}
	}
	files, _ := filepath.Glob(filepath.Join(dir, "openjournal-*.sqlite"))
	if len(files) != 7 {
		t.Fatalf("want 7 files, got %d: %v", len(files), files)
	}
	for i := 2; i < 9; i++ {
		p := filepath.Join(dir, "openjournal-"+day.AddDate(0, 0, i).Format("2006-01-02")+".sqlite")
		if _, err := os.Stat(p); err != nil {
			t.Fatalf("newest file missing: %v", err)
		}
		if countEntries(t, p) != 0 {
			t.Fatal("entries table not readable")
		}
	}
	if all, _ := filepath.Glob(filepath.Join(dir, "*")); len(all) != 7 {
		t.Fatalf("stray files: %v", all)
	}
}

func TestSnapshotSameDayOverwrites(t *testing.T) {
	st := openTemp(t)
	dir := t.TempDir()
	now := time.Date(2026, 12, 5, 3, 0, 0, 0, time.Local)
	p1, err := st.Snapshot(dir, now, 7)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.PutEntry("6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10", 1, []byte("a"), now); err != nil {
		t.Fatal(err)
	}
	p2, err := st.Snapshot(dir, now.Add(time.Hour), 7)
	if err != nil {
		t.Fatal(err)
	}
	if p1 != p2 || countEntries(t, p2) != 1 {
		t.Fatalf("overwrite failed: %s %s", p1, p2)
	}
	if all, _ := filepath.Glob(filepath.Join(dir, "*")); len(all) != 1 {
		t.Fatalf("want 1 file: %v", all)
	}
}

func TestSnapshotGetsNewFeedID(t *testing.T) {
	st := openTemp(t)
	live, err := st.FeedID()
	if err != nil {
		t.Fatal(err)
	}
	p, err := st.Snapshot(t.TempDir(), time.Date(2026, 12, 5, 3, 0, 0, 0, time.Local), 7)
	if err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite", "file:"+p+"?mode=ro")
	if err != nil {
		t.Fatal(err)
	}
	var n int
	if err := db.QueryRow(`SELECT COUNT(*) FROM meta WHERE key = 'feed_id'`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	db.Close()
	if n != 0 {
		t.Fatalf("snapshot keeps %d feed_id rows, want none", n)
	}
	if now, err := st.FeedID(); err != nil || now != live {
		t.Fatalf("live feed id changed: %q -> %q (err=%v)", live, now, err)
	}

	// Every restore (Open on a copy) makes a new random id.
	seen := map[string]bool{live: true}
	for i := 0; i < 2; i++ {
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		cp := filepath.Join(t.TempDir(), "restored.sqlite")
		if err := os.WriteFile(cp, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		r, err := store.Open(cp)
		if err != nil {
			t.Fatal(err)
		}
		id, err := r.FeedID()
		r.Close()
		if err != nil || !feedIDRe.MatchString(id) || seen[id] {
			t.Fatalf("restore %d: feed id %q (err=%v), want a new id; seen %v", i, id, err, seen)
		}
		seen[id] = true
	}
}
