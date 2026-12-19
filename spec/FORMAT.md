# OpenJournal wire format, version 1

This document is the contract between the server, the iPhone app and the Mac tool.
The server stores only opaque sealed blobs. It never sees plaintext.

## 1. Sealed blob

```
"OJ" (0x4F 0x4A) | format version 0x01 | key version (UInt32 big-endian) | AES-GCM combined box
```

- The header is 7 bytes: 2 magic bytes, 1 format byte, 4 key-version bytes.
- The AES-GCM combined box is: 12-byte nonce | ciphertext | 16-byte tag.
- Cipher: AES-256-GCM.

### AAD

AAD = the 7 header bytes | UTF-8 of `openjournal/v1/<kind>/<id>/<revision>`

- `kind` is one of `entry`, `attachment`, `keyring`. The kind `templates` (id `templates`, revision `0`) is local to the iPhone and is never sent to the server.
- `id` is the lowercase UUID, or the literal `keyring` for the keyring.
- `revision` is in decimal. Entries use the entry revision. Attachments use `0`. The keyring uses its key version.
- The AAD covers the header bytes as written, so a reader takes the key version from the blob header, not from elsewhere.
- A reader checks the header first: wrong magic, a format byte other than `0x01`, or fewer than 7 + 12 + 16 = 35 bytes are format errors (this includes reading the key version alone), before any decryption.

### Recovery wrap key

```
HKDF-SHA256(IKM = 32 recovery bytes,
            salt = UTF-8 "openjournal-recovery-v1",
            info = UTF-8 "keyring-wrap",
            length = 32 bytes)
```

### Recovery key text

The owner writes down 32 random recovery bytes as text.

- Bytes: the 32 key bytes, then a 2-byte checksum (big-endian). That is 34 bytes (272 bits).
- Checksum: CRC-16/CCITT-FALSE over the 32 key bytes. Polynomial 0x1021, init 0xFFFF, no input or output reflection, xorout 0x0000.
  Check value: the CRC of ASCII `123456789` is 0x29B1.
- Alphabet: Crockford Base32, `0123456789ABCDEFGHJKMNPQRSTVWXYZ`, no `=` padding.
  Bit order is most significant bit first, as in RFC 4648 base32, but with this alphabet. This gives 55 symbols (275 bits).
- The last symbol holds 2 data bits and 3 padding bits. The padding bits must be zero.
- Display: groups of 5 symbols joined by `-` (11 groups).
- Parsing: uppercase the text. Ignore whitespace (any Unicode whitespace, including `\r\n` and no-break space) and dashes.
  Read `O` as `0`, and `I` and `L` as `1`. Any other character outside the alphabet (for example `U`) is an invalid character.
  A length other than 55 is an invalid length. Non-zero padding bits or a wrong checksum is a checksum mismatch,
  which the app reports as a typo, never as a wrong key.
- Guarantee: a CRC-16 detects every burst error of 16 bits or fewer. So every single-symbol change (5 bits)
  and every adjacent transposition (10 bits) is reported as a checksum mismatch.
- Vectors: `recovery` in `vectors-v1.json` holds the bytes 0x20..0x3f and their text. `keyrings` holds the keyring wraps
  for key versions 1 and 3.

### Keyring wrap

The keyring blob holds the 32 journal-key bytes, sealed with the recovery wrap key (not the journal key).
`kind` is `keyring`, `id` is the literal `keyring`, and `revision` is the journal key version being wrapped.
The header key-version field is the same journal key version.
The keyring JSON is `{"keyVersion":1,"wrapped":"<standard base64 of the blob>"}`. A reader checks that the header version equals `keyVersion` and that the plaintext is 32 bytes.

### Test vectors

`spec/vectors/gen` (Go, standard library only) writes `spec/vectors/vectors-v1.json`. The Swift tests check their output against it.
Run `cd spec/vectors && go run ./gen > vectors-v1.json` to regenerate. Byte fields are standard base64.
Vectors: `entry` (revision 3), `attachment` (revision 0, 1000 bytes of 0x42), `entry-large` (revision 1234567890123,
key version 0x01020304, nonce 0xc0..0xcb, plaintext `{"n":1234567890123}`; it pins the decimal revision in the AAD
and the big-endian key version in the header), the keyring wraps (key versions 1 and 3), and the recovery key text.
Blob vectors use key bytes 0x00..0x1f.

## 2. Payload JSON

The plaintext of an entry blob is one `EntryPayload` JSON document (UTF-8).

- Keys are sorted by Unicode code point. Slashes are not escaped.
- Optional values that are nil are omitted. `null` is never written.
- Dates are ISO 8601 in UTC with exactly three fractional digits and `Z`, for example `2026-12-17T14:05:09.123Z`.
  Encoding rounds sub-millisecond precision to the nearest millisecond. Decoding accepts dates with or without fractional seconds.
- Every UUID is written as a lowercase canonical string. Decoding accepts either case.
- `schemaVersion` is always written. Its value is `1`.
- Reader rule: a reader must refuse a payload whose `schemaVersion` is not one it knows, and must never rewrite it
  (unknown fields would be lost). The Swift model throws `EntryDecodingError.unsupportedSchemaVersion`.
- `media`, `places`, `attachments` and `extras` are always written (possibly empty) and are required on decode.
- Unknown `type`, `kind` or enum values (`MediaType`, `PlaceSource`, payload `type`, media link `kind`) are rejected.
- Decoded dates are canonical: built from integer milliseconds, so a date with at most millisecond precision round-trips with equality.
  Encoding a non-finite or out-of-range date (outside years 0001 to 9999) is an error.
- `day` is `YYYY-MM-DD`. `timeZone` is an IANA identifier.

### Entry

```json
{"entry":{"attachments":[{"byteCount":2048,"fileName":"memo.m4a","id":"7c9e6679-7425-40de-944b-e07fc1f90ae7","kind":"audio"}],"body":"Walked along the river.","conflictOf":"9b2c4d6e-8f10-4a12-b345-6789abcdef01","createdAt":"2026-12-17T14:05:09.123Z","day":"2026-12-17","extras":[{"kind":"weather","text":"Clear, 21 C"}],"id":"3f2504e0-4f89-41d3-9a0c-0305e82c3301","media":[{"caption":"Sunset","link":{"assetId":"a1b2c3","kind":"immich"},"type":"photo"},{"link":{"capturedAt":"2026-12-17T13:58:00.000Z","kind":"pending","localIdentifier":"ABC-123/L0/001","pixelHeight":3024,"pixelWidth":4032,"sha1Base64":"qvTGHdzF6KLavt4PO0gs2a6pQ00="},"type":"video"}],"places":[{"address":"1 River Rd","latitude":51.5,"longitude":-0.12,"name":"River Walk","source":"search"}],"schemaVersion":1,"timeZone":"Europe/London","title":"River","updatedAt":"2026-12-17T14:06:00.000Z"},"type":"entry"}
```

Fields:

| Field | Type | Notes |
|---|---|---|
| `id` | UUID | Same as the entry id on the server. Random, except for imported entries (see Imported entries). |
| `day` | string | `YYYY-MM-DD` in `timeZone`. |
| `timeZone` | string | IANA id. |
| `createdAt`, `updatedAt` | date | |
| `title` | string | Optional. |
| `body` | string | Markdown. Lines are kept as written: a single newline is a line break, and a reader must not join two lines into one paragraph. An empty line separates paragraphs. |
| `media` | array of MediaRef | |
| `places` | array of Place | |
| `attachments` | array of AttachmentRef | |
| `extras` | array of Extra | |
| `source` | string | Optional. `apple-journal:<entry file>` marks an entry made by the Apple Journal import; clients show it as Imported. The import derives its entry and attachment ids from the journal key (see the import tool's README); no new field, `schemaVersion` stays 1. Imports always set `source`; entries written in the app have none. |
| `conflictOf` | UUID | Optional. Set on the copy that a client keeps after a sync conflict: the id of the entry it conflicted with. Omitted when nil. |
| `schemaVersion` | integer | Always `1`. |

`MediaRef`: `{"caption":…,"link":{…},"type":"photo|video|livePhoto"}`. `caption` is omitted when nil.

`MediaLink` is one of:

- `{"assetId":"…","kind":"immich"}`
- `{"capturedAt":"…","kind":"pending","localIdentifier":"…","pixelHeight":N,"pixelWidth":N,"sha1Base64":"…"}`

`Place`: `{"address":…,"latitude":N,"longitude":N,"name":"…","source":"current|search|photo|migration"}`. `address` is omitted when nil.

`AttachmentRef`: `{"byteCount":N,"fileName":"…","id":"<uuid>","kind":"…"}`.

`Extra`: `{"kind":"…","text":"…"}`.

### Imported entries

The Apple Journal import (`openjournal-migrate import`) writes ordinary version 1 entries:

- `source` is `apple-journal:<entry file>`, for example `apple-journal:Entries/2026-03-02_River_walk.html`.
  The entry file is in its NFC form (Unicode canonical composition), as for the ids below.
- The entry id and the ids of its attachments are derived, not random, so a rerun or a lost import state never makes a duplicate:

  ```
  id key = HKDF-SHA256(IKM = the 32 journal-key bytes, no salt, info = UTF-8 "openjournal-import-id", length = 32 bytes)
  id     = HMAC-SHA256(id key, UTF-8 of the NFC form of "entry|<entry file>" or "attachment|<entry file>|<asset id>"),
           first 16 bytes, version nibble set to 8 and variant bits to 10 (a version 8 UUID, RFC 9562)
  ```

  NFC, because a copy or a new extraction of the export can spell a file name in another Unicode normal form
  (the Apple Journal export has NFD names): the two spellings must give one id.

  Because the ids come from the journal key, the import must never run again after the journal key changed
  (a keyring reset and a new journal): every entry would get a new id and be stored a second time, next to
  the old entries, which no longer open. For the same reason it must run from one export only: a new export
  can name an entry file differently, and another name gives another id.

  Vectors (journal-key bytes 0x00..0x1f): `entry|Entries/2026-03-02_River_walk.html` gives
  `afe12003-a4be-8b53-a81e-9407d30310d9`; `attachment|Entries/2026-03-03_Quarta.html|AUDIO-0001` gives
  `1a101c33-7ab4-8288-b01c-ebe156b1b69e`.
- An attachment's `fileName` is the export file name in its NFC form.
- Places from maps have `source` `migration`. Workouts, activities, music, contacts and states of mind become `extras`
  of kind `workout`, `activity`, `music`, `contact` and `mood`, with a one-line `text`. Audio becomes attachments of kind `audio`.
- The app adds extras of kind `sleep`, `stress`, `steps`, `workout` and `event` only when the user taps them in the editor's Your day card (`stress` with "Add to entry" in the stress tile's sheet), with a one-line `text` whose parts are joined with " · " (`workout` in the import's order). Kind `heart` exists only in entries written before the stress estimate.

### Places from Google location history

`openjournal-migrate places` adds `Place`s with `source` `migration` (no new value) to entries that have no places.
It changes only `places`, and `updatedAt` as any edit does; `createdAt`, `day`, `source`, title, body and media stay
the same.

### Deleted

A delete is a new revision whose payload is a tombstone:

```json
{"deletedAt":"2026-12-17T15:00:00.000Z","id":"3f2504e0-4f89-41d3-9a0c-0305e82c3301","type":"deleted"}
```

## 3. Server API

Base path `/v1`. All bodies are JSON (UTF-8) except attachments. Byte arrays (`blob`, `wrapped`) are base64 strings (standard alphabet, with `=` padding).

Every `/v1/` path needs `Authorization: Bearer <token>`, except `GET /v1/health`, `POST /v1/pair` and `POST /v1/proof`.
A missing or unknown token gives `401 {"error":"unauthorized"}`.

Errors from the handlers are `{"error":"<code>"}` with these codes:
`bad_request` (400), `unauthorized` (401), `invalid_invite` (403), `not_found` (404), `conflict` (409), `exists` (409),
`too_large` (413), `pairing_locked` (429), `rate_limited` (429), `internal` (500).

Two cases are not JSON. An unregistered path gives text/plain `404 page not found`.
A registered path with the wrong method gives text/plain `405 Method Not Allowed`.
Both also apply to authenticated `/v1/*` requests (they reach the router after auth). Clients must not parse these as JSON.

A token that was revoked gets `401 unauthorized`, the same as an unknown token.

Ids in paths are lowercase canonical UUIDs. Any other form gives `400 bad_request`.

Limits: JSON bodies are limited to 2 MiB (413 `too_large`). An entry blob is at most 1 MiB (413 `too_large`).
An attachment is at most 50 MiB (413 `too_large`). The pair body is limited to 4096 bytes. A larger pair body gives `400 bad_request` (not 413).

### GET /v1/health

No auth. `200 {"ok":true,"version":"<server version>"}`.

### POST /v1/pair

No auth. Request: `{"code":"<invite code>","deviceName":"<name>"}`.
The name is trimmed. It must be 1 to 64 characters with no control characters, else `400 bad_request`.
Success: `201 {"deviceId":"…","token":"…"}`. `deviceId` is 32 lowercase hex characters (not a UUID). Invite codes ignore case, `-` and spaces.
Wrong, used or expired code: `403 invalid_invite`.
After 10 failed attempts in one hour: `429 pairing_locked`. A new CLI invite clears the lock.
An invite is single-use and valid for 24 hours.

### POST /v1/proof

No auth. A paired device uses it to check that a host is its own server before it sends its token there (the app's
home address can be plain HTTP on the local network, where a `.local` name can be spoofed). The device must not send
`Authorization` with this request.

Only the server's home listener gives proofs: a second listener at `OPENJOURNAL_HOME_LISTEN` (for example `:8097`),
published on the home LAN only. On the main listener (`OPENJOURNAL_LISTEN`, behind the away address) this route answers
every request exactly as it answers an unknown device: `404 not_found`, counted toward the same failure limit (below),
so a paired device cannot be told from an unknown one there. Without `OPENJOURNAL_HOME_LISTEN`, no listener gives
proofs, and the app stays on its away address. The reason: `host` in the proof comes from the `Host` header, which the
client chooses. If the main listener gave proofs, anyone who can reach the away address could relay a proof request
under the home name, answer for a fake home address on a network they control, and receive the token the device then
sends "home". A relay through the away address therefore gets no proof. The server knows which listener a request
reached from the listening socket alone, never from the `Host` header, other headers or the remote address. A proxy
for the away address must never forward to the home listener. Every other route answers the same on both listeners.

Request: `{"deviceId":"<32 lowercase hex>","nonce":"<32 lowercase hex>"}`. The device makes the nonce from 16 random
bytes for each check.
Success: `200 {"proof":"<base64>"}`, where proof is
`HMAC-SHA256(key = SHA-256(UTF-8 token), message = "openjournal-proof-v1|" + host + "|" + nonce + "|" + deviceId)`.
The key is the token hash the server stored at pairing; the device computes it from the token it holds, and compares
the proof in constant time. `host` binds the proof to the address the device asked: the server uses its `Host`
header, lowercased, without the scheme's default port (`:80`, or `:443` over TLS); the device uses its home address
the same way (lowercase host, IPv6 in brackets, port unless it is the default), for example `homeserver.local:8097`.
A proof made under another name (for example after a redirect) never verifies.
The device follows no redirect for this request and accepts an answer only from the exact URL it asked.
Only a valid proof makes a host usable; any other answer, or none, means "not my server".
Every request that carries the token (or the Immich API key) refuses redirects to another scheme, host or port, so
the credential never follows a redirect off the address it was meant for.
An unknown or revoked device, any malformed request (not JSON, a missing field, a wrong length or case, a body
over 1024 bytes), and any request on the main listener give the same `404 not_found`, with no detail.
Only failed proof requests (the `404` cases) count toward a limit: each client (an IPv4 address, or an IPv6 `/64`)
may fail 30 times in a minute; after that, every proof request from it gets `429 rate_limited` until its minute ends.
Good proofs never count, so devices behind one proxy address do not use up each other's budget. The server tracks at
most 4096 clients; when that is full and no client's minute has ended, new clients get `429 rate_limited`. Both
listeners share this one limit. The pairing lock does not apply.
The database, its snapshots and its backups are secrets: a stored token hash is the proof key, so anyone who holds
one can pass the proof for that device (and then receive its token in cleartext on a spoofed home address). After a
leak of any of them, revoke the devices and pair them again.
Residual risk: over plain HTTP the proof cannot be bound to the connection, so a fake host that can reach the real
server's home listener could relay the nonce to it and pass the answer back. The home listener must therefore be
reachable only from the home LAN. This does not depend on who can reach the away address: it gives no proofs.
Put plainly: every device that can reach the home listener (any device on the LAN, a VPN peer with LAN access, another
container on the server's Docker network) can get a valid proof for any host name it chooses, so the whole LAN must be
trusted.

Pairings live in the server database. A server restored from a snapshot drops every pairing made after that snapshot:
those devices get `401 unauthorized` and must pair again with a new invite. The device keeps its local entries; the
re-pair flow in the app that keeps them comes in a later plan.

### GET /v1/keyring

`200 {"keyVersion":N,"wrapped":"<base64 sealed blob>"}`, or `404 not_found` if no keyring exists.

### PUT /v1/keyring

Request: `{"keyVersion":N,"wrapped":"<base64>"}`. `keyVersion` must fit in a UInt32. `keyVersion` must be at least 1 and `wrapped` must not be empty, else `400 bad_request`.
Create-once. Success: `201` with the same body. If a keyring exists: `409 exists`.

### PUT /v1/entries/{id}

Request: `{"revision":N,"blob":"<base64 sealed blob>"}`. `revision` must be at least 1 and `blob` must not be empty, else `400 bad_request`.
Revision rule: `revision` must be greater than the current revision. A new id may start at any revision of 1 or more.
Clients send base revision + 1, for normal edits and for the re-push after a restore (see "Feed id"). The server also
accepts a higher revision: it checks only "greater than the current revision".
Success: `200 {"feedId":"<32 hex>","revision":N,"seq":S}`. `seq` is the new change sequence number.
This `seq` is not a cursor: rows with a lower `seq` can exist that the client has not pulled yet. Clients advance their
cursor only from `GET /v1/changes`.
Retry: if `revision` equals the current revision and `blob` is byte-identical to the stored blob, the request is a
retry after a lost response. The server changes nothing and returns `200` with the stored `revision`, `seq` and `feedId`.
A sealed blob has a random nonce, so only a retry sends the same blob again.
Wrong revision (lower, or equal with a different blob): `409 {"error":"conflict","currentRevision":M}` (M is 0 for an unknown id).
Blob over 1 MiB: `413 too_large`.

### GET /v1/changes?since=S&limit=L

Change feed. It returns the latest version of each entry with `seq > since`, ordered by `seq`.
`since` defaults to 0. A value that is not a decimal integer, or is out of range (below 0 or above 2^63 - 1), gives `400 bad_request`.
`limit` defaults to 200. A value above 1000 is capped to 1000. A value that is not a decimal integer, or is out of range
(below 1 or above 2^63 - 1), gives `400 bad_request`.
A page holds at most 8 MiB of blob bytes. A page always has at least one row when any row exists.
Response: `200 {"changes":[{"id":"…","revision":N,"seq":S,"blob":"<base64>"}],"cursor":C,"feedId":"<32 hex>","more":bool}`.
`cursor` is the `seq` of the last returned row, or `since` when the page is empty.
When `more` is true, the client requests again with `since=cursor`.

### Feed id

`GET /v1/changes` and `PUT /v1/entries/{id}` return `feedId`: 32 lowercase hex characters that name this change feed.
The server makes it once, for a new database. Every nightly snapshot has no feed id: when a server opens a restored snapshot it makes a new random one, every time, so a server that was
restored from any snapshot (even the same one twice, or reset) returns a feed id that no client has stored. After a restore the server's `seq`
values go back, so a stored cursor is no longer valid, and entries saved after the snapshot are missing on the server.

Client rule: the client stores the feed id together with its cursor.
If `feedId` differs from the one the client stored, the server was restored or reset. A client that has stored no feed
id yet is on its first sync: that is not a restore, and if the feed id changes between pages it only pulls again from 0.
On a restore the client sets the cursor to 0 and pulls everything. Then it marks every local entry that the server
lacks (base revision 0) or holds at a lower revision (base revision = the server's revision) to be pushed, and pushes
them by the normal rule: base revision + 1.
Ancestry rule: a restored server can hold a version that this device never saw: another device's edit that reached the
server only after the restore, made before or after it. Device clocks cannot tell such an edit from an old version, so
the client decides by content. It keeps, for each entry, the content hashes of the versions it has held: saved locally
or pulled, the most recent 64. A content hash is HMAC-SHA256 of the canonical plaintext payload JSON, base64, with a key
made from the journal key by HKDF-SHA256 (no salt, info `openjournal-content-hash`, 32 bytes). Without the journal key
a stored hash tells nothing about the content. When the server holds a lower
revision than the local copy, or one at or below the base of a local edit, the client:
- adopts it when its content equals the local content (stores it at its revision; no copy, no push);
- pushes the local version again only when its content is one of the known hashes (an older version of its own);
- otherwise keeps both (the local version becomes a conflict copy) and pushes nothing over it. A server version that
  does not open is never pushed over either.
The client stores the new feed id once this re-push is recorded (the marked entries are saved as waiting to be pushed),
so a push that fails is sent by a later sync. If the feed id changes between two pages of one pull, the client starts
the pull again from 0 (the Swift client throws `OpenJournalAPIError.feedChanged` for this). If a `PUT` answers with
another feed id than the client's last pull, the server was restored meanwhile: the client stops pushing, and its next
sync handles the restore first.
Accepted duplicate: a device that holds an older copy of an entry the server lost can get the re-pushed version at a
revision that is not above its own copy's, with content it never held. It then keeps both, and its older copy becomes
a conflict copy.

### PUT /v1/attachments/{id}

Body: the raw sealed attachment bytes (the content type is not checked). Create-once.
Success: `201` with an empty body. Existing id: `409 exists`. Over 50 MiB: `413 too_large`. Empty body: `400 bad_request`.
Retry: attachment ids are random UUIDs, or ids that the Apple Journal import derives from the journal key, the entry
file and the asset id (section 2, Imported entries). Either way an id names one attachment only, and the server stores
an attachment only when the whole body arrived. So `409 exists` on a retry of an upload with the same id means that the
attachment is already stored (for a derived id, by an earlier import run). The import still reads such an attachment
back and compares it with the file it would store: an audio file that changed after an earlier run has the same derived
id, the stored attachment keeps the earlier bytes, and the import then reports the entry and does not store it.

### GET /v1/attachments/{id}

`200` with `Content-Type: application/octet-stream`, `Content-Length` and the raw sealed bytes. Unknown id: `404 not_found`.
