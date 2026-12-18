package store

import (
	"database/sql"
	"errors"
	"time"

	"github.com/tarikbc/openjournal/server/internal/codes"
)

const (
	inviteTTL         = 24 * time.Hour
	lastSeenInterval  = 60 // seconds
	pairFailureLimit  = 10
	pairFailureWindow = time.Hour
)

// Device is a paired device.
type Device struct {
	ID, Name   string
	CreatedAt  time.Time
	LastSeenAt time.Time
	Revoked    bool
}

// CreateInvite makes a one-use invite code valid for 24 hours and clears the pairing lockout.
func (s *Store) CreateInvite(now time.Time) (string, error) {
	code := codes.NewInviteCode()
	tx, err := s.db.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`INSERT INTO invites (code_hash, created_at, expires_at) VALUES (?, ?, ?)`,
		codes.HashInviteCode(code), now.Unix(), now.Add(inviteTTL).Unix()); err != nil {
		return "", err
	}
	// A new invite clears the pairing lockout, so the owner can always recover.
	if _, err := tx.Exec(`DELETE FROM pair_failures`); err != nil {
		return "", err
	}
	if err := tx.Commit(); err != nil {
		return "", err
	}
	return code, nil
}

// RedeemInvite uses an invite and creates a device with a new token.
func (s *Store) RedeemInvite(code, deviceName string, now time.Time) (string, string, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return "", "", err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`UPDATE invites SET used_at = ? WHERE code_hash = ? AND used_at IS NULL AND expires_at >= ?`,
		now.Unix(), codes.HashInviteCode(code), now.Unix())
	if err != nil {
		return "", "", err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return "", "", ErrInviteInvalid
	}
	id, token := codes.NewID(), codes.NewToken()
	if _, err := tx.Exec(`INSERT INTO devices (id, name, token_hash, created_at, last_seen_at) VALUES (?, ?, ?, ?, ?)`,
		id, deviceName, codes.HashToken(token), now.Unix(), now.Unix()); err != nil {
		return "", "", err
	}
	if err := tx.Commit(); err != nil {
		return "", "", err
	}
	return id, token, nil
}

// DeviceForToken returns the active device for a token. It updates last_seen_at at most once a minute.
func (s *Store) DeviceForToken(token string, now time.Time) (Device, error) {
	row := s.db.QueryRow(`SELECT id, name, created_at, last_seen_at, revoked_at FROM devices WHERE token_hash = ?`,
		codes.HashToken(token))
	d, err := scanDevice(row)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && d.Revoked) {
		return Device{}, ErrUnauthorized
	}
	if err != nil {
		return Device{}, err
	}
	if now.Unix()-d.LastSeenAt.Unix() >= lastSeenInterval {
		if _, err := s.db.Exec(`UPDATE devices SET last_seen_at = ? WHERE id = ?`, now.Unix(), d.ID); err != nil {
			return Device{}, err
		}
		d.LastSeenAt = time.Unix(now.Unix(), 0)
	}
	return d, nil
}

// TokenHashForDevice returns the stored token hash of an active device, for the server proof.
// An unknown or revoked device gives ErrNotFound.
func (s *Store) TokenHashForDevice(id string) ([]byte, error) {
	var hash []byte
	var revoked sql.NullInt64
	err := s.db.QueryRow(`SELECT token_hash, revoked_at FROM devices WHERE id = ?`, id).Scan(&hash, &revoked)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && revoked.Valid) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	return hash, nil
}

// ListDevices returns all devices, oldest first.
func (s *Store) ListDevices() ([]Device, error) {
	rows, err := s.db.Query(`SELECT id, name, created_at, last_seen_at, revoked_at FROM devices ORDER BY created_at, id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Device
	for rows.Next() {
		d, err := scanDevice(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// RevokeDevice blocks a device token. It returns ErrNotFound for an unknown id.
func (s *Store) RevokeDevice(id string, now time.Time) error {
	res, err := s.db.Exec(`UPDATE devices SET revoked_at = COALESCE(revoked_at, ?) WHERE id = ?`, now.Unix(), id)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

// RecordFailedPair stores one failed pairing attempt.
func (s *Store) RecordFailedPair(now time.Time) error {
	_, err := s.db.Exec(`INSERT INTO pair_failures (at) VALUES (?)`, now.Unix())
	return err
}

// PairLocked reports whether 10 or more pairing attempts failed in the last hour.
func (s *Store) PairLocked(now time.Time) (bool, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM pair_failures WHERE at > ?`,
		now.Add(-pairFailureWindow).Unix()).Scan(&n)
	return n >= pairFailureLimit, err
}

type scanner interface{ Scan(dest ...any) error }

func scanDevice(r scanner) (Device, error) {
	var d Device
	var created, seen int64
	var revoked sql.NullInt64
	if err := r.Scan(&d.ID, &d.Name, &created, &seen, &revoked); err != nil {
		return Device{}, err
	}
	d.CreatedAt, d.LastSeenAt, d.Revoked = time.Unix(created, 0), time.Unix(seen, 0), revoked.Valid
	return d, nil
}
