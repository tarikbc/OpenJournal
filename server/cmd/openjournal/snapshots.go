package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

const snapshotsKept = 7

// snapshotHour reads OPENJOURNAL_SNAPSHOT_HOUR (default 3).
func snapshotHour() (int, error) {
	v := os.Getenv("OPENJOURNAL_SNAPSHOT_HOUR")
	if v == "" {
		return 3, nil
	}
	h, err := strconv.Atoi(v)
	if err != nil || h < 0 || h > 23 {
		return 0, fmt.Errorf("OPENJOURNAL_SNAPSHOT_HOUR must be 0-23, got %q", v)
	}
	return h, nil
}

// nextSnapshotTime returns the next local time at hour:00 after now.
func nextSnapshotTime(now time.Time, hour int) time.Time {
	next := time.Date(now.Year(), now.Month(), now.Day(), hour, 0, 0, 0, now.Location())
	if !next.After(now) {
		next = time.Date(now.Year(), now.Month(), now.Day()+1, hour, 0, 0, 0, now.Location())
	}
	return next
}

func takeSnapshot(st *store.Store, dir string) {
	path, err := st.Snapshot(dir, time.Now(), snapshotsKept)
	if err != nil {
		log.Printf("snapshot failed: %v", err)
		return
	}
	size := int64(-1)
	if fi, err := os.Stat(path); err == nil {
		size = fi.Size()
	}
	log.Printf("snapshot %s %d bytes", path, size)
}

// runSnapshots snapshots at start if today's file is missing, then daily at
// hour, until ctx ends.
func runSnapshots(ctx context.Context, st *store.Store, dataDir string, hour int) {
	dir := filepath.Join(dataDir, "snapshots")
	today := "openjournal-" + time.Now().Format("2006-01-02") + ".sqlite"
	if _, err := os.Stat(filepath.Join(dir, today)); os.IsNotExist(err) {
		takeSnapshot(st, dir)
	}
	for {
		timer := time.NewTimer(time.Until(nextSnapshotTime(time.Now(), hour)))
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
			takeSnapshot(st, dir)
		}
	}
}
