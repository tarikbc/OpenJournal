package store_test

import (
	"bytes"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/codes"
	"github.com/tarikbc/openjournal/server/internal/store"
)

func openTemp(t *testing.T) *store.Store {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	return st
}

func TestRedeemInviteOnce(t *testing.T) {
	st := openTemp(t)
	now := time.Unix(1_800_000_000, 0)
	code, _ := st.CreateInvite(now)
	id, tok, err := st.RedeemInvite(strings.ToLower(code), "iPhone", now.Add(time.Hour))
	if err != nil || id == "" || tok == "" {
		t.Fatalf("redeem: %v", err)
	}
	if _, _, err := st.RedeemInvite(code, "again", now.Add(time.Hour)); !errors.Is(err, store.ErrInviteInvalid) {
		t.Fatalf("reuse: %v", err)
	}
	if d, err := st.DeviceForToken(tok, now); err != nil || d.Name != "iPhone" {
		t.Fatalf("token: %v", err)
	}
}

func TestInviteExpiresAfter24h(t *testing.T) {
	st := openTemp(t)
	now := time.Unix(1_800_000_000, 0)
	code, _ := st.CreateInvite(now)
	if _, _, err := st.RedeemInvite(code, "x", now.Add(24*time.Hour+time.Second)); !errors.Is(err, store.ErrInviteInvalid) {
		t.Fatal(err)
	}
}

func TestRevokedTokenRejected(t *testing.T) {
	st := openTemp(t)
	now := time.Unix(1_800_000_000, 0)
	code, _ := st.CreateInvite(now)
	id, tok, _ := st.RedeemInvite(code, "x", now)
	if err := st.RevokeDevice(id, now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.DeviceForToken(tok, now); !errors.Is(err, store.ErrUnauthorized) {
		t.Fatalf("got %v", err)
	}
	if err := st.RevokeDevice("nope", now); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("got %v", err)
	}
	ds, _ := st.ListDevices()
	if len(ds) != 1 || !ds[0].Revoked {
		t.Fatalf("list: %+v", ds)
	}
}

func TestUnknownTokenRejected(t *testing.T) {
	st := openTemp(t)
	if _, err := st.DeviceForToken("nope", time.Now()); !errors.Is(err, store.ErrUnauthorized) {
		t.Fatalf("got %v", err)
	}
}

func TestLastSeenUpdatesAtMostOncePerMinute(t *testing.T) {
	st := openTemp(t)
	now := time.Unix(1_800_000_000, 0)
	code, _ := st.CreateInvite(now)
	_, tok, _ := st.RedeemInvite(code, "x", now)
	st.DeviceForToken(tok, now.Add(30*time.Second))
	ds, _ := st.ListDevices()
	if !ds[0].LastSeenAt.Equal(now) {
		t.Fatalf("updated too early: %v", ds[0].LastSeenAt)
	}
	st.DeviceForToken(tok, now.Add(61*time.Second))
	ds, _ = st.ListDevices()
	if !ds[0].LastSeenAt.Equal(now.Add(61 * time.Second)) {
		t.Fatalf("not updated: %v", ds[0].LastSeenAt)
	}
}

func TestPairLockedAfterTenFailuresInAnHour(t *testing.T) {
	st := openTemp(t)
	now := time.Unix(1_800_000_000, 0)
	for i := 0; i < 9; i++ {
		st.RecordFailedPair(now)
	}
	if l, _ := st.PairLocked(now); l {
		t.Fatal("locked at 9")
	}
	st.RecordFailedPair(now)
	if l, _ := st.PairLocked(now); !l {
		t.Fatal("not locked at 10")
	}
	if l, _ := st.PairLocked(now.Add(time.Hour + time.Second)); l {
		t.Fatal("still locked after an hour")
	}
}

func TestDatabaseStoresOnlyTokenHash(t *testing.T) {
	path := filepath.Join(t.TempDir(), "t.sqlite")
	st, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1_800_000_000, 0)
	code, _ := st.CreateInvite(now)
	_, tok, _ := st.RedeemInvite(code, "x", now)
	raw, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	var h []byte
	if err := raw.QueryRow(`SELECT token_hash FROM devices`).Scan(&h); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(h, codes.HashToken(tok)) {
		t.Fatal("hash mismatch")
	}
	st.Close() // checkpoints the WAL into the main file
	for _, f := range []string{path, path + "-wal"} {
		b, err := os.ReadFile(f)
		if err == nil && bytes.Contains(b, []byte(tok)) {
			t.Fatalf("raw token found in %s", f)
		}
	}
}

func TestCreateInviteClearsLockout(t *testing.T) {
	st := openTemp(t)
	now := time.Unix(1_800_000_000, 0)
	for i := 0; i < 10; i++ {
		st.RecordFailedPair(now)
	}
	if l, _ := st.PairLocked(now); !l {
		t.Fatal("not locked")
	}
	code, _ := st.CreateInvite(now)
	if l, _ := st.PairLocked(now); l {
		t.Fatal("still locked after new invite")
	}
	if _, _, err := st.RedeemInvite(code, "x", now); err != nil {
		t.Fatal(err)
	}
}

func TestTokenHashForDevice(t *testing.T) {
	st := openTemp(t)
	now := time.Unix(1_800_000_000, 0)
	code, _ := st.CreateInvite(now)
	id, tok, err := st.RedeemInvite(code, "iPhone", now)
	if err != nil {
		t.Fatal(err)
	}
	got, err := st.TokenHashForDevice(id)
	if err != nil || !bytes.Equal(got, codes.HashToken(tok)) {
		t.Fatalf("hash %x, %v", got, err)
	}
	if _, err := st.TokenHashForDevice("00000000000000000000000000000000"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("unknown: %v", err)
	}
	if err := st.RevokeDevice(id, now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.TokenHashForDevice(id); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("revoked: %v", err)
	}
}
