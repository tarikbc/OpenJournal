import Foundation

@testable import OpenJournalCore

/// Cross-check vectors produced by the Go generator in `spec/vectors`.
struct Vectors: Decodable {
    struct Blob: Decodable {
        let name: String
        let kindName: String
        let id: String
        let revision: UInt64
        let keyVersion: UInt32
        let key: Data
        let nonce: Data
        let plaintext: Data
        let expected: Data

        var kind: BlobKind { BlobKind(rawValue: kindName)! }

        private enum CodingKeys: String, CodingKey {
            case name, id, revision, keyVersion, key, nonce, plaintext, expected
            case kindName = "kind"
        }
    }

    struct Keyring: Decodable {
        let recovery: Data
        let journalKey: Data
        let keyVersion: UInt32
        let nonce: Data
        let expected: Data
    }

    struct Recovery: Decodable {
        let bytes: Data
        let text: String
    }

    let blobs: [Blob]
    let recovery: Recovery
    let keyrings: [Keyring]

    static func load() throws -> Vectors {
        // Tests/OpenJournalCoreTests/Vectors.swift -> repository root is four levels up from the folder.
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<4 { url.deleteLastPathComponent() }
        let data = try Data(contentsOf: url.appendingPathComponent("spec/vectors/vectors-v1.json"))
        return try JSONDecoder().decode(Vectors.self, from: data)
    }
}
