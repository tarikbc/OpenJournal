// Command gen writes the OpenJournal cross-check test vectors (JSON) to stdout.
// It is an independent implementation of spec/FORMAT.md section 1, used to
// check the Swift code. Standard library only.
package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
)

const entryID = "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"

func seq(start byte, n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = start + byte(i)
	}
	return b
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func b64(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

type blobVector struct {
	Name       string `json:"name"`
	Kind       string `json:"kind"`
	ID         string `json:"id"`
	Revision   uint64 `json:"revision"`
	KeyVersion uint32 `json:"keyVersion"`
	Key        string `json:"key"`
	Nonce      string `json:"nonce"`
	Plaintext  string `json:"plaintext"`
	Expected   string `json:"expected"`
}

type keyringVector struct {
	Recovery   string `json:"recovery"`
	JournalKey string `json:"journalKey"`
	KeyVersion uint32 `json:"keyVersion"`
	Nonce      string `json:"nonce"`
	Expected   string `json:"expected"`
}

func main() {
	key := seq(0x00, 32)
	nonce := seq(0xa0, 12)

	blob := func(name, kind string, revision uint64, keyVersion uint32, nonce, plaintext []byte) blobVector {
		return blobVector{name, kind, entryID, revision, keyVersion, b64(key), b64(nonce), b64(plaintext),
			b64(sealBlob(key, nonce, plaintext, keyVersion, kind, entryID, revision))}
	}
	attachment := make([]byte, 1000)
	for i := range attachment {
		attachment[i] = 0x42
	}

	recovery := seq(0x20, 32)
	wrapKey, err := hkdf.Key(sha256.New, recovery, []byte("openjournal-recovery-v1"), "keyring-wrap", 32)
	check(err)
	kn := seq(0xb0, 12)
	out := struct {
		Blobs   []blobVector  `json:"blobs"`
		Keyring keyringVector `json:"keyring"`
	}{
		Blobs: []blobVector{
			blob("entry", "entry", 3, 1, nonce, []byte(`{"hello":"world"}`)),
			blob("attachment", "attachment", 0, 1, nonce, attachment),
			// Multi-digit revision and a key version with four distinct bytes pin the number encodings.
			blob("entry-large", "entry", 1234567890123, 0x01020304, seq(0xc0, 12), []byte(`{"n":1234567890123}`)),
		},
		Keyring: keyringVector{b64(recovery), b64(key), 1, b64(kn),
			b64(sealBlob(wrapKey, kn, key, 1, "keyring", "keyring", 1))},
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	check(enc.Encode(out))
}

// sealBlob builds: "OJ" | 0x01 | keyVersion (BE) | nonce | ciphertext | tag,
// with AAD = header | "openjournal/v1/<kind>/<id>/<revision>".
func sealBlob(key, nonce, plaintext []byte, keyVersion uint32, kind, id string, revision uint64) []byte {
	header := []byte{'O', 'J', 0x01, 0, 0, 0, 0}
	binary.BigEndian.PutUint32(header[3:], keyVersion)
	aad := append(append([]byte{}, header...), []byte(fmt.Sprintf("openjournal/v1/%s/%s/%d", kind, id, revision))...)
	block, err := aes.NewCipher(key)
	check(err)
	gcm, err := cipher.NewGCM(block)
	check(err)
	// Seal appends ciphertext|tag after header|nonce.
	return gcm.Seal(append(header, nonce...), nonce, plaintext, aad)
}
