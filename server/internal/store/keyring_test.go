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
