package store

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

var snapshotName = regexp.MustCompile(`^openjournal-\d{4}-\d{2}-\d{2}\.sqlite$`)

// Snapshot writes a consistent copy of the database to
// <dir>/openjournal-YYYY-MM-DD.sqlite (date of now, local time), replacing a
// file of the same day, then keeps only the newest keep snapshots. It returns
// the path of the new snapshot.
func (s *Store) Snapshot(dir string, now time.Time, keep int) (string, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	final := filepath.Join(dir, "openjournal-"+now.Format("2006-01-02")+".sqlite")
	tmp := final + ".tmp" // does not match the retention pattern
	if err := os.Remove(tmp); err != nil && !os.IsNotExist(err) {
		return "", err
	}
	// VACUUM INTO refuses an existing target, so write a temp file and rename.
	if _, err := s.db.Exec("VACUUM INTO '" + strings.ReplaceAll(tmp, "'", "''") + "'"); err != nil {
		os.Remove(tmp)
		return "", fmt.Errorf("snapshot: %w", err)
	}
	if err := os.Rename(tmp, final); err != nil {
		os.Remove(tmp)
		return "", err
	}
	return final, pruneSnapshots(dir, keep)
}

func pruneSnapshots(dir string, keep int) error {
	ents, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	var names []string
	for _, e := range ents {
		if snapshotName.MatchString(e.Name()) {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names) // the date in the name sorts oldest first
	for len(names) > keep {
		if err := os.Remove(filepath.Join(dir, names[0])); err != nil {
			return err
		}
		names = names[1:]
	}
	return nil
}
