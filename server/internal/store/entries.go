package store

import (
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// ConflictError reports that a PUT did not use a revision above the current one.
type ConflictError struct{ Current uint64 }

func (e *ConflictError) Error() string {
	return fmt.Sprintf("revision conflict: current revision is %d", e.Current)
}

// Change is one entry version in the change feed.
type Change struct {
	ID       string
	Revision uint64
	Seq      int64
	Blob     []byte
}

// PutEntry stores blob as a new revision of entry id and returns its new change
// sequence number. Only revision > current is accepted (current is 0 for a new
// id), so a device can re-push its own newer revision after a restore. A retry
// of the stored revision with a byte-identical blob (a lost response) returns
// the stored seq and changes nothing. The connection uses immediate write
// transactions, so the revision check and the seq assignment cannot interleave
// with another writer.
func (s *Store) PutEntry(id string, revision uint64, blob []byte, now time.Time) (int64, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()

	var current uint64
	var currentSeq int64
	var same bool
	// The stored blob is compared only for a retry of the stored revision.
	err = tx.QueryRow(`SELECT revision, seq, CASE WHEN revision = ? THEN blob = ? ELSE 0 END FROM entries WHERE id = ?`,
		revision, blob, id).Scan(&current, &currentSeq, &same)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return 0, err
	}
	if revision == current && same {
		return currentSeq, nil // sealed blobs have a random nonce, so only a retry repeats one
	}
	if revision <= current {
		return 0, &ConflictError{Current: current}
	}
	var seq int64
	if err := tx.QueryRow(`SELECT COALESCE(MAX(seq), 0) + 1 FROM entries`).Scan(&seq); err != nil {
		return 0, err
	}
	if _, err := tx.Exec(
		`INSERT INTO entries (id, revision, seq, blob, updated_at) VALUES (?, ?, ?, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET revision = excluded.revision, seq = excluded.seq,
		   blob = excluded.blob, updated_at = excluded.updated_at`,
		id, revision, seq, blob, now.Unix(),
	); err != nil {
		return 0, err
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return seq, nil
}

// maxChangesBytes is the blob-byte budget of one Changes page. A page always
// holds at least one row, so a single large blob still gets through.
const maxChangesBytes = 8 << 20

// Changes returns up to limit entry versions with seq > since, ordered by seq,
// and at most maxChangesBytes of blob data (but always at least one row).
// cursor is the last returned seq, or since when nothing is returned. more is
// true when further rows exist beyond the returned page.
func (s *Store) Changes(since int64, limit int) (changes []Change, cursor int64, more bool, err error) {
	if limit < 1 {
		return nil, 0, false, errors.New("limit must be at least 1")
	}
	// One transaction keeps the metadata pass and the blob pass consistent.
	tx, err := s.db.Begin()
	if err != nil {
		return nil, 0, false, err
	}
	defer tx.Rollback()

	// Pass 1: metadata only (no blobs), one row past limit to detect more.
	rows, err := tx.Query(
		`SELECT id, revision, seq, length(blob) FROM entries WHERE seq > ? ORDER BY seq LIMIT ?`, since, limit+1)
	if err != nil {
		return nil, 0, false, err
	}
	var total int64
	var seen int
	full := false // once set, the page is closed: it must stay a contiguous seq range
	for rows.Next() {
		var c Change
		var size int64
		if err := rows.Scan(&c.ID, &c.Revision, &c.Seq, &size); err != nil {
			rows.Close()
			return nil, 0, false, err
		}
		seen++
		if !full && len(changes) < limit && (len(changes) == 0 || total+size <= maxChangesBytes) {
			total += size
			changes = append(changes, c)
		} else {
			full = true
		}
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return nil, 0, false, err
	}
	more = seen > len(changes)
	cursor = since
	if len(changes) == 0 {
		return nil, cursor, false, nil
	}
	cursor = changes[len(changes)-1].Seq

	// Pass 2: blobs for the chosen page only.
	brows, err := tx.Query(`SELECT blob FROM entries WHERE seq > ? AND seq <= ? ORDER BY seq`, since, cursor)
	if err != nil {
		return nil, 0, false, err
	}
	defer brows.Close()
	i := 0
	for brows.Next() {
		if i >= len(changes) {
			return nil, 0, false, errors.New("change feed changed during read")
		}
		if err := brows.Scan(&changes[i].Blob); err != nil {
			return nil, 0, false, err
		}
		i++
	}
	if err := brows.Err(); err != nil {
		return nil, 0, false, err
	}
	if i != len(changes) {
		return nil, 0, false, errors.New("change feed changed during read")
	}
	return changes, cursor, more, nil
}
