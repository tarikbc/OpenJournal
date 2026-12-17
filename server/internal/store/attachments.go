package store

import (
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"time"
)

func (s *Store) attachmentPath(id string) string {
	return filepath.Join(s.attachmentsDir, id[:2], id)
}

// PutAttachment streams r to <data>/attachments/<id[0:2]>/<id>. Attachments are
// immutable: it returns ErrExists if id is already stored, ErrTooLarge if r holds
// more than max bytes and ErrEmpty if r holds none. Any other read error from r is
// returned as is. On every error no partial file is left behind.
func (s *Store) PutAttachment(id string, r io.Reader, max int64, now time.Time) error {
	final := s.attachmentPath(id)
	dir := filepath.Dir(final)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, id+".*.part")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())

	n, err := io.Copy(tmp, io.LimitReader(r, max+1))
	if cerr := tmp.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	if n > max {
		return ErrTooLarge
	}
	if n == 0 {
		return ErrEmpty
	}
	// Link fails if final exists, so concurrent writers cannot overwrite the winner.
	if err := os.Link(tmp.Name(), final); err != nil {
		if errors.Is(err, fs.ErrExist) {
			return ErrExists
		}
		return err
	}
	if _, err := s.db.Exec(`INSERT INTO attachments (id, size, created_at) VALUES (?, ?, ?)`, id, n, now.Unix()); err != nil {
		os.Remove(final)
		return err
	}
	return nil
}

// OpenAttachment returns a reader for the stored attachment and its size.
func (s *Store) OpenAttachment(id string) (io.ReadCloser, int64, error) {
	f, err := os.Open(s.attachmentPath(id))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, 0, ErrNotFound
	}
	if err != nil {
		return nil, 0, err
	}
	info, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, 0, err
	}
	return f, info.Size(), nil
}
