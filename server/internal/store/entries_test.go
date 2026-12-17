package store_test

import (
	"errors"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

func isConflict(err error, current uint64) bool {
	var ce *store.ConflictError
	return errors.As(err, &ce) && ce.Current == current
}

func TestPutEntryRevisionRule(t *testing.T) {
	st := openTemp(t)
	id := "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"
	now := time.Now()
	if _, err := st.PutEntry(id, 2, []byte("x"), now); !isConflict(err, 0) {
		t.Fatal("must start at 1")
	}
	s1, err := st.PutEntry(id, 1, []byte("a"), now)
	if err != nil {
		t.Fatal(err)
	}
	s2, err := st.PutEntry(id, 2, []byte("b"), now)
	if err != nil {
		t.Fatal(err)
	}
	if s2 <= s1 {
		t.Fatal("seq must grow")
	}
	if _, err := st.PutEntry(id, 2, []byte("c"), now); !isConflict(err, 2) {
		t.Fatal("stale revision accepted")
	}
}

func TestPutEntryConcurrentSameRevision(t *testing.T) {
	st := openTemp(t)
	id := "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"
	const n = 20
	errs := make([]error, n)
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, errs[i] = st.PutEntry(id, 1, []byte(fmt.Sprintf("blob-%d", i)), time.Now())
		}()
	}
	wg.Wait()
	ok := 0
	for _, err := range errs {
		switch {
		case err == nil:
			ok++
		case isConflict(err, 1):
		default:
			t.Fatalf("unexpected error: %v", err)
		}
	}
	if ok != 1 {
		t.Fatalf("successes = %d, want 1", ok)
	}
	changes, _, more, err := st.Changes(0, 100)
	if err != nil || more || len(changes) != 1 || changes[0].Revision != 1 {
		t.Fatalf("changes: %+v more=%v err=%v", changes, more, err)
	}
}

func TestChangesPagingSeesLaterUpdate(t *testing.T) {
	st := openTemp(t)
	ids := []string{
		"00000000-0000-4000-8000-000000000001",
		"00000000-0000-4000-8000-000000000002",
		"00000000-0000-4000-8000-000000000003",
		"00000000-0000-4000-8000-000000000004",
		"00000000-0000-4000-8000-000000000005",
	}
	for _, id := range ids {
		if _, err := st.PutEntry(id, 1, []byte("v1"), time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	page, cursor, more, err := st.Changes(0, 2)
	if err != nil || len(page) != 2 || !more {
		t.Fatalf("first page: %d more=%v err=%v", len(page), more, err)
	}
	if cursor != page[1].Seq {
		t.Fatalf("cursor %d, want %d", cursor, page[1].Seq)
	}
	if _, err := st.PutEntry(ids[0], 2, []byte("v2"), time.Now()); err != nil {
		t.Fatal(err)
	}
	all := append([]store.Change(nil), page...)
	for more {
		page, cursor, more, err = st.Changes(cursor, 2)
		if err != nil {
			t.Fatal(err)
		}
		all = append(all, page...)
	}
	seenSeq := map[int64]bool{}
	seenID := map[string]bool{}
	var rev2 bool
	var firstSeq int64
	for _, c := range all {
		if seenSeq[c.Seq] {
			t.Fatalf("seq %d repeated", c.Seq)
		}
		seenSeq[c.Seq] = true
		seenID[c.ID] = true
		if c.ID == ids[0] {
			if c.Revision == 1 {
				firstSeq = c.Seq
			} else if c.Revision == 2 && c.Seq > firstSeq {
				rev2 = true
			}
		}
	}
	for _, id := range ids {
		if !seenID[id] {
			t.Fatalf("id %s missing", id)
		}
	}
	if !rev2 {
		t.Fatal("updated entry did not reappear with higher seq")
	}
}

func TestChangesEmptyKeepsCursor(t *testing.T) {
	st := openTemp(t)
	changes, cursor, more, err := st.Changes(7, 10)
	if err != nil || len(changes) != 0 || cursor != 7 || more {
		t.Fatalf("%v %d %v %v", changes, cursor, more, err)
	}
}
