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
	if _, err := st.PutEntry(id, 0, []byte("x"), now); !isConflict(err, 0) {
		t.Fatal("revision 0 accepted")
	}
	// A new id may start at any revision: a device re-pushes its own revision after a restore.
	s1, err := st.PutEntry(id, 3, []byte("a"), now)
	if err != nil {
		t.Fatal(err)
	}
	s2, err := st.PutEntry(id, 4, []byte("b"), now)
	if err != nil {
		t.Fatal(err)
	}
	if s2 <= s1 {
		t.Fatal("seq must grow")
	}
	if _, err := st.PutEntry(id, 4, []byte("c"), now); !isConflict(err, 4) {
		t.Fatal("same revision with another blob accepted")
	}
	if _, err := st.PutEntry(id, 2, []byte("d"), now); !isConflict(err, 4) {
		t.Fatal("older revision accepted")
	}
	// Any higher revision is accepted, not only current+1.
	s3, err := st.PutEntry(id, 9, []byte("e"), now)
	if err != nil || s3 <= s2 {
		t.Fatalf("higher revision: seq %d err %v", s3, err)
	}
	changes, _, _, err := st.Changes(0, 10)
	if err != nil || len(changes) != 1 || changes[0].Revision != 9 || string(changes[0].Blob) != "e" {
		t.Fatalf("changes: %+v err=%v", changes, err)
	}
}

func TestPutEntryIdempotentRetry(t *testing.T) {
	st := openTemp(t)
	id := "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"
	now := time.Now()
	s1, err := st.PutEntry(id, 1, []byte("sealed-1"), now)
	if err != nil {
		t.Fatal(err)
	}
	// The response was lost and the client sends the same request again.
	if seq, err := st.PutEntry(id, 1, []byte("sealed-1"), now); err != nil || seq != s1 {
		t.Fatalf("retry: seq %d (want %d) err %v", seq, s1, err)
	}
	if changes, _, _, _ := st.Changes(0, 10); len(changes) != 1 || changes[0].Seq != s1 {
		t.Fatalf("retry changed the feed: %+v", changes)
	}
	if _, err := st.PutEntry(id, 1, []byte("sealed-other"), now); !isConflict(err, 1) {
		t.Fatalf("other blob at the same revision: %v", err)
	}
	s2, err := st.PutEntry(id, 2, []byte("sealed-2"), now)
	if err != nil {
		t.Fatal(err)
	}
	// A retry of an older revision is a conflict, even with the old blob.
	if _, err := st.PutEntry(id, 1, []byte("sealed-1"), now); !isConflict(err, 2) {
		t.Fatalf("old retry: %v", err)
	}
	if seq, err := st.PutEntry(id, 2, []byte("sealed-2"), now); err != nil || seq != s2 {
		t.Fatalf("retry 2: seq %d (want %d) err %v", seq, s2, err)
	}
}

func TestPutEntryConcurrentSameRevision(t *testing.T) {
	st := openTemp(t)
	id := "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"
	const n = 20
	errs := make([]error, n)
	seqs := make([]int64, n)
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			seqs[i], errs[i] = st.PutEntry(id, 1, []byte(fmt.Sprintf("blob-%d", i)), time.Now())
		}()
	}
	wg.Wait()
	ok, winner := 0, -1
	for i, err := range errs {
		switch {
		case err == nil:
			ok++
			winner = i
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
	if want := fmt.Sprintf("blob-%d", winner); string(changes[0].Blob) != want {
		t.Fatalf("stored blob %q, want winner's %q", changes[0].Blob, want)
	}
	if changes[0].Seq != seqs[winner] {
		t.Fatalf("seq %d, want %d", changes[0].Seq, seqs[winner])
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

func TestChangesByteBudget(t *testing.T) {
	st := openTemp(t)
	big := make([]byte, 3<<20)
	for i := 1; i <= 5; i++ {
		if _, err := st.PutEntry(fmt.Sprintf("00000000-0000-4000-8000-%012d", i), 1, big, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	page, cursor, more, err := st.Changes(0, 200)
	if err != nil || len(page) != 2 || !more {
		t.Fatalf("first page: %d more=%v err=%v", len(page), more, err)
	}
	seen := map[string]bool{page[0].ID: true, page[1].ID: true}
	for more {
		page, cursor, more, err = st.Changes(cursor, 200)
		if err != nil || len(page) == 0 {
			t.Fatalf("page: %d err=%v", len(page), err)
		}
		for _, c := range page {
			if seen[c.ID] {
				t.Fatalf("%s returned twice", c.ID)
			}
			seen[c.ID] = true
		}
	}
	if len(seen) != 5 {
		t.Fatalf("saw %d entries, want 5", len(seen))
	}

	st2 := openTemp(t)
	if _, err := st2.PutEntry("00000000-0000-4000-8000-000000000001", 1, make([]byte, 1<<20), time.Now()); err != nil {
		t.Fatal(err)
	}
	page, _, more, err = st2.Changes(0, 200)
	if err != nil || len(page) != 1 || more {
		t.Fatalf("1 MiB page: %d more=%v err=%v", len(page), more, err)
	}
}

func TestChangesRejectsBadLimit(t *testing.T) {
	st := openTemp(t)
	for _, limit := range []int{0, -1} {
		if _, _, _, err := st.Changes(0, limit); err == nil {
			t.Fatalf("limit %d accepted", limit)
		}
	}
}

func TestChangesByteBudgetMixedSizes(t *testing.T) {
	st := openTemp(t)
	sizes := []int{5 << 20, 5 << 20, 1 << 20}
	ids := make([]string, len(sizes))
	for i, n := range sizes {
		ids[i] = fmt.Sprintf("00000000-0000-4000-8000-%012d", i+1)
		if _, err := st.PutEntry(ids[i], 1, make([]byte, n), time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	// Budget is 8 MiB: page 1 is row 1 only (row 2 does not fit). Page 2 is
	// rows 2 and 3 (5 + 1 MiB fits). A smaller later row must never be taken
	// while an earlier row is skipped.
	want := [][]string{{ids[0]}, {ids[1], ids[2]}}
	wantMore := []bool{true, false}
	var cursor int64
	for p := range want {
		page, next, more, err := st.Changes(cursor, 200)
		if err != nil {
			t.Fatalf("page %d: %v", p, err)
		}
		if more != wantMore[p] || len(page) != len(want[p]) {
			t.Fatalf("page %d: %d rows more=%v", p, len(page), more)
		}
		for i, c := range page {
			if c.ID != want[p][i] || len(c.Blob) != sizes[indexOf(ids, c.ID)] {
				t.Fatalf("page %d row %d: id %s blob %d", p, i, c.ID, len(c.Blob))
			}
		}
		cursor = next
	}
}

func indexOf(ids []string, id string) int {
	for i, v := range ids {
		if v == id {
			return i
		}
	}
	return -1
}
