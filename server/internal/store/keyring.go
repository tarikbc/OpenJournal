package store

import (
	"database/sql"
	"errors"
	"time"
)

// Keyring is the journal key wrapped by the recovery key. The server never reads it.
type Keyring struct {
	KeyVersion uint32
	Wrapped    []byte
}

// GetKeyring returns the stored keyring. The bool is false when none exists.
func (s *Store) GetKeyring() (Keyring, bool, error) {
	var k Keyring
	err := s.db.QueryRow(`SELECT key_version, wrapped FROM keyring WHERE id = 1`).Scan(&k.KeyVersion, &k.Wrapped)
	if errors.Is(err, sql.ErrNoRows) {
		return Keyring{}, false, nil
	}
	if err != nil {
		return Keyring{}, false, err
	}
	return k, true, nil
}

// CreateKeyring stores the keyring once. It returns ErrExists if one is already stored.
func (s *Store) CreateKeyring(k Keyring, now time.Time) error {
	res, err := s.db.Exec(
		`INSERT INTO keyring (id, key_version, wrapped, created_at) VALUES (1, ?, ?, ?)
		 ON CONFLICT(id) DO NOTHING`, k.KeyVersion, k.Wrapped, now.Unix())
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 {
		return ErrExists
	}
	return nil
}
