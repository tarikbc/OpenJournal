import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The templates for new entries: one file on this iPhone (`templates.oj`), sealed with the journal key; UserDefaults
/// holds only the default template's id.
@MainActor
struct TemplatesModelTests {
    private struct Rig {
        let folder = TemporaryFolder()
        let key = JournalKey.generate()
        let suite = "TemplatesModelTests-\(UUID().uuidString)"
        let defaults: UserDefaults
        let config: AppConfig

        init() {
            guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("no defaults") }
            self.defaults = defaults
            config = AppConfig(defaults: defaults)
        }

        var file: URL { folder.url.appendingPathComponent(TemplatesModel.fileName) }

        /// A model as the next unlock makes it: on the same folder and settings.
        @MainActor func model(key: JournalKey? = nil) -> TemplatesModel {
            TemplatesModel(directory: folder.url, key: key ?? self.key, config: config)
        }

        func cleanUp() {
            folder.cleanUp()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private let builtIns = JournalTemplate.builtIns

    @Test func templatesRoundTripOnDisk() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.load()
        // No file: the built-ins, with Topics as the default. A load writes nothing.
        #expect(model.templates == builtIns)
        #expect(model.defaultID == JournalTemplate.topicsID)
        #expect(!FileManager.default.fileExists(atPath: rig.file.path))

        let secret = JournalTemplate(id: UUID(), name: "Secret gratitude", body: "- \n\n**Hidden heading**\n- ")
        try await model.save(secret)
        var topics = builtIns[0]
        topics.name = "My own topics"
        topics.body = "- \n- "
        try await model.save(topics)
        model.defaultID = secret.id
        let expected = [topics, builtIns[1], builtIns[2], secret]
        #expect(model.templates == expected)
        #expect(model.defaultID == secret.id)

        // The file holds no name or body in plain form, and it is written with complete file protection.
        let data = try Data(contentsOf: rig.file)
        for plain in ["Secret gratitude", "Hidden heading", "My own topics", "Morning pages", "Grateful for"] {
            #expect(data.range(of: Data(plain.utf8)) == nil, "\(plain) in the file")
        }
        #expect(TemplatesModel.writeOptions.contains(.completeFileProtection))
        #expect(TemplatesModel.writeOptions.contains(.atomic))
        #if !targetEnvironment(simulator)
        // The simulator does not report file protection; an iPhone does.
        let attributes = try FileManager.default.attributesOfItem(atPath: rig.file.path)
        #expect(attributes[.protectionKey] as? FileProtectionType == .complete)
        #endif
        #expect(rig.folder.files == [TemplatesModel.fileName])

        // The next unlock reads the same templates and the same default.
        let again = rig.model()
        await again.load()
        #expect(again.templates == expected)
        #expect(again.defaultID == secret.id)

        // UserDefaults holds the default template's id and nothing else about templates.
        let stored = rig.defaults.persistentDomain(forName: rig.suite) ?? [:]
        #expect(Array(stored.keys) == ["oj.defaultTemplate"])
        #expect(stored["oj.defaultTemplate"] as? String == secret.id.uuidString)
        let plist = try PropertyListSerialization.data(fromPropertyList: stored, format: .xml, options: 0)
        #expect(plist.range(of: Data("Secret".utf8)) == nil)
        #expect(plist.range(of: Data("Hidden".utf8)) == nil)
    }

    /// Delete and "Restore built-in templates": the built-ins come back as they were, first, and the user's own
    /// templates stay. A deleted default goes back to Topics.
    @Test func deleteAndRestoreBuiltIns() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.load()
        let evening = JournalTemplate(id: UUID(), name: "Evening", body: "**Wins**\n- ")
        try await model.save(evening)
        var gratitude = builtIns[1]
        gratitude.body = "- "
        try await model.save(gratitude)
        model.defaultID = builtIns[2].id

        try await model.delete(builtIns[0].id)
        try await model.delete(builtIns[2].id)
        #expect(model.templates == [gratitude, evening])
        // The default was deleted: Topics again (and it is not in the list now).
        #expect(model.defaultID == JournalTemplate.topicsID)
        #expect(rig.config.defaultTemplateID == nil)
        #expect(model.defaultTemplate == nil)

        try await model.restoreBuiltIns()
        #expect(model.templates == builtIns + [evening])
        #expect(model.defaultTemplate == builtIns[0])
        let again = rig.model()
        await again.load()
        #expect(again.templates == builtIns + [evening])

        // Every template deleted: an empty list stays empty after the next unlock.
        for template in again.templates { try await again.delete(template.id) }
        #expect(again.templates.isEmpty)
        let empty = rig.model()
        await empty.load()
        #expect(empty.templates.isEmpty)
        #expect(empty.defaultTemplate == nil)
    }

    /// Settings' swipe to delete: its rows become ids. A row that is no longer in the list (the list changed since the
    /// swipe, for example at the lock) is left out, never read.
    @Test func deleteRowsOutsideTheListAreLeftOut() {
        #expect(TemplatesView.ids(at: IndexSet([0, 2]), in: builtIns) == [builtIns[0].id, builtIns[2].id])
        #expect(TemplatesView.ids(at: IndexSet([1, 3, 7]), in: builtIns) == [builtIns[1].id])
        #expect(TemplatesView.ids(at: IndexSet([0]), in: []).isEmpty)
    }

    /// A name is one line of up to 60 characters; an empty name keeps the one before ("New template" for a new one).
    @Test func nameIsOneLine() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.load()
        let long = String(repeating: "a", count: 70)
        let id = UUID()
        try await model.save(JournalTemplate(id: id, name: "  Two\nlines \r\n" + long, body: ""))
        let saved = try #require(model.templates.first { $0.id == id })
        #expect(saved.name == String(("Two lines " + long).prefix(60)))
        #expect(saved.name.count == 60)
        try await model.save(JournalTemplate(id: id, name: "   ", body: "x"))
        #expect(model.templates.first { $0.id == id }?.name == saved.name)
        let blank = UUID()
        try await model.save(JournalTemplate(id: blank, name: "\n", body: ""))
        #expect(model.templates.first { $0.id == blank }?.name == "New template")
        // While typing: no line break and at most 60 characters, spaces kept.
        #expect(TemplatesModel.typedName("Evening \nwins") == "Evening wins")
        #expect(TemplatesModel.typedName(long).count == 60)
        #expect(TemplatesModel.typedName("Ends with space ") == "Ends with space ")
    }

    /// A file that does not open (cut, another journal's key, an unknown version) shows the built-ins and stays as it
    /// is until the user saves a change; that save replaces it.
    @Test func damagedFileKeepsBuiltIns() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.load()
        let mine = JournalTemplate(id: UUID(), name: "Mine", body: "- Mine")
        try await model.save(mine)
        model.defaultID = mine.id
        let whole = try Data(contentsOf: rig.file)

        // A cut file.
        let cut = whole.prefix(whole.count / 2)
        try cut.write(to: rig.file)
        let damaged = rig.model()
        await damaged.load()
        #expect(damaged.templates == builtIns)
        // The stored default is not in the list: Topics. The stored id stays.
        #expect(damaged.defaultID == JournalTemplate.topicsID)
        #expect(damaged.defaultTemplate == builtIns[0])
        #expect(rig.config.defaultTemplateID == mine.id)
        #expect(try Data(contentsOf: rig.file) == cut)

        // Another journal's key.
        try whole.write(to: rig.file)
        let otherKey = JournalKey.generate()
        let other = rig.model(key: otherKey)
        await other.load()
        #expect(other.templates == builtIns)
        #expect(try Data(contentsOf: rig.file) == whole)
        // An unknown version, and bytes that are not a sealed file.
        let future = try SealedBlob.seal(
            Data(#"{"templates":[],"version":2}"#.utf8), key: rig.key.symmetricKey, keyVersion: rig.key.keyVersion,
            kind: .templates, id: "templates", revision: 0)
        for bytes in [future, Data("not a templates file".utf8), Data()] {
            try bytes.write(to: rig.file)
            let unreadable = rig.model()
            await unreadable.load()
            #expect(unreadable.templates == builtIns)
            #expect(try Data(contentsOf: rig.file) == bytes)
        }

        // Changing the default writes only UserDefaults: the file stays.
        try whole.write(to: rig.file)
        other.defaultID = builtIns[2].id
        #expect(try Data(contentsOf: rig.file) == whole)
        other.defaultID = JournalTemplate.topicsID

        // A saved change replaces the file: the built-ins shown and the change, sealed with this key.
        let evening = JournalTemplate(id: UUID(), name: "Evening", body: "**Wins**")
        try await other.save(evening)
        #expect(try Data(contentsOf: rig.file) != whole)
        let reopened = rig.model(key: otherKey)
        await reopened.load()
        #expect(reopened.templates == builtIns + [evening])
    }

    /// The lock clears the model: the list and the key go, a load after it reads nothing, and a save writes nothing.
    @Test func clearDropsListAndKey() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.load()
        try await model.save(JournalTemplate(id: UUID(), name: "Evening", body: "- "))
        let before = try Data(contentsOf: rig.file)

        model.clear()
        #expect(model.templates.isEmpty)
        #expect(model.defaultTemplate == nil)
        await model.load()
        #expect(model.templates.isEmpty)
        await #expect(throws: TemplatesError.locked) {
            try await model.save(JournalTemplate(id: UUID(), name: "After", body: "- "))
        }
        await #expect(throws: TemplatesError.locked) { try await model.delete(JournalTemplate.topicsID) }
        await #expect(throws: TemplatesError.locked) { try await model.restoreBuiltIns() }
        #expect(model.templates.isEmpty)
        #expect(try Data(contentsOf: rig.file) == before)
    }
}
