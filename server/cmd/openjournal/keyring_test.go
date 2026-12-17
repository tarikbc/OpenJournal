package main

import (
	"bytes"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

func TestKeyringReset(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "t.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	run := func() (int, string, string) {
		var out, errOut bytes.Buffer
		code := keyringReset(st, &out, &errOut)
		return code, out.String(), errOut.String()
	}

	if code, out, _ := run(); code != 0 || !strings.Contains(out, "no keyring") {
		t.Fatalf("no keyring: %d %q", code, out)
	}
	if err := st.CreateKeyring(store.Keyring{KeyVersion: 1, Wrapped: []byte{1}}, time.Now()); err != nil {
		t.Fatal(err)
	}
	if code, out, _ := run(); code != 0 || !strings.Contains(out, "keyring deleted") {
		t.Fatalf("empty server: %d %q", code, out)
	}
	if err := st.CreateKeyring(store.Keyring{KeyVersion: 1, Wrapped: []byte{1}}, time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := st.PutEntry("6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10", 1, []byte("x"), time.Now()); err != nil {
		t.Fatal(err)
	}
	code, out, errOut := run()
	if code != 1 || out != "" || !strings.Contains(errOut, "refused") {
		t.Fatalf("with data: %d %q %q", code, out, errOut)
	}
	if _, ok, _ := st.GetKeyring(); !ok {
		t.Fatal("keyring deleted")
	}
}
