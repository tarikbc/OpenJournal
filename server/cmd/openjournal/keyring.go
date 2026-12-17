package main

import (
	"errors"
	"fmt"
	"io"

	"github.com/tarikbc/openjournal/server/internal/store"
)

// keyringReset deletes the keyring only while the server holds no entries and
// no attachments. It returns the exit code.
func keyringReset(st *store.Store, stdout, stderr io.Writer) int {
	err := st.ResetKeyringIfEmpty()
	switch {
	case err == nil:
		fmt.Fprintln(stdout, "keyring deleted: the next device to set up creates a new one")
		return 0
	case errors.Is(err, store.ErrNotFound):
		fmt.Fprintln(stdout, "no keyring stored: nothing to delete")
		return 0
	case errors.Is(err, store.ErrNotEmpty):
		fmt.Fprintln(stderr, "refused: the server holds entries or attachments, and they need the current journal key")
		return 1
	default:
		fmt.Fprintln(stderr, "keyring-reset:", err)
		return 1
	}
}
