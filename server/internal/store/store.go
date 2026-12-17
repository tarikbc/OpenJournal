// Package store holds the persistent state of the OpenJournal server.
package store

import (
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"

	_ "modernc.org/sqlite" // CGO-free SQLite driver, registers "sqlite"
)

var (
	ErrInviteInvalid = errors.New("invite invalid")
	ErrUnauthorized  = errors.New("unauthorized")
	ErrNotFound      = errors.New("not found")
	ErrExists        = errors.New("already exists")
	ErrTooLarge      = errors.New("too large")
	ErrEmpty         = errors.New("empty")
)

// schema lists the CREATE TABLE statements run by Open. Later tasks append their tables.
var schema = []string{
	`CREATE TABLE IF NOT EXISTS devices (
		id TEXT PRIMARY KEY,
		name TEXT NOT NULL,
		token_hash BLOB UNIQUE NOT NULL,
		created_at INTEGER,
		last_seen_at INTEGER,
		revoked_at INTEGER)`,
	`CREATE TABLE IF NOT EXISTS invites (
		code_hash BLOB PRIMARY KEY,
		created_at INTEGER,
		expires_at INTEGER,
		used_at INTEGER)`,
	`CREATE TABLE IF NOT EXISTS pair_failures (at INTEGER)`,
	`CREATE TABLE IF NOT EXISTS entries (
		id TEXT PRIMARY KEY,
		revision INTEGER NOT NULL,
		seq INTEGER NOT NULL UNIQUE,
		blob BLOB NOT NULL,
		updated_at INTEGER)`,
	`CREATE TABLE IF NOT EXISTS keyring (
		id INTEGER PRIMARY KEY CHECK (id = 1),
		key_version INTEGER NOT NULL,
		wrapped BLOB NOT NULL,
		created_at INTEGER)`,
	`CREATE TABLE IF NOT EXISTS attachments (
		id TEXT PRIMARY KEY,
		size INTEGER NOT NULL,
		created_at INTEGER)`,
}

// Store is the server database handle.
type Store struct {
	db             *sql.DB
	attachmentsDir string // <data>/attachments, next to the database file
}

// Open opens (and creates, if needed) the SQLite database at path.
func Open(path string) (*Store, error) {
	dsn := "file:" + path + "?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_txlock=immediate"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	for _, stmt := range schema {
		if _, err := db.Exec(stmt); err != nil {
			db.Close()
			return nil, fmt.Errorf("create schema: %w", err)
		}
	}
	return &Store{db: db, attachmentsDir: filepath.Join(filepath.Dir(path), "attachments")}, nil
}

// Close closes the database.
func (s *Store) Close() error { return s.db.Close() }
