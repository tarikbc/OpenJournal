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

type recoveryVector struct {
	Bytes string `json:"bytes"`
	Text  string `json:"text"`
}

// crc16 is CRC-16/CCITT-FALSE: poly 0x1021, init 0xFFFF, no reflection, xorout 0.
func crc16(data []byte) uint16 {
	crc := uint16(0xFFFF)
	for _, b := range data {
		crc ^= uint16(b) << 8
		for i := 0; i < 8; i++ {
			if crc&0x8000 != 0 {
				crc = crc<<1 ^ 0x1021
			} else {
				crc <<= 1
			}
		}
	}
	return crc
}

// recoveryText is key | CRC (BE) as Crockford Base32, MSB first, zero padded, groups of 5.
func recoveryText(key []byte) string {
	const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	crc := crc16(key)
	data := append(append([]byte{}, key...), byte(crc>>8), byte(crc))
	var bits []byte
	for _, b := range data {
		for i := 7; i >= 0; i-- {
			bits = append(bits, (b>>uint(i))&1)
		}
	}
	for len(bits)%5 != 0 {
		bits = append(bits, 0)
	}
	text := ""
	for i := 0; i < len(bits); i += 5 {
		if i > 0 && i%25 == 0 {
			text += "-"
		}
		v := 0
		for _, bit := range bits[i : i+5] {
			v = v<<1 | int(bit)
		}
		text += string(alphabet[v])
	}
	return text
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
	kn3 := seq(0xd0, 12)
	if crc16([]byte("123456789")) != 0x29B1 {
		panic("CRC-16/CCITT-FALSE check value mismatch")
	}
	out := struct {
		Blobs    []blobVector    `json:"blobs"`
		Recovery recoveryVector  `json:"recovery"`
		Keyrings []keyringVector `json:"keyrings"`
	}{
		Blobs: []blobVector{
			blob("entry", "entry", 3, 1, nonce, []byte(`{"hello":"world"}`)),
			blob("attachment", "attachment", 0, 1, nonce, attachment),
			// Multi-digit revision and a key version with four distinct bytes pin the number encodings.
			blob("entry-large", "entry", 1234567890123, 0x01020304, seq(0xc0, 12), []byte(`{"n":1234567890123}`)),
		},
		Recovery: recoveryVector{b64(recovery), recoveryText(recovery)},
		Keyrings: []keyringVector{
			{b64(recovery), b64(key), 1, b64(kn), b64(sealBlob(wrapKey, kn, key, 1, "keyring", "keyring", 1))},
			// Key version 3 pins revision = header key version = keyVersion.
			{b64(recovery), b64(key), 3, b64(kn3), b64(sealBlob(wrapKey, kn3, key, 3, "keyring", "keyring", 3))},
		},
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
