import Foundation
import Observation
import OpenJournalCore

/// A templates change after the lock: the model holds no key any more.
enum TemplatesError: Error, Equatable {
    case locked
}

/// The templates for new entries (Settings › Journal › Templates, the editor's Template menu). Names and bodies are
/// journal text: they live only in one file on this iPhone, `templates.oj` in the store folder, sealed with the journal
/// key (`TemplateFile`) and written atomically with complete file protection. They never go to the server, to
/// UserDefaults or to a log; UserDefaults holds only the default template's id (`AppConfig.defaultTemplateID`).
///
/// The app makes it at unlock and reads the file there (`load()`); the lock clears it (`clear()`: the list and the key
/// go, also from a Settings page that still holds it) and drops it. A missing file is the built-in templates
/// (`JournalTemplate.builtIns`). A file that does not open (another journal's key, a cut file, an unknown version)
/// shows the built-ins too and stays as it is until the user saves a change: that save replaces it with what shows.
@MainActor @Observable
final class TemplatesModel {
    nonisolated static let fileName = "templates.oj"
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtection]
    /// The name of a template that "+" adds, and of a saved template whose name was left empty.
    static let newName = "New template"
    /// A name is one line of at most this many characters.
    static let nameLimit = 60

    /// The templates in their order. Empty before `load()` and after `clear()`.
    private(set) var templates: [JournalTemplate] = []

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let fileURL: URL
    /// The journal key while the journal is open; `clear()` drops it.
    @ObservationIgnored private var key: JournalKey?
    @ObservationIgnored private var config: AppConfig
    /// Bumped by every write and by `clear()`: a load that was reading meanwhile shows nothing.
    @ObservationIgnored private var generation = 0

    init(directory: URL, key: JournalKey, config: AppConfig) {
        self.directory = directory
        fileURL = directory.appendingPathComponent(Self.fileName)
        self.key = key
        self.config = config
    }

    /// The template a new entry starts with (Settings' "Default for new entries"). A stored id that is not in the list
    /// (deleted, or kept from a file that does not open) is Topics. Setting it stores only the id.
    var defaultID: UUID {
        get {
            access(keyPath: \.defaultID)
            guard let id = config.defaultTemplateID, templates.contains(where: { $0.id == id }) else {
                return JournalTemplate.topicsID
            }
            return id
        }
        set {
            withMutation(keyPath: \.defaultID) { config.defaultTemplateID = newValue }
        }
    }

    /// The default template; nil when it is not in the list (Topics deleted): a new entry then starts with one empty
    /// bullet, as before templates.
    var defaultTemplate: JournalTemplate? {
        let id = defaultID
        return templates.first { $0.id == id }
    }

    /// Reads the file: its templates, or the built-ins when it is missing or does not open. A load writes nothing, and
    /// after `clear()` it reads nothing.
    func load() async {
        guard let key else { return }
        let mine = generation
        let url = fileURL
        let read = await Task.detached(priority: .userInitiated) { TemplatesModel.read(url, key: key) }.value
        // The lock, or a save, came while the file was read.
        guard mine == generation, self.key != nil else { return }
        templates = read ?? JournalTemplate.builtIns
    }

    /// Adds `template`, or replaces the one with its id, and writes the file. The name becomes one line of at most 60
    /// characters; an empty name keeps the one before ("New template" for a new template).
    func save(_ template: JournalTemplate) async throws {
        guard key != nil else { throw TemplatesError.locked }
        var template = template
        let name = Self.cleanName(template.name)
        let previous = templates.first { $0.id == template.id }
        template.name = name.isEmpty ? (previous?.name ?? Self.newName) : name
        var list = templates
        if let index = list.firstIndex(where: { $0.id == template.id }) {
            list[index] = template
        } else {
            list.append(template)
        }
        try write(list)
    }

    /// Removes the template with `id` and writes the file. When it was the default, the default goes back to Topics.
    func delete(_ id: UUID) async throws {
        guard key != nil else { throw TemplatesError.locked }
        try write(templates.filter { $0.id != id })
        if config.defaultTemplateID == id {
            withMutation(keyPath: \.defaultID) { config.defaultTemplateID = nil }
        }
    }

    /// "Restore built-in templates": the built-ins as they first were, first and in their order, then the user's own
    /// templates. Writes the file.
    func restoreBuiltIns() async throws {
        guard key != nil else { throw TemplatesError.locked }
        let builtInIDs = Set(JournalTemplate.builtIns.map(\.id))
        try write(JournalTemplate.builtIns + templates.filter { !builtInIDs.contains($0.id) })
    }

    /// The lock: the list and the key go. Nothing is read or written after it.
    func clear() {
        key = nil
        generation += 1
        templates = []
    }

    // MARK: Names

    /// A name as it is typed: line breaks become one space, and it stops at 60 characters.
    static func typedName(_ name: String) -> String {
        String(oneLine(name).prefix(nameLimit))
    }

    /// A name as it is saved: one line, without spaces around it, at most 60 characters.
    static func cleanName(_ name: String) -> String {
        String(oneLine(name).trimmingCharacters(in: .whitespaces).prefix(nameLimit))
    }

    /// The lines of `name` joined by one space, without the spaces around each line break.
    private static func oneLine(_ name: String) -> String {
        let lines = name.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count > 1 else { return name }
        func isSpace(_ character: Character) -> Bool { character == " " || character == "\t" }
        return lines.enumerated().map { index, line -> String in
            var text = Substring(line)
            if index > 0 { text = text.drop(while: isSpace) }
            if index < lines.count - 1 {
                while let last = text.last, isSpace(last) { text = text.dropLast() }
            }
            return String(text)
        }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    }

    // MARK: File

    /// The file's templates; nil when it is missing or does not open. Never logs what it read.
    private nonisolated static func read(_ url: URL, key: JournalKey) -> [JournalTemplate]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? TemplateFile.open(data, key: key)
    }

    /// Seals `list` with the journal key and replaces the file with it, then shows it.
    private func write(_ list: [JournalTemplate]) throws {
        guard let key else { throw TemplatesError.locked }
        let data = try TemplateFile.seal(list, key: key)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL, options: Self.writeOptions)
        generation += 1
        templates = list
    }
}
