package store_test

import (
	"bytes"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

func TestKeyringCreateOnce(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if _, ok, err := st.GetKeyring(); err != nil || ok {
		t.Fatalf("empty store: ok=%v err=%v", ok, err)
	}
	k := store.Keyring{KeyVersion: 1, Wrapped: []byte{1, 2, 3}}
	if err := st.CreateKeyring(k, time.Now()); err != nil {
		t.Fatal(err)
	}
	got, ok, err := st.GetKeyring()
	if err != nil || !ok || got.KeyVersion != 1 || !bytes.Equal(got.Wrapped, k.Wrapped) {
		t.Fatalf("got %+v ok=%v err=%v", got, ok, err)
	}
	other := store.Keyring{KeyVersion: 1, Wrapped: []byte{9}}
	if err := st.CreateKeyring(other, time.Now()); !errors.Is(err, store.ErrExists) {
		t.Fatalf("second create: %v", err)
	}
	got, _, _ = st.GetKeyring()
	if !bytes.Equal(got.Wrapped, k.Wrapped) {
		t.Fatal("keyring was replaced")
	}
}

func TestResetKeyringIfEmpty(t *testing.T) {
	k := store.Keyring{KeyVersion: 1, Wrapped: []byte{1, 2, 3}}
	now := time.Now()

	st := openTemp(t)
	if err := st.ResetKeyringIfEmpty(); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("no keyring: %v", err)
	}
	if err := st.CreateKeyring(k, now); err != nil {
		t.Fatal(err)
	}
	if err := st.ResetKeyringIfEmpty(); err != nil {
		t.Fatalf("empty server: %v", err)
	}
	if _, ok, err := st.GetKeyring(); err != nil || ok {
		t.Fatalf("keyring still there: ok=%v err=%v", ok, err)
	}
	if err := st.CreateKeyring(k, now); err != nil {
		t.Fatalf("create after reset: %v", err)
	}

	// An entry needs the current journal key: refuse.
	if _, err := st.PutEntry("6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10", 1, []byte("x"), now); err != nil {
		t.Fatal(err)
	}
	if err := st.ResetKeyringIfEmpty(); !errors.Is(err, store.ErrNotEmpty) {
		t.Fatalf("with an entry: %v", err)
	}
	if _, ok, _ := st.GetKeyring(); !ok {
		t.Fatal("keyring deleted although an entry exists")
	}

	// An attachment alone also refuses.
	st2 := openTemp(t)
	if err := st2.CreateKeyring(k, now); err != nil {
		t.Fatal(err)
	}
	if err := st2.PutAttachment("7c9e6679-7425-40de-944b-e07fc1f90ae7", bytes.NewReader([]byte("a")), 10, now); err != nil {
		t.Fatal(err)
	}
	if err := st2.ResetKeyringIfEmpty(); !errors.Is(err, store.ErrNotEmpty) {
		t.Fatalf("with an attachment: %v", err)
	}
	if _, ok, _ := st2.GetKeyring(); !ok {
		t.Fatal("keyring deleted although an attachment exists")
	}
}
