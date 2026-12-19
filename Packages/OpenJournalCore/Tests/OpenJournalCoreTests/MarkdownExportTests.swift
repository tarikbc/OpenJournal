import Foundation
import Testing

@testable import OpenJournalCore

/// The Markdown export: one file per entry with a front matter, the title, the text, and the media (Immich links on
/// the away address), places, attachments and Apple Journal extras, each only when there is one.
struct MarkdownExportTests {
    private let immich = URL(string: "https://immich.example")

    private func entry(
        _ id: String, day: String = "2026-12-17", createdAt: TimeInterval = 1_797_516_309.75, title: String? = nil,
        body: String = "Only text.", media: [MediaRef] = [], places: [Place] = [], attachments: [AttachmentRef] = [],
        extras: [Extra] = [], source: String? = nil, conflictOf: UUID? = nil
    ) -> Entry {
        Entry(
            id: UUID(uuidString: id)!, day: day, timeZone: "Europe/London",
            createdAt: Date(timeIntervalSince1970: createdAt), updatedAt: Date(timeIntervalSince1970: createdAt),
            title: title, body: body, media: media, places: places, attachments: attachments, extras: extras,
            source: source, conflictOf: conflictOf)
    }

    @Test func markdownForAnEntry() {
        let entry = Entry(
            id: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!, day: "2026-12-18",
            timeZone: "America/Sao_Paulo",
            createdAt: Date(timeIntervalSince1970: 1_797_642_000),
            updatedAt: Date(timeIntervalSince1970: 1_797_642_300),
            title: "Beach", body: "We walked.\n\nIt was **warm**.\n",
            media: [
                MediaRef(link: .immich(assetId: "a1b2"), type: .photo, caption: "Sunset"),
                MediaRef(
                    link: .pending(
                        PendingPhoto(
                            localIdentifier: "L", sha1Base64: "x",
                            capturedAt: Date(timeIntervalSince1970: 1_797_639_000), pixelWidth: 1, pixelHeight: 1)),
                    type: .photo),
            ],
            places: [Place(name: "Praia", address: "Ubatuba", latitude: -23.5, longitude: -45.1, source: .search)])
        #expect(
            MarkdownExport.markdown(for: entry, immichURL: URL(string: "https://immich.example")) == """
                ---
                id: 1a2b3c4d-0000-0000-0000-000000000001
                day: 2026-12-18
                timeZone: America/Sao_Paulo
                created: 2026-12-19T01:00:00Z
                updated: 2026-12-19T01:05:00Z
                ---

                # Beach

                We walked.

                It was **warm**.

                ## Media

                - [Photo](https://immich.example/photos/a1b2): Sunset
                - Photo still on the iPhone, not in Immich yet (taken 2026-12-19T00:10:00Z)

                ## Places

                - Praia, Ubatuba (-23.5, -45.1)

                """)
        #expect(MarkdownExport.fileName(for: entry) == "2026-12-18-1a2b3c4d.md")
    }

    @Test func optionalParts() {
        let copy = entry(
            "1A2B3C4D-0000-0000-0000-000000000002", title: "",
            media: [
                MediaRef(link: .immich(assetId: "a1b2"), type: .photo),
                MediaRef(link: .immich(assetId: "v1"), type: .video, caption: "Waves"),
                MediaRef(link: .immich(assetId: "l1"), type: .livePhoto),
            ],
            source: "a\"b", conflictOf: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!)
        // No Immich address: the asset ids, no links. No title: no heading. Whole seconds.
        #expect(
            MarkdownExport.markdown(for: copy, immichURL: nil) == """
                ---
                id: 1a2b3c4d-0000-0000-0000-000000000002
                day: 2026-12-17
                timeZone: Europe/London
                created: 2026-12-17T14:05:09Z
                updated: 2026-12-17T14:05:09Z
                conflictOf: 1a2b3c4d-0000-0000-0000-000000000001
                source: "a\\"b"
                ---

                Only text.

                ## Media

                - Photo (Immich asset a1b2)
                - Video (Immich asset v1): Waves
                - Live Photo (Immich asset l1)

                """)
        let linked = MarkdownExport.markdown(for: copy, immichURL: immich).split(separator: "\n")
        #expect(linked.contains("- [Video](https://immich.example/photos/v1): Waves"))
        #expect(linked.contains("- [Live Photo](https://immich.example/photos/l1)"))

        // A backslash is escaped too; a line break in the source cannot end the front matter.
        let odd = MarkdownExport.markdown(
            for: entry("1A2B3C4D-0000-0000-0000-000000000003", source: "a\\b\n---"), immichURL: nil)
        #expect(odd.split(separator: "\n").contains(#"source: "a\\b\n---""#))
        // A title of spaces is no title; text that is only spaces is no text block.
        let blank = MarkdownExport.markdown(
            for: entry("1A2B3C4D-0000-0000-0000-000000000004", title: "  ", body: "\n\n"), immichURL: nil)
        #expect(blank.hasSuffix("updated: 2026-12-17T14:05:09Z\n---\n"))
    }

    @Test func attachmentsAndExtras() {
        let rain = entry(
            "1A2B3C4D-0000-0000-0000-000000000005", title: "Rain", body: "Stayed in.\n\n\n",
            places: [Place(name: "Home", latitude: -23.5874123, longitude: 0, source: .current)],
            attachments: [AttachmentRef(id: UUID(), kind: "audio", fileName: "memo.m4a", byteCount: 1_200)],
            extras: [Extra(kind: "mood", text: "Calm"), Extra(kind: "music", text: "Clair de Lune\nDebussy")],
            source: "apple-journal:x")
        #expect(
            MarkdownExport.markdown(for: rain, immichURL: immich) == """
                ---
                id: 1a2b3c4d-0000-0000-0000-000000000005
                day: 2026-12-17
                timeZone: Europe/London
                created: 2026-12-17T14:05:09Z
                updated: 2026-12-17T14:05:09Z
                source: "apple-journal:x"
                ---

                # Rain

                Stayed in.

                ## Places

                - Home (-23.587412, 0)

                ## Attachments

                - memo.m4a (audio, kept encrypted on the server; not exported)

                ## From Apple Journal

                - mood: Calm
                - music: Clair de Lune Debussy

                """)
    }

    @Test func exportHeadingFollowsSource() {
        let extras = [Extra(kind: "sleep", text: "7 h asleep")]
        let app = MarkdownExport.markdown(
            for: entry("1A2B3C4D-0000-0000-0000-000000000006", extras: extras), immichURL: nil)
        #expect(app.contains("\n## Details\n\n- sleep: 7 h asleep\n"))
        #expect(!app.contains("From Apple Journal"))
        let imported = MarkdownExport.markdown(
            for: entry("1A2B3C4D-0000-0000-0000-000000000007", extras: extras, source: "apple-journal"), immichURL: nil)
        #expect(imported.contains("\n## From Apple Journal\n"))
        #expect(!imported.contains("## Details"))
    }

    @Test func filesAreUniqueAndOrdered() {
        // Two entries on one day whose ids start the same, and one on the day before, out of order.
        let later = entry("1A2B3C4D-0000-0000-0000-000000000011", day: "2026-12-18", createdAt: 1_797_620_000)
        let earlier = entry("1A2B3C4D-0000-0000-0000-000000000012", day: "2026-12-18", createdAt: 1_797_610_000)
        let dayBefore = entry("9F000000-0000-0000-0000-000000000013", day: "2026-12-17", createdAt: 1_797_630_000)
        let files = MarkdownExport.files(for: [later, earlier, dayBefore], immichURL: immich)
        #expect(
            files.map(\.name) == [
                "2026-12-17-9f000000.md", "2026-12-18-1a2b3c4d.md",
                "2026-12-18-1a2b3c4d-0000-0000-0000-000000000011.md",
            ])
        #expect(Set(files.map(\.name)).count == 3)
        let texts = [dayBefore, earlier, later].map { MarkdownExport.markdown(for: $0, immichURL: immich) }
        #expect(files.map(\.text) == texts)
        // A day that is not a day never makes a path.
        let odd = entry("1A2B3C4D-0000-0000-0000-000000000014", day: "../../x")
        #expect(MarkdownExport.fileName(for: odd) == "undated-1a2b3c4d.md")
    }
}
