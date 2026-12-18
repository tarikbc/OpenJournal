import Foundation
import Testing

@testable import OpenJournalCore

/// The content numbers of the Stats page: writing time, words, places, moods, photos and "on this day". Only entries
/// that are not conflict copies and whose journal day is a date up to today count.
struct ContentStatsTests {
    private let today = d("2026-12-15")
    private let rio = GeoPoint(latitude: -22.9068, longitude: -43.1729)
    private let ibirapuera = GeoPoint(latitude: -23.5874, longitude: -46.6576)

    private func content(_ entries: [Entry], today: CalendarDay? = nil) -> ContentStats {
        JournalStats(entries: entries, today: today ?? self.today).content
    }

    // MARK: Writing time

    @Test func writingTimeOnlyForEntriesWrittenInOpenJournal() {
        let written = daily("2026-12-01", "2026-12-06").map { entry($0, created: "\($0) 22:10") }
        let tokyo = entry("2026-12-07", created: "2026-12-07 22:10", zone: "Asia/Tokyo")
        let afterMidnight = entry("2026-12-08", created: "2026-12-09 00:40")
        let imported = daily("2026-12-09", "2026-12-11").map {
            entry($0, created: "\($0) 21:00", source: "apple-journal:x")
        }
        let copy = entry("2026-12-12", created: "2026-12-12 10:00", conflictOf: written[0].id)
        var unknownZone = entry("2026-12-13", created: "2026-12-13 22:10")
        unknownZone.timeZone = "Nowhere/Unknown"
        #expect(tokyo.createdAt == ISO8601DateFormatter().date(from: "2026-12-07T13:10:00Z"))

        let stats = content(written + [tokyo, afterMidnight, unknownZone] + imported + [copy])
        #expect(stats.writingHours.count == 24)
        #expect(stats.writingHours[22] == 7 && stats.writingHours[0] == 1)
        #expect(stats.writingHours[21] == 0 && stats.writingHours[10] == 0)
        #expect(stats.writtenCount == 8 && stats.usualHour == 22)
        #expect(stats.entryCount == 12)

        let fewer = content(written + imported + [copy])
        #expect(fewer.writtenCount == 6 && fewer.usualHour == nil)
        // Seven entries are enough for a usual hour.
        #expect(content(written + [tokyo]).usualHour == 22)
        // A tie goes to the first hour of the writing day (5 a.m. … 4 a.m.): 23:00 before 01:00.
        let late = daily("2026-12-01", "2026-12-04").map { entry($0, created: "\($0) 23:00") }
        let night = daily("2026-12-01", "2026-12-04").map { entry($0, created: "\($0) 01:00") }
        #expect(content(night + late).usualHour == 23)
        #expect(ContentStats.hourOrder == Array(5...23) + Array(0...4))
    }

    // MARK: Words

    @Test func wordsTotalsAverageAndLongest() {
        let a = entry("2026-11-30", title: "Long title words", body: "# Title\n**Bold** words here.")
        let b = entry("2026-12-01", body: "Fomos à praia — 2 vezes")
        #expect(ContentStats.wordCount(a.body) == 4 && ContentStats.wordCount(b.body) == 5)
        #expect(ContentStats.wordCount("") == 0 && ContentStats.wordCount(" — \n\n - * ") == 0)

        let stats = content([b, a])
        #expect(stats.entryCount == 2 && stats.totalWords == 9 && stats.averageWords == 5)
        #expect(stats.longest == LongestEntry(id: b.id, words: 5))
        #expect(
            stats.wordsPerMonth == [
                MonthCount(month: month(2026, 11), count: 4), MonthCount(month: month(2026, 12), count: 5),
            ])
        // A tie goes to the newer entry: the later day, then the later writing time.
        let older = entry("2026-11-29", body: "one two three four five")
        let newer = entry("2026-12-01", created: "2026-12-14 22:00", body: "um dois três quatro cinco")
        #expect(content([newer, b, a, older]).longest == LongestEntry(id: newer.id, words: 5))

        let empty = content([])
        #expect(empty.entryCount == 0 && empty.totalWords == 0 && empty.averageWords == 0)
        #expect(empty.longest == nil && empty.wordsPerMonth.isEmpty && empty.mediaPerMonth.isEmpty)
    }

    // MARK: Places

    @Test func placesGroupWithin150Meters() {
        let a = entry("2026-12-01", places: [place("Casa", at: P)])
        let b = entry("2026-12-02", places: [place("Home", at: north(P, 100))])
        let c = entry("2026-12-03", places: [place("Casa", at: P), place("Visited place", at: rio)])
        let dd = entry("2026-12-04", places: [place("Visited place", at: north(rio, 40))])
        let e = entry("2026-12-05", places: [place("Work", at: ibirapuera)])
        let f = entry("2026-12-06", places: [place("Padaria", at: north(P, 167))])

        let stats = content([f, e, dd, c, b, a])
        #expect(stats.topPlaces.map(\.name) == ["Casa", "Padaria", "Work"])
        #expect(stats.topPlaces[0].entryIDs == [a, b, c].map(\.id))
        #expect(stats.topPlaces[0].center == P)
        #expect(stats.topPlaces.map(\.entryIDs) == [[a.id, b.id, c.id], [f.id], [e.id]])
    }

    @Test func placeNamesFoldAndCountOncePerEntry() {
        // One group at P. Folded, "Café" is in 3 entries and "Padaria" in 2; "Zeca" is 4 times in one entry.
        let names = [["Padaria"], ["Padaria"], ["Café"], [" cafe"], ["CAFÉ "], ["Zeca", "ZECA", "zéca", "Zéca"]]
        let days = daily("2026-12-01", "2026-12-06")
        let entries = names.enumerated().map { i, names in
            entry(days[i], places: names.enumerated().map { j, name in place(name, at: north(P, Double(i * 10 + j))) })
        }
        #expect(content(entries).topPlaces.map(\.name) == ["Café"])
        #expect(content(entries).topPlaces.map(\.entryIDs) == [entries.map(\.id)])

        // Home and Work show only when the group has no other name; a tie goes to the folded name A–Z.
        let generic = [
            entry("2026-12-01", places: [place("work", at: P)]), entry("2026-12-02", places: [place("HOME", at: P)]),
            entry("2026-12-03", places: [place("Visited place", at: P)]),
            entry("2026-12-04", places: [place("Visited Place", at: P)]),
            entry("2026-12-05", places: [place("visited place", at: P)]),
        ]
        #expect(content(generic).topPlaces.map(\.name) == ["HOME"])
        #expect(content(generic).topPlaces.map(\.entryIDs.count) == [5])
        let moreWork = generic + [entry("2026-12-06", places: [place("Work", at: north(P, 50))])]
        #expect(content(moreWork).topPlaces.map(\.name) == ["work"])
        // A group with no name but "Visited place" or a blank one is left out.
        let unnamed = [entry("2026-12-01", places: [place("  ", at: rio), place("Visited place", at: P)])]
        #expect(content(unnamed).topPlaces.isEmpty)
    }

    @Test func atMostTenPlaces() {
        // 12 places 10 km apart, input from "Lugar L" to "Lugar A"; "Lugar L" is in two entries.
        let letters = "LKJIHGFEDCBA".map(String.init)
        let days = daily("2026-12-01", "2026-12-12")
        var entries = letters.enumerated().map { i, letter in
            entry(days[i], places: [place("Lugar \(letter)", at: north(P, Double(i) * 10_000))])
        }
        entries.append(entry("2026-12-13", places: [place("Lugar L", at: P)]))

        let places = content(entries).topPlaces
        #expect(places.count == 10)
        #expect(places.map(\.name) == ["Lugar L"] + "ABCDEFGHI".map { "Lugar \($0)" })
    }

    // MARK: Moods

    @Test func moodWordsOncePerEntry() {
        let e1 = entry("2026-12-01", extras: [mood("Calm, Content · Family")])
        let e2 = entry("2026-12-02", extras: [mood("Calm · Home"), Extra(kind: "weather", text: "Sunny, Warm")])
        let e3 = entry("2026-11-15", extras: [mood("Stressed, Calm · Work")])
        let e4 = entry("2026-12-03", extras: [mood("Happy · X"), mood("Happy, Calm · Y")])
        let e5 = entry("2026-12-04", extras: [mood("· Family")])

        let stats = content([e1, e2, e3, e4, e5])
        #expect(
            stats.topMoods == [
                WordCount(word: "Calm", count: 4), WordCount(word: "Content", count: 1),
                WordCount(word: "Happy", count: 1), WordCount(word: "Stressed", count: 1),
            ])
        #expect(
            stats.moodMonths == [
                MoodMonth(month: month(2026, 11), word: "Calm", count: 1),
                MoodMonth(month: month(2026, 11), word: "Stressed", count: 1),
                MoodMonth(month: month(2026, 12), word: "Calm", count: 3),
                MoodMonth(month: month(2026, 12), word: "Content", count: 1),
                MoodMonth(month: month(2026, 12), word: "Happy", count: 1),
            ])

        // 8 distinct words: the top 6 stay, and the months show only those.
        let e6 = entry("2026-12-05", extras: [mood("Amazed, Brave, Excited, Grateful · Friends")])
        let eight = content([e1, e2, e3, e4, e5, e6])
        #expect(eight.topMoods.count == 6)
        #expect(eight.topMoods.map(\.word) == ["Calm", "Amazed", "Brave", "Content", "Excited", "Grateful"])
        #expect(Set(eight.moodMonths.map(\.word)) == Set(eight.topMoods.map(\.word)))
    }

    @Test func moodParserReadsBothSeparatorsAndLabelLessMoods() {
        #expect(ContentStats.moodWords([mood("Calm, Content · Family")]) == ["Calm", "Content"])
        #expect(ContentStats.moodWords([mood("Calm·Work")]) == ["Calm"])
        #expect(ContentStats.moodWords([mood(" Calm ,, Happy · A"), mood("Happy · B")]) == ["Calm", "Happy"])
        #expect(ContentStats.moodWords([mood("· Family"), mood(" , ·"), Extra(kind: "weather", text: "Sunny")]) == [])
        // The import writes a mood with no state as its context alone ("Family"); it counts as a mood word.
        #expect(ContentStats.moodWords([mood("Family")]) == ["Family"])
        let stats = content([
            entry("2026-12-01", extras: [mood("Family")]), entry("2026-12-02", extras: [mood("Calm · Family")]),
        ])
        #expect(stats.topMoods == [WordCount(word: "Calm", count: 1), WordCount(word: "Family", count: 1)])
    }

    @Test func moodWordsFoldCaseAndAccents() {
        let first = entry("2026-12-01", extras: [mood("Calm · X")])
        let second = entry("2026-12-02", extras: [mood("calm · Y")])
        let stats = content([second, first])
        #expect(stats.topMoods == [WordCount(word: "Calm", count: 2)])
        #expect(stats.moodMonths == [MoodMonth(month: month(2026, 12), word: "Calm", count: 2)])
        // Accents fold too, and two spellings in one entry count once; ties go A–Z by the folded word.
        let accents = content([
            entry("2026-11-30", extras: [mood("Ánimo, ánimo, Calm · Z")]), entry("2026-12-03", extras: [mood("animo")]),
        ])
        #expect(accents.topMoods == [WordCount(word: "Ánimo", count: 2), WordCount(word: "Calm", count: 1)])
        let mixed = content([entry("2026-12-01", extras: [mood("calm, Anxious")])])
        #expect(mixed.topMoods.map(\.word) == ["Anxious", "calm"])
    }

    // MARK: Photos

    @Test func photosAndVideosPerMonth() {
        let october = entry("2026-10-05", media: [photo(1)])
        var december = entry("2026-12-02")
        december.media = [
            MediaRef(link: pendingPhoto(2), type: .photo), MediaRef(link: photo(3), type: .photo),
            MediaRef(link: photo(4), type: .video), MediaRef(link: photo(5), type: .livePhoto),
        ]

        let stats = content([december, october])
        #expect(
            stats.mediaPerMonth == [
                MonthMedia(month: month(2026, 10), photos: 1, videos: 0),
                MonthMedia(month: month(2026, 11), photos: 0, videos: 0),
                MonthMedia(month: month(2026, 12), photos: 3, videos: 1),
            ])
        #expect(stats.photoCount == 4 && stats.videoCount == 1)
        // The months run through today's month, also with no entry in it.
        let octoberOnly = content([october])
        #expect(octoberOnly.mediaPerMonth.map(\.month) == [month(2026, 10), month(2026, 11), month(2026, 12)])
        #expect(octoberOnly.wordsPerMonth.map(\.month) == [month(2026, 10), month(2026, 11), month(2026, 12)])
    }

    // MARK: On this day

    @Test func onThisDayUsesJournalDays() {
        let today = d("2026-12-18")
        let lastYear = entry("2025-12-18", created: "2025-12-19 01:00")
        let sevenYears = entry("2019-12-18")
        let todayEntry = entry("2026-12-18")
        let dayBefore = entry("2025-12-17", created: "2025-12-18 00:30")
        let copy = entry("2024-12-18", conflictOf: sevenYears.id)

        let stats = content([sevenYears, todayEntry, dayBefore, copy, lastYear], today: today)
        #expect(stats.onThisDay.map(\.yearsAgo) == [1, 7])
        #expect(stats.onThisDay.map(\.id) == [lastYear.id, sevenYears.id])
        #expect(stats.onThisDay.first == PastEntry(id: lastYear.id, day: "2025-12-18", yearsAgo: 1))
        // Two entries on one past day: the newer first.
        let earlier = entry("2025-12-18", created: "2025-12-18 09:00")
        #expect(
            content([lastYear, earlier, sevenYears], today: today).onThisDay.map(\.id)
                == [lastYear.id, earlier.id, sevenYears.id])
    }

    @Test func onThisDayOnLeapDay() {
        let leapDay = entry("2024-02-29")
        let dayBefore = entry("2024-02-28")
        // On 29 February: the 29 February entries of earlier leap years.
        let leap = content([dayBefore, leapDay], today: d("2028-02-29"))
        #expect(leap.onThisDay == [PastEntry(id: leapDay.id, day: "2024-02-29", yearsAgo: 4)])
        // In other years 29 February does not show: 28 February shows only 28 February.
        let plain = content([dayBefore, leapDay], today: d("2027-02-28"))
        #expect(plain.onThisDay == [PastEntry(id: dayBefore.id, day: "2024-02-28", yearsAgo: 3)])
        #expect(content([leapDay], today: d("2027-03-01")).onThisDay.isEmpty)
    }

    // MARK: What counts

    @Test func copiesFutureAndMalformedDaysDoNotCount() {
        let base = [
            entry(
                "2026-12-01", media: [photo(1)], places: [place("Casa", at: P)], body: "Um dia bom",
                extras: [mood("Calm · Home")]),
            entry("2026-12-02", body: "Outro dia"),
        ]
        func full(_ day: String, conflictOf: UUID? = nil) -> Entry {
            entry(
                day, created: "2026-12-14 10:00", media: [photo(9)], places: [place("Praia", at: north(P, 5_000))],
                body: "Muitas palavras aqui hoje", extras: [mood("Happy · Beach")], conflictOf: conflictOf)
        }
        let others = [full("2026-12-03", conflictOf: base[0].id), full("2026-12-20"), full("x"), full("2026-02-30")]

        let stats = content(base + others)
        #expect(stats == content(base))
        #expect(stats.entryCount == 2 && stats.totalWords == 5 && stats.photoCount == 1 && stats.videoCount == 0)
        #expect(stats.topMoods == [WordCount(word: "Calm", count: 1)] && stats.topPlaces.map(\.name) == ["Casa"])
        #expect(stats.writtenCount == 2 && stats.writingHours[10] == 0)
    }

    // MARK: A large journal

    @Test func largeJournalStats() throws {
        let count = 850
        let points = (0..<300).map { north(P, Double($0) * 1_000) }
        let body = String(repeating: "Fomos à praia hoje. ", count: 50)
        let types: [MediaType] = [.photo, .video, .livePhoto, .photo]
        var mediaTotal = 0
        var entries: [Entry] = []
        for n in 0..<count {
            // 850 entries over the 1,100 days up to today.
            let day = today.adding(days: -(n * 1_099 / (count - 1))).text
            var e = entry(day, created: "\(day) 21:30", body: body, source: n % 5 == 0 ? "apple-journal:\(n)" : nil)
            e.media = (0..<(n % 3 == 0 ? 3 : 4)).map { MediaRef(link: photo(n * 4 + $0), type: types[$0]) }
            mediaTotal += e.media.count
            if n % 2 == 0 {
                let first = (n / 2) % 300
                let second = (n / 2 + 150) % 300
                e.places = [place("Lugar \(first)", at: points[first]), place("Lugar \(second)", at: points[second])]
            }
            if n % 3 == 0 { e.extras = [mood("Calm, Happy · Work")] }
            entries.append(e)
        }
        #expect(body.count == 1_000 && mediaTotal >= 3_000)

        var stats: JournalStats?
        let elapsed = ContinuousClock().measure {
            stats = JournalStats(entries: entries.reversed(), today: today)
        }
        print("OpenJournal timing, stats of \(count) entries with \(mediaTotal) photos and videos: \(elapsed)")
        let content = try #require(stats?.content)
        #expect(elapsed < .seconds(10))
        #expect(content.entryCount == count)
        #expect(content.photoCount + content.videoCount == mediaTotal && content.videoCount == count)
        #expect(content.totalWords == count * 200 && content.averageWords == 200)
        #expect(content.wordsPerMonth.reduce(0) { $0 + $1.count } == count * 200)
        #expect(content.mediaPerMonth.reduce(0) { $0 + $1.photos + $1.videos } == mediaTotal)
        #expect(content.topPlaces.count == 10 && content.topPlaces.allSatisfy { $0.entryIDs.count == 3 })
        #expect(content.topMoods == [WordCount(word: "Calm", count: 284), WordCount(word: "Happy", count: 284)])
        #expect(content.writtenCount == 680 && content.usualHour == 21)
    }
}
