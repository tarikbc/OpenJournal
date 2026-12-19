#if DEBUG
import Foundation
import OpenJournalCore

/// Demo entries for the `-uitest-demo-journal` launch argument (with `-uitest-memory`): a few made-up entries around
/// today's journal day, with the demo Immich photos (`DemoImmich`), a photo still on the iPhone (`DemoPhotoLibrary`),
/// places, and Apple Journal extras. Fake data only, for screenshots and UI checks. An entry written in OpenJournal has
/// no `source`, as the editor writes it; the Apple Journal ones have the import's source.
enum DemoJournal {
    /// The demo entries around `now`, sealed with `key` at revision 1, for the in-memory server.
    static func sealed(key: JournalKey, now: Date = Date()) -> [(id: UUID, blob: Data)] {
        sealed(entries(now: now), key: key)
    }

    /// `entries` sealed with `key` at revision 1, for the in-memory server.
    static func sealed(_ entries: [Entry], key: JournalKey) -> [(id: UUID, blob: Data)] {
        entries.compactMap { entry in
            guard let blob = try? EntryCipher.seal(.entry(entry), id: entry.id, revision: 1, key: key) else {
                return nil
            }
            return (entry.id, blob)
        }
    }

    static func entries(now: Date = Date()) -> [Entry] {
        let today = EntryDay.journalDay(for: now)
        func day(_ offset: Int) -> String {
            guard let date = EntryDay.date(from: today),
                let moved = Calendar(identifier: .gregorian).date(byAdding: .day, value: -offset, to: date)
            else { return today }
            return EntryDay.string(from: moved)
        }
        func at(_ day: String, _ hour: Int, _ minute: Int) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let noon = EntryDay.date(from: day) ?? now
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: noon) ?? noon
        }
        func immich(_ number: Int, _ type: MediaType = .photo) -> MediaRef {
            MediaRef(link: .immich(assetId: String(format: "6f1c2a50-%04d-4a8e-9c1d-%012d", number, number)), type: type)
        }
        let zone = TimeZone.current.identifier
        let market = Place(
            name: "Pinheiros market", address: "Rua Pedro Cristi · São Paulo", latitude: DemoPhotos.market.latitude,
            longitude: DemoPhotos.market.longitude, source: .photo)
        let square = Place(
            name: "Praça Benedito Calixto", address: "Pinheiros, São Paulo", latitude: DemoPhotos.square.latitude,
            longitude: DemoPhotos.square.longitude, source: .photo)
        let pendingPhoto = PendingPhoto(
            localIdentifier: "DEMO-1/L0/001", sha1Base64: "ZGVtbyBvcmlnaW5hbCBERU1PLTE=",
            capturedAt: DemoPhotos.time(18, 20), pixelWidth: 3024, pixelHeight: 4032)

        let marketDay = day(0)
        let swimDay = day(2)
        let rainDay = day(5)
        let runDay = day(12)
        let dinnerDay = day(33)
        let beachDay = day(70)
        let snowDay = day(340)
        let newYearDay = day(400)
        return [
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000001")!, day: marketDay, timeZone: zone,
                createdAt: at(marketDay, 18, 42), updatedAt: at(marketDay, 18, 42), title: "Market day",
                body: """
                    Slow walk through the Saturday market. Too many figs again, and the man at the cheese stand \
                    remembered us.
                    Grateful for:
                    - a morning with no plans
                    - Ana laughing at the **pastel** line
                    """,
                media: [immich(1), immich(3, .video), immich(2), immich(4), immich(5)], places: [market, square],
                source: nil),
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000002")!, day: swimDay, timeZone: zone,
                createdAt: at(swimDay, 21, 5), updatedAt: at(swimDay, 21, 5), title: "Late swim",
                body: "The water was colder than it looked. Grateful for Ana and her patience with my sandcastle plans.",
                media: [MediaRef(link: .pending(pendingPhoto), type: .photo), immich(7)],
                places: [
                    Place(name: "Ubatuba", address: "São Paulo", latitude: -23.4336, longitude: -45.0711, source: .search)
                ],
                source: nil),
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000003")!, day: rainDay, timeZone: zone,
                createdAt: at(rainDay, 22, 10), updatedAt: at(rainDay, 22, 10), title: "Rainy Thursday",
                body: "Stayed in and finished the book.\nGrateful for the sound of rain on the window.",
                extras: [
                    Extra(kind: "mood", text: "Calm · Home"), Extra(kind: "music", text: "Clair de Lune · Debussy"),
                ],
                source: "apple-journal:demo-rainy-thursday"),
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000004")!, day: runDay, timeZone: zone,
                createdAt: at(runDay, 7, 30), updatedAt: at(runDay, 7, 30), title: "Long run",
                body: "Easy pace around the lake. Legs fine, lungs less so.",
                places: [
                    Place(
                        name: "Parque Ibirapuera", address: "Vila Mariana, São Paulo", latitude: -23.5874,
                        longitude: -46.6576, source: .current)
                ],
                extras: [
                    Extra(kind: "workout", text: "Outdoor Run · 8.2 km · 46 min"),
                    Extra(kind: "activity", text: "Walking · 12408 steps"),
                ],
                source: nil),
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000005")!, day: dinnerDay, timeZone: zone,
                createdAt: at(dinnerDay, 23, 40), updatedAt: at(dinnerDay, 23, 40), title: "Dinner at Girondino",
                body: "Long table, too much bread, the best kind of noise.",
                media: [immich(6), immich(8), immich(2), immich(5)],
                places: [
                    Place(
                        name: "Café Girondino", address: "Centro, São Paulo", latitude: -23.5450, longitude: -46.6340,
                        source: .search)
                ],
                source: nil),
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000006")!, day: snowDay, timeZone: zone,
                createdAt: at(snowDay, 0, 0), updatedAt: at(snowDay, 0, 0), title: nil,
                body: "First snow in years.\nWe walked to the bakery and back\nand said nothing the whole way.",
                media: [
                    MediaRef(
                        link: .immich(assetId: "6f1c2a50-0099-4a8e-9c1d-000000000099"), type: .photo,
                        caption: "Gone from Immich"),
                    immich(8),
                ],
                extras: [Extra(kind: "mood", text: "Joyful · Family")],
                source: "apple-journal:demo-first-snow"),
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000007")!, day: beachDay, timeZone: zone,
                createdAt: at(beachDay, 20, 15), updatedAt: at(beachDay, 20, 15), title: "Praia do Félix",
                body: "Fomos à praia cedo. O mar estava calmo e o coração, leve.\nGrateful for the quiet morning.",
                media: [immich(4)],
                places: [
                    Place(
                        name: "Praia do Félix", address: "Ubatuba, São Paulo", latitude: -23.3925,
                        longitude: -44.9667, source: .search)
                ],
                source: nil),
            Entry(
                id: UUID(uuidString: "D0000000-0000-4000-8000-000000000008")!, day: newYearDay, timeZone: zone,
                createdAt: at(newYearDay, 22, 0), updatedAt: at(newYearDay, 22, 0), title: "Jantar em casa",
                body: "Jantar simples com a família.\n_Grateful_ for a slow week.",
                source: "apple-journal:demo-dinner-at-home"),
        ]
    }

    /// Two more made-up entries for the mood suggestions (`-uitest-mood-journal`), with no mood: yesterday's, which
    /// the fake model is sure of ("gym": Happy · Fitness), and the one of three days ago, to check ("tired": Drained ·
    /// Work). Fake data only.
    static func moodEntries(now: Date = Date()) -> [Entry] {
        let today = EntryDay.journalCalendarDay(for: now)
        let zone = TimeZone.current.identifier
        func entry(_ id: String, _ offset: Int, hour: Int, title: String, body: String) -> Entry {
            let day = today.adding(days: -offset).text
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let noon = EntryDay.date(from: day) ?? now
            let written = calendar.date(bySettingHour: hour, minute: 15, second: 0, of: noon) ?? noon
            return Entry(
                id: UUID(uuidString: id)!, day: day, timeZone: zone, createdAt: written, updatedAt: written,
                title: title, body: body, source: nil)
        }
        return [
            entry(
                "D0000000-0000-4000-8000-000000000009", 1, hour: 8, title: "Morning gym",
                body: "Early session at the gym before work. Felt strong and clear-headed all day."),
            entry(
                "D0000000-0000-4000-8000-00000000000A", 3, hour: 23, title: "Long week",
                body: "So tired after the long week at the office. Meetings ran late again and I skipped dinner."),
        ]
    }

    /// About 850 short made-up entries shaped like the imported journal: ten days in a row 1,100 days ago, then a
    /// daily habit from 838 days ago with some empty days and some days with two entries. The last days are fixed:
    /// three days ago has two entries and two days ago is empty (a crowded day next to a day to fill), yesterday has
    /// one entry, and today has none. Fake data only.
    static func habit(now: Date = Date()) -> [Entry] {
        let today = EntryDay.journalCalendarDay(for: now)
        let titles = [
            "Market day", "Quiet evening", "Long run", "Rainy afternoon", "Dinner with friends", "Slow Sunday",
            "Back to work", "Beach walk", "Movie night", "Visiting family",
        ]
        let zone = TimeZone.current.identifier
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var entries: [Entry] = []
        func add(_ offset: Int, hour: Int) {
            let day = today.adding(days: -offset).text
            let noon = EntryDay.date(from: day) ?? now
            let written = calendar.date(bySettingHour: hour, minute: 30, second: 0, of: noon) ?? noon
            entries.append(
                Entry(
                    id: UUID(), day: day, timeZone: zone, createdAt: written, updatedAt: written,
                    title: titles[entries.count % titles.count],
                    body: "A made-up entry for the demo journal.\nGrateful for a calm day.", source: nil))
        }
        for offset in stride(from: 1_100, through: 1_091, by: -1) { add(offset, hour: 22) }
        for offset in stride(from: 838, through: 4, by: -1) {
            let index = 838 - offset
            guard index % 23 != 7 else { continue }
            add(offset, hour: 21)
            if index % 31 == 3 { add(offset, hour: 23) }
        }
        add(3, hour: 21)
        add(3, hour: 23)
        add(1, hour: 22)
        return entries
    }
}
#endif
