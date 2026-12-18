import Darwin
import Foundation

/// A file of the out folder that cannot be read or written. The case holds only the file's
/// name in the out folder (for example `import-state.json`), never a path.
public enum ImportFileError: Error, Equatable, Sendable {
    /// The file cannot be read, does not decode, or is of another schema.
    case damaged(String)
    /// The file cannot be written.
    case cannotWrite(String)
}

/// `<out>/import-state.json`: what earlier commit runs stored, so a rerun never duplicates or
/// overwrites. It is saved after every upload and every entry.
///
/// It holds entry file names, Immich ids and the unkeyed change hashes (`ImportHash`) of the
/// imported entries, so it lives only in the out folder (mode 600) and is never printed or sent:
/// `description`, `debugDescription` and `dump` show counts only.
public struct ImportState: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public static let schema = 1

    /// The OpenJournal server the entries were stored on (`MatchOptions.serverKey` form).
    public var server: String
    /// The server's feed id at the last commit run (nil before the first one). Another feed id
    /// means the server was restored or reset since: see `Importer`.
    public var feedId: String?
    /// Entry file (NFC form) → what the import stored for it.
    public var entries: [String: Record]
    /// `AssetRef.key` → the Immich id of an asset the import uploaded.
    public var immichUploads: [String: String]
    /// `AssetRef.key` → the Immich id of a duplicate in the Immich trash that an upload got. Not
    /// linked; a rerun looks it up first. The key leaves this map once resolved: restored (moved
    /// to `immichUploads`) or purged (uploaded again). A key is in at most one of the three maps.
    public var trashedDuplicates: [String: String]
    /// `AssetRef.key` → the Immich id of a duplicate the upload key cannot read (Immich's Locked
    /// Folder): a recorded duplicate that a lookup did not find, and that Immich gave again, with
    /// the same id, when the file was uploaded again. Not linked, and never uploaded again (that
    /// would send the whole file on every rerun). A rerun looks it up: readable and out of the
    /// trash → linked (moved to `immichUploads`); in the trash → moved to `trashedDuplicates`.
    public var hiddenDuplicates: [String: String]
    /// The inputs of the last commit run (nil before the first one): its parse-issue counts are
    /// the ones a rerun compares with (see `ImportInputs`).
    public var inputs: ImportInputs?

    /// One stored entry: its id, the revision the import stored or adopted, and the
    /// `ImportHash` of that version. `inputs` (the `ImportInputs.digest` of the run that stored or
    /// adopted it) and `content` (`ImportInputs.contentHash` of the entry then) let a rerun with the
    /// same inputs see that the export changed; nil in a record from before the fields.
    public struct Record: Codable, Equatable, Sendable {
        public var id: UUID
        public var revision: UInt64
        public var hash: String
        public var inputs: String?
        public var content: String?

        public init(id: UUID, revision: UInt64, hash: String, inputs: String? = nil, content: String? = nil) {
            self.id = id
            self.revision = revision
            self.hash = hash
            self.inputs = inputs
            self.content = content
        }

        private enum Keys: String, CodingKey { case id, revision, hash, inputs, content }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            guard let id = UUID(uuidString: try c.decode(String.self, forKey: .id)) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "Malformed id")
            }
            self.id = id
            revision = try c.decode(UInt64.self, forKey: .revision)
            hash = try c.decode(String.self, forKey: .hash)
            inputs = try c.decodeIfPresent(String.self, forKey: .inputs)
            content = try c.decodeIfPresent(String.self, forKey: .content)
        }

        /// The id is written as the server writes ids: a lowercase UUID.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(id.uuidString.lowercased(), forKey: .id)
            try c.encode(revision, forKey: .revision)
            try c.encode(hash, forKey: .hash)
            try c.encodeIfPresent(inputs, forKey: .inputs)
            try c.encodeIfPresent(content, forKey: .content)
        }
    }

    public init(
        server: String, feedId: String? = nil, entries: [String: Record] = [:], immichUploads: [String: String] = [:],
        trashedDuplicates: [String: String] = [:], hiddenDuplicates: [String: String] = [:],
        inputs: ImportInputs? = nil
    ) {
        self.server = server
        self.feedId = feedId
        self.entries = entries
        self.immichUploads = immichUploads
        self.trashedDuplicates = trashedDuplicates
        self.hiddenDuplicates = hiddenDuplicates
        self.inputs = inputs
    }

    /// The keys of `trashedDuplicates` and `hiddenDuplicates`: uploads that got a duplicate the
    /// entry does not link (reported `duplicateInTrash`).
    var trashedKeys: Set<String> { Set(trashedDuplicates.keys).union(hiddenDuplicates.keys) }

    /// The record of the entry file (looked up by its NFC form).
    public func record(for entryFile: String) -> Record? { entries[ImportIDs.nfc(entryFile)] }

    public mutating func setRecord(_ record: Record, for entryFile: String) {
        entries[ImportIDs.nfc(entryFile)] = record
    }

    public static let fileName = "import-state.json"

    public static func file(out: URL) -> URL { out.appendingPathComponent(fileName) }

    /// The saved state, or nil when there is none. A file that cannot be read or decoded, or has
    /// another schema, throws `ImportFileError.damaged`.
    public static func load(out: URL) throws -> ImportState? {
        let url = file(out: out)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(ImportState.self, from: data)
        else { throw ImportFileError.damaged(fileName) }
        return state
    }

    /// Writes the file atomically with mode 600 (see `PrivateFile`).
    public func save(out: URL) throws {
        let data: Data
        do {
            data = try PrivateFile.encoder.encode(self)
        } catch {
            throw ImportFileError.cannotWrite(Self.fileName)
        }
        try PrivateFile.write(data, to: Self.file(out: out))
    }

    private enum Keys: String, CodingKey {
        case schema, server, feedId, entries, immichUploads, trashedDuplicates, hiddenDuplicates, inputs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        guard try c.decode(Int.self, forKey: .schema) == Self.schema else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: c, debugDescription: "Other schema")
        }
        server = try c.decode(String.self, forKey: .server)
        feedId = try c.decodeIfPresent(String.self, forKey: .feedId)
        entries = try c.decode([String: Record].self, forKey: .entries)
        immichUploads = try c.decode([String: String].self, forKey: .immichUploads)
        // Absent in a state file from before the field: none.
        trashedDuplicates = try c.decodeIfPresent([String: String].self, forKey: .trashedDuplicates) ?? [:]
        hiddenDuplicates = try c.decodeIfPresent([String: String].self, forKey: .hiddenDuplicates) ?? [:]
        inputs = try c.decodeIfPresent(ImportInputs.self, forKey: .inputs)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(Self.schema, forKey: .schema)
        try c.encode(server, forKey: .server)
        try c.encode(feedId, forKey: .feedId)
        try c.encode(entries, forKey: .entries)
        try c.encode(immichUploads, forKey: .immichUploads)
        try c.encode(trashedDuplicates, forKey: .trashedDuplicates)
        try c.encode(hiddenDuplicates, forKey: .hiddenDuplicates)
        try c.encodeIfPresent(inputs, forKey: .inputs)
    }

    public var description: String {
        "ImportState(entries: \(entries.count), uploads: \(immichUploads.count), inTrash: \(trashedDuplicates.count), "
            + "hidden: \(hiddenDuplicates.count))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The files the import writes in the out folder (the state and the report): atomic, mode 600.
enum PrivateFile {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Writes `data` to a new temp file in the same folder (created with mode 600, never
    /// following a link), flushes it to disk, renames it over `url`, then flushes the folder. A
    /// crash leaves the old file or the new one, never half of one, and no other user can read
    /// either. Errors hold only the file's name.
    static func write(_ data: Data, to url: URL) throws {
        let name = url.lastPathComponent
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".\(name).\(UUID().uuidString.lowercased()).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ImportFileError.cannotWrite(name) }
        var done = false
        defer { if !done { unlink(temp.path) } }

        var ok = fchmod(fd, 0o600) == 0
        if ok {
            ok = data.withUnsafeBytes { buffer -> Bool in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += written
                }
                return true
            }
        }
        if ok { ok = fsync(fd) == 0 }
        if close(fd) != 0 { ok = false }
        guard ok, rename(temp.path, url.path) == 0 else { throw ImportFileError.cannotWrite(name) }
        done = true

        let folderFD = open(folder.path, O_RDONLY | O_CLOEXEC)
        if folderFD >= 0 {
            _ = fsync(folderFD)
            close(folderFD)
        }
    }
}
