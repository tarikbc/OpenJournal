import CryptoKit
import Foundation
import Testing

@testable import OpenJournalCore

private let entryID = UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!

private func sampleEntry() -> Entry {
    Entry(
        id: entryID,
        day: "2026-12-17",
        timeZone: "Europe/London",
        createdAt: Date(timeIntervalSince1970: 1_797_516_309.125),
        updatedAt: Date(timeIntervalSince1970: 1_797_516_360.5),
        title: "River",
        body: "Walked along the river.",
        media: [
            MediaRef(link: .immich(assetId: "a1b2c3"), type: .photo, caption: "Sunset"),
            MediaRef(
                link: .pending(
                    PendingPhoto(
                        localIdentifier: "ABC-123/L0/001", sha1Base64: "qvTGHdzF6KLavt4PO0gs2a6pQ00=",
                        capturedAt: Date(timeIntervalSince1970: 1_797_515_880),
                        pixelWidth: 4032, pixelHeight: 3024)),
                type: .video, caption: nil),
        ],
        places: [
            Place(name: "River Walk", address: "1 River Rd", latitude: 51.5, longitude: -0.12, source: .search),
            Place(name: "Home", address: nil, latitude: 51.4, longitude: -0.1, source: .current),
        ],
        attachments: [AttachmentRef(id: UUID(), kind: "audio", fileName: "memo.m4a", byteCount: 2048)],
        extras: [Extra(kind: "weather", text: "Clear, 21 C")],
        source: "iphone")
}

private func json(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

@Test func payloadRoundTrip() throws {
    let payload = EntryPayload.entry(sampleEntry())
    let data = try JournalJSON.encode(payload)
    let back = try JournalJSON.decode(EntryPayload.self, from: data)
    #expect(back == payload)
}

@Test func encodingIsStable() throws {
    let payload = EntryPayload.entry(sampleEntry())
    let a = try JournalJSON.encode(payload)
    let b = try JournalJSON.encode(payload)
    #expect(a == b)
    let text = json(a)
    #expect(text.hasPrefix(#"{"entry":{"attachments":["#))
    #expect(text.hasSuffix(#","type":"entry"}"#))
    #expect(text.contains(#""schemaVersion":1"#))
    #expect(!text.contains("null"))
    #expect(!text.contains("conflictOf"))  // omitted when nil
    // Entry id is lowercase even though UUID's default encoding is uppercase.
    #expect(text.contains(#""id":"3f2504e0-4f89-41d3-9a0c-0305e82c3301""#))
}

@Test func conflictOfIsLowercaseAndRoundTrips() throws {
    var entry = sampleEntry()
    entry.conflictOf = UUID(uuidString: "9B2C4D6E-8F10-4A12-B345-6789ABCDEF01")!
    let data = try JournalJSON.encode(EntryPayload.entry(entry))
    #expect(json(data).contains(#""conflictOf":"9b2c4d6e-8f10-4a12-b345-6789abcdef01""#))
    #expect(try JournalJSON.decode(EntryPayload.self, from: data) == .entry(entry))
    #expect(entry.schemaVersion == 1)

    let upper = json(data).replacingOccurrences(
        of: "9b2c4d6e-8f10-4a12-b345-6789abcdef01", with: "9B2C4D6E-8F10-4A12-B345-6789ABCDEF01")
    #expect(try JournalJSON.decode(EntryPayload.self, from: Data(upper.utf8)) == .entry(entry))

    // Like the other optional fields, a null reads as nil.
    let null = json(data).replacingOccurrences(of: #""9b2c4d6e-8f10-4a12-b345-6789abcdef01""#, with: "null")
    entry.conflictOf = nil
    #expect(try JournalJSON.decode(EntryPayload.self, from: Data(null.utf8)) == .entry(entry))

    let bad = json(data).replacingOccurrences(of: "9b2c4d6e-8f10-4a12-b345-6789abcdef01", with: "nope")
    #expect(throws: DecodingError.self) { try JournalJSON.decode(EntryPayload.self, from: Data(bad.utf8)) }
}

@Test func deletedPayloadShape() throws {
    let payload = EntryPayload.deleted(id: entryID, deletedAt: Date(timeIntervalSince1970: 1_797_519_600))
    let text = json(try JournalJSON.encode(payload))
    let example =
        #"{"deletedAt":"2026-12-17T15:00:00.000Z","id":"3f2504e0-4f89-41d3-9a0c-0305e82c3301","type":"deleted"}"#
    #expect(text == example)
    // The example in the spec must be this exact string.
    let spec = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("spec/FORMAT.md")
    #expect(try String(contentsOf: spec, encoding: .utf8).contains(example))
}

@Test func datesHaveMilliseconds() throws {
    let date = Date(timeIntervalSince1970: 1_797_516_309.123)
    let text = json(try JournalJSON.encode(EntryPayload.deleted(id: entryID, deletedAt: date)))
    #expect(text.contains(#""deletedAt":"2026-12-17T14:05:09.123Z""#))
}

@Test func decodingAcceptsUppercaseIDsAndPlainSeconds() throws {
    let text =
        #"{"deletedAt":"2026-12-17T15:00:00Z","id":"3F2504E0-4F89-41D3-9A0C-0305E82C3301","type":"deleted"}"#
    let back = try JournalJSON.decode(EntryPayload.self, from: Data(text.utf8))
    #expect(back == .deleted(id: entryID, deletedAt: Date(timeIntervalSince1970: 1_797_519_600)))
}

private func specEntryExample() throws -> String {
    let spec = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("spec/FORMAT.md")
    let text = try String(contentsOf: spec, encoding: .utf8)
    let line = text.split(separator: "\n").first { $0.hasPrefix(#"{"entry":"#) }
    return try #require(line).description
}

@Test func unsupportedSchemaVersionThrows() throws {
    let v2 = try specEntryExample().replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":2,"mood":"happy""#)
    #expect(throws: EntryDecodingError.unsupportedSchemaVersion(2)) {
        try JournalJSON.decode(EntryPayload.self, from: Data(v2.utf8))
    }
}

@Test func specExampleDecodesToExpectedEntry() throws {
    let decoded = try JournalJSON.decode(EntryPayload.self, from: Data(try specEntryExample().utf8))
    let expected = Entry(
        id: entryID, day: "2026-12-17", timeZone: "Europe/London",
        createdAt: Date(timeIntervalSince1970: 1_797_516_309.123),
        updatedAt: Date(timeIntervalSince1970: 1_797_516_360),
        title: "River", body: "Walked along the river.",
        media: [
            MediaRef(link: .immich(assetId: "a1b2c3"), type: .photo, caption: "Sunset"),
            MediaRef(
                link: .pending(
                    PendingPhoto(
                        localIdentifier: "ABC-123/L0/001", sha1Base64: "qvTGHdzF6KLavt4PO0gs2a6pQ00=",
                        capturedAt: Date(timeIntervalSince1970: 1_797_515_880), pixelWidth: 4032, pixelHeight: 3024)),
                type: .video),
        ],
        places: [Place(name: "River Walk", address: "1 River Rd", latitude: 51.5, longitude: -0.12, source: .search)],
        attachments: [
            AttachmentRef(
                id: UUID(uuidString: "7c9e6679-7425-40de-944b-e07fc1f90ae7")!, kind: "audio", fileName: "memo.m4a",
                byteCount: 2048)
        ],
        extras: [Extra(kind: "weather", text: "Clear, 21 C")], source: "iphone",
        conflictOf: UUID(uuidString: "9b2c4d6e-8f10-4a12-b345-6789abcdef01")!)
    #expect(decoded == .entry(expected))
    // The example is exactly what the encoder writes.
    #expect(json(try JournalJSON.encode(EntryPayload.entry(expected))) == (try specEntryExample()))
}

@Test func millisecondDatesRoundTripExactly() throws {
    let date = Date(timeIntervalSince1970: 1_797_516_309.123)
    let data = try JournalJSON.encode(EntryPayload.deleted(id: entryID, deletedAt: date))
    #expect(json(data).contains(".123Z"))
    let back = try JournalJSON.decode(EntryPayload.self, from: data)
    #expect(back == .deleted(id: entryID, deletedAt: Date(timeIntervalSince1970: 1_797_516_309.123)))
}

@Test func nonFiniteDateFailsToEncode() {
    let bad = EntryPayload.deleted(id: entryID, deletedAt: Date(timeIntervalSince1970: .infinity))
    #expect(throws: EncodingError.self) { try JournalJSON.encode(bad) }
}

@Test func contentHashIgnoresSealAndRevision() throws {
    let key = JournalKey.generate()
    let payload = EntryPayload.entry(sampleEntry())
    let hash = try payload.contentHash(key: key)
    #expect(Data(base64Encoded: hash)?.count == 32)
    // The same content sealed twice, at other revisions, opens to the same hash.
    let one = try EntryCipher.seal(payload, id: entryID, revision: 1, key: key)
    let five = try EntryCipher.seal(payload, id: entryID, revision: 5, key: key)
    #expect(one != five)
    #expect(try EntryCipher.open(one, id: entryID, revision: 1, key: key).contentHash(key: key) == hash)
    #expect(try EntryCipher.open(five, id: entryID, revision: 5, key: key).contentHash(key: key) == hash)
    // Any change of content changes it.
    var edited = sampleEntry()
    edited.body += "!"
    #expect(try EntryPayload.entry(edited).contentHash(key: key) != hash)
    #expect(try EntryPayload.deleted(id: entryID, deletedAt: edited.updatedAt).contentHash(key: key) != hash)
}

@Test func contentHashIsKeyed() throws {
    let payload = EntryPayload.deleted(id: entryID, deletedAt: sampleEntry().updatedAt)
    let one = try JournalKey(rawRepresentation: Data(repeating: 1, count: 32), keyVersion: 1)
    let two = try JournalKey(rawRepresentation: Data(repeating: 2, count: 32), keyVersion: 1)
    let hash = try payload.contentHash(key: one)
    // The same key gives the same hash; another key gives another one.
    #expect(try payload.contentHash(key: one) == hash)
    #expect(try payload.contentHash(key: two) != hash)
    // A guessable payload (a deletion) does not give its plain SHA-256: the hash needs the journal key.
    let canonical = try JournalJSON.encode(payload)
    #expect(hash != Data(SHA256.hash(data: canonical)).base64EncodedString())
    // HMAC-SHA256 over the canonical JSON, with a key made by HKDF-SHA256 (no salt,
    // info "openjournal-content-hash", 32 bytes) from the journal key.
    let hashKey = HKDF<SHA256>.deriveKey(
        inputKeyMaterial: one.symmetricKey, info: Data("openjournal-content-hash".utf8), outputByteCount: 32)
    let expected = Data(HMAC<SHA256>.authenticationCode(for: canonical, using: hashKey)).base64EncodedString()
    #expect(hash == expected)
}
