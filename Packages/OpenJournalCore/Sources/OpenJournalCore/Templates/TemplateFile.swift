import Foundation

/// A starting text for a new entry. The name is one line (up to 60 characters); the body is Markdown.
public struct JournalTemplate: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var body: String

    public init(id: UUID, name: String, body: String) {
        self.id = id
        self.name = name
        self.body = body
    }

    /// The id of "Topics", the default template.
    public static let topicsID = UUID(uuidString: "6f1c2a50-0001-4a8e-9c1d-000000000001")!

    public static let builtIns: [JournalTemplate] = [
        JournalTemplate(id: topicsID, name: "Topics", body: "- "),
        JournalTemplate(
            id: UUID(uuidString: "6f1c2a50-0001-4a8e-9c1d-000000000002")!, name: "Topics + Highlight + Gratitude",
            body: "- \n\n**Highlight**\n\n\n**Grateful for**\n- "),
        JournalTemplate(id: UUID(uuidString: "6f1c2a50-0001-4a8e-9c1d-000000000003")!, name: "Morning pages", body: ""),
    ]
}

public enum TemplateFileError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
}

/// The templates file: `{"templates":[…],"version":1}` sealed as `BlobKind.templates` (id "templates", revision 0).
/// It stays on the iPhone and never goes to the server.
public enum TemplateFile {
    private static let id = "templates"

    private struct Payload: Codable {
        var templates: [JournalTemplate]
        var version: Int
    }

    public static func seal(_ templates: [JournalTemplate], key: JournalKey) throws -> Data {
        try SealedBlob.seal(
            JournalJSON.encode(Payload(templates: templates, version: 1)), key: key.symmetricKey,
            keyVersion: key.keyVersion, kind: .templates, id: id, revision: 0)
    }

    public static func open(_ data: Data, key: JournalKey) throws -> [JournalTemplate] {
        try checkKeyVersion(of: data, key: key)
        let json = try SealedBlob.open(data, key: key.symmetricKey, kind: .templates, id: id, revision: 0)
        let payload = try JournalJSON.decode(Payload.self, from: json)
        guard payload.version == 1 else { throw TemplateFileError.unsupportedVersion(payload.version) }
        return payload.templates
    }
}
