import Foundation
import OpenJournalCore
import SwiftUI
import Testing
import UIKit
@testable import OpenJournal

/// The stress tile's detail sheet (`StressDetail`, `StressDetailSheet`): each reason with the day's value next to the
/// usual one, the days the estimate is based on, the one line of a sheet without a level, and its calm colors. Opening
/// the card or the sheet never changes the entry: only "Add to entry" does. The lock clears the card's stress. Only the
/// demo Health and made-up estimates: never the iPhone's Health.
@MainActor
struct StressDetailTests {
    private static let british = Locale(identifier: "en_GB")
    private static let day = "2026-12-19"
    /// 22:30 on 19 December 2026 on this iPhone's clock.
    private static var evening: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 22, minute: 30)) ?? Date()
    }

    /// The demo day's extra: what "Add to entry" writes.
    private static let demoExtra = Extra(
        kind: "stress", text: "Elevated · HRV \u{2212}12% · resting HR +3 bpm · sleep 6 h 5 min")

    private static func factor(_ kind: StressFactorKind, _ value: Double, usual: Double, _ text: String = "")
        -> StressFactor
    {
        StressFactor(kind: kind, value: value, usual: usual, z: 0, text: text)
    }

    /// All five reasons, with the plan's example numbers.
    private static let elevated = StressEstimate.level(
        .elevated,
        factors: [
            factor(.hrv, 41, usual: 52, "HRV 21% below your normal"),
            factor(.resting, 63, usual: 57, "resting heart rate +6 bpm"),
            factor(.sleep, 18_600, usual: 22_200, "slept 5 h 10 min, 1 h less than usual"),
            factor(.wristTemperature, 35.6, usual: 35.2, "wrist temperature +0.4 °C"),
            factor(.breathing, 15.2, usual: 14.0, "breathing rate +1.2 per minute"),
        ],
        baselineFrom: "2026-11-19", baselineTo: "2026-12-18")

    /// The sheet of `estimate` with the tile the card makes for it.
    private static func detail(_ estimate: StressEstimate) throws -> StressDetail {
        let item = try #require(
            DayItems.items(DayFacts(day: day, stress: estimate), locale: british, timeZone: .current).first)
        return StressDetail(estimate: estimate, item: item)
    }

    /// The card on the demo Health, read: its day is "Elevated".
    private static func demoCard(_ suite: String, day: String = Self.day) async throws -> YourDayModel {
        var config = AppConfig(defaults: try #require(UserDefaults(suiteName: suite)))
        config.yourDay = .on
        let card = YourDayModel(
            day: day, today: day, config: config, health: DemoHealth(), calendar: nil, places: nil, locale: british)
        await card.load()
        return card
    }

    // MARK: What the sheet shows

    /// Each reason (its first letter capital) with the day's value next to the usual one, in the factor's unit; the
    /// wrist temperature only as its change, so its row has one line. "Based on" the oldest and newest day with HRV,
    /// in the locale's medium dates.
    @Test func detailRows() throws {
        let detail = try Self.detail(Self.elevated)
        #expect(detail.level == .elevated)
        #expect(
            detail.rows == [
                StressDetail.Row(text: "HRV 21% below your normal", values: "HRV 41 ms · usual 52 ms"),
                StressDetail.Row(text: "Resting heart rate +6 bpm", values: "Resting 63 bpm · usual 57 bpm"),
                StressDetail.Row(
                    text: "Slept 5 h 10 min, 1 h less than usual", values: "Sleep 5 h 10 min · usual 6 h 10 min"),
                StressDetail.Row(text: "Wrist temperature +0.4 °C", values: nil),
                StressDetail.Row(
                    text: "Breathing rate +1.2 per minute", values: "Breathing 15.2 per minute · usual 14.0"),
            ])
        #expect(detail.basedOn(locale: Self.british) == "Based on 19 Nov 2026 to 18 Dec 2026")
        #expect(detail.message == nil)
        #expect(detail.canAdd)
        #expect(StressDetail.notMedical == "An estimate for your journal, not a medical value.")
        #expect(StressDetail.addTitle(isAdded: false) == "Add to entry")
        #expect(StressDetail.addTitle(isAdded: true) == "Remove from entry")

        // The values round as the reasons do; a cooler wrist has "−" (U+2212); decimals have ".", as the reasons.
        #expect(StressDetail.values(Self.factor(.hrv, 41.6, usual: 52.4)) == "HRV 42 ms · usual 52 ms")
        #expect(StressDetail.values(Self.factor(.wristTemperature, 35.6, usual: 35.2)) == "Wrist temperature +0.4 °C")
        #expect(
            StressDetail.values(Self.factor(.wristTemperature, 35.0, usual: 35.2))
                == "Wrist temperature \u{2212}0.2 °C")
        #expect(StressDetail.values(Self.factor(.wristTemperature, 35.22, usual: 35.2)) == "Wrist temperature as usual")
        #expect(
            StressDetail.values(Self.factor(.breathing, 15.25, usual: 14.0))
                == "Breathing 15.3 per minute · usual 14.0")
        #expect(
            StressDetail.values(Self.factor(.sleep, 26_100, usual: 27_000)) == "Sleep 7 h 15 min · usual 7 h 30 min")
    }

    /// Without a level the sheet has one line: why there is none. Nothing to add, no reasons, no dates.
    @Test func sheetWithoutALevel() throws {
        let cases: [(StressEstimate, String)] = [
            (.notEnoughData(hrvDays: 13), "OpenJournal needs 14 days of HRV from your Apple Watch to estimate stress."),
            (.notEnoughData(hrvDays: 1), "OpenJournal needs 14 days of HRV from your Apple Watch to estimate stress."),
            (.noHRVForDay, "No HRV for this day."),
        ]
        for (estimate, message) in cases {
            let detail = try Self.detail(estimate)
            #expect(detail.level == nil)
            #expect(detail.message == message)
            #expect(detail.rows.isEmpty)
            #expect(detail.basedOn(locale: Self.british) == nil)
            #expect(!detail.canAdd)
        }
    }

    /// Plan call 5: Low teal, Normal the secondary gray, Elevated amber, High the app's indigo accent; never red. In
    /// light and dark mode, also inside a sheet (the elevated level), each keeps at least 3:1 against the tile, the
    /// card and the sheet's backgrounds.
    @Test func levelColorsAreCalmAndReadable() {
        let backgrounds: [UIColor] = [
            .systemBackground, .secondarySystemBackground, .tertiarySystemBackground, .systemGroupedBackground,
            .secondarySystemGroupedBackground,
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for elevation in [UIUserInterfaceLevel.base, .elevated] {
                let traits = UITraitCollection { traits in
                    traits.userInterfaceStyle = style
                    traits.userInterfaceLevel = elevation
                }
                for level in StressLevel.allCases {
                    let color = level.uiColor.resolvedColor(with: traits)
                    #expect(!Self.isRed(color), "\(level) is red")
                    for background in backgrounds {
                        let ratio = Self.contrast(color, on: background.resolvedColor(with: traits))
                        #expect(ratio >= 3, "\(level), style \(style.rawValue), level \(elevation.rawValue): \(ratio)")
                    }
                }
            }
        }
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            #expect(
                StressLevel.normal.uiColor.resolvedColor(with: traits)
                    == UIColor.secondaryLabel.resolvedColor(with: traits))
            #expect(
                StressLevel.high.uiColor.resolvedColor(with: traits)
                    == UIColor(named: "AccentColor")?.resolvedColor(with: traits))
        }
    }

    // MARK: The draft

    /// Review focus 5: reading the card and opening its stress sheet (all it shows, drawn) never changes the entry: no
    /// change to keep, and Cancel closes. A sheet without a level has nothing to add.
    @Test func sheetNeverChangesTheDraft() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let sleep = Extra(kind: "sleep", text: "7 h asleep")
        let saved = Entry(
            id: UUID(), day: Self.day, timeZone: "UTC", createdAt: Self.evening, updatedAt: Self.evening,
            title: "Walk", body: "Walk", extras: [sleep])
        let entry = try await repository.save(saved, original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)

        let suite = "StressDetailTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let card = try await Self.demoCard(suite)
        let detail = try #require(card.stressDetail)
        #expect(detail.level == .elevated)
        #expect(detail.rows.count == 5)
        #expect(detail.basedOn(locale: Self.british) != nil)
        #expect(StressDetail.addTitle(isAdded: draft.isAdded(detail.item)) == "Add to entry")

        // The sheet itself, drawn.
        let host = UIHostingController(rootView: StressDetailSheet(model: card, draft: draft))
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        host.view.layoutIfNeeded()

        for estimate in [StressEstimate.notEnoughData(hrvDays: 9), .noHRVForDay] {
            let other = try Self.detail(estimate)
            #expect(!other.canAdd)
            draft.toggle(other.item)
        }

        #expect(draft.extras == [sleep])
        #expect(!draft.hasUnsavedChanges)
        #expect(!draft.hasChangesToKeep)
        try await draft.save()
        #expect(repository.entries == [entry])
        #expect(draft.cancel() == .close)
    }

    /// "Add to entry" adds the estimate's extra (the button then says "Remove from entry", and the tile shows it
    /// added); a second tap takes it out again. Saved, the entry keeps it.
    @Test func addFromSheetAddsTheExtra() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let draft = EditorDraft(repository: repository, entry: nil, now: Self.evening, day: Self.day)

        let suite = "StressDetailTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let card = try await Self.demoCard(suite)
        let detail = try #require(card.stressDetail)
        let tile = try #require(card.items.first { $0.kind == .stress })

        draft.toggle(detail.item)
        #expect(draft.extras == [Self.demoExtra])
        #expect(draft.isAdded(detail.item))
        #expect(draft.isAdded(tile))
        #expect(StressDetail.addTitle(isAdded: draft.isAdded(detail.item)) == "Remove from entry")
        #expect(draft.hasChangesToKeep)

        draft.toggle(detail.item)
        #expect(draft.extras.isEmpty)
        #expect(StressDetail.addTitle(isAdded: draft.isAdded(detail.item)) == "Add to entry")

        draft.toggle(detail.item)
        try await draft.save()
        #expect(repository.entries.first?.extras == [Self.demoExtra])
    }

    // MARK: The lock

    /// The lock clears the card (`YourDayModel.clear()`): its stress estimate goes with the rest, so the tile, the
    /// sheet and the mood context have nothing. Mutation-checked: without the clear of the estimate, this fails.
    @Test func lockClearsStress() async throws {
        let suite = "StressDetailTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let card = try await Self.demoCard(suite)
        guard case .level(.elevated, _, _, _)? = card.stress else {
            Issue.record("no level: \(String(describing: card.stress))")
            return
        }
        #expect(card.stressLevel == .elevated)
        #expect(card.stressDetail != nil)

        card.clear()
        #expect(card.stress == nil)
        #expect(card.stressLevel == nil)
        #expect(card.stressDetail == nil)
        #expect(card.items.isEmpty)
    }

    // MARK: Contrast

    private static func rgba(_ color: UIColor) -> (r: Double, g: Double, b: Double, a: Double) {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b), Double(a))
    }

    /// WCAG relative luminance of an sRGB color.
    private static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// The WCAG contrast ratio of `foreground` (drawn over `background`, with its alpha) and `background`.
    private static func contrast(_ foreground: UIColor, on background: UIColor) -> Double {
        let f = rgba(foreground)
        let b = rgba(background)
        let mixed = (f.r * f.a + b.r * (1 - f.a), f.g * f.a + b.g * (1 - f.a), f.b * f.a + b.b * (1 - f.a))
        let one = luminance(mixed.0, mixed.1, mixed.2)
        let two = luminance(b.r, b.g, b.b)
        return (max(one, two) + 0.05) / (min(one, two) + 0.05)
    }

    /// A saturated color with a red hue (under 18° or over 331°).
    private static func isRed(_ color: UIColor) -> Bool {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return saturation > 0.25 && (hue < 0.05 || hue > 0.92)
    }
}
