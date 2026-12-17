package store

import (
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// ConflictError reports that a PUT did not use revision current+1.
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

// PutEntry stores blob as the next revision of entry id and returns its new
// change sequence number. Only revision == current+1 is accepted (current is 0
// for a new id). The connection uses immediate write transactions, so the
// revision check and the seq assignment cannot interleave with another writer.
func (s *Store) PutEntry(id string, revision uint64, blob []byte, now time.Time) (int64, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()

	var current uint64
	err = tx.QueryRow(`SELECT revision FROM entries WHERE id = ?`, id).Scan(&current)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return 0, err
	}
	if revision != current+1 {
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

// Changes returns up to limit entry versions with seq > since, ordered by seq.
// cursor is the last returned seq, or since when nothing is returned. more is
// true when further rows exist beyond the returned page.
func (s *Store) Changes(since int64, limit int) (changes []Change, cursor int64, more bool, err error) {
	rows, err := s.db.Query(
		`SELECT id, revision, seq, blob FROM entries WHERE seq > ? ORDER BY seq LIMIT ?`, since, limit+1)
	if err != nil {
		return nil, 0, false, err
	}
	defer rows.Close()
	for rows.Next() {
		var c Change
		if err := rows.Scan(&c.ID, &c.Revision, &c.Seq, &c.Blob); err != nil {
			return nil, 0, false, err
		}
		changes = append(changes, c)
	}
	if err := rows.Err(); err != nil {
		return nil, 0, false, err
	}
	if len(changes) > limit {
		changes, more = changes[:limit], true
	}
	cursor = since
	if len(changes) > 0 {
		cursor = changes[len(changes)-1].Seq
	}
	return changes, cursor, more, nil
}
