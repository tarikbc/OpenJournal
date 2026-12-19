import OpenJournalCore
import SwiftUI
import UIKit

/// What the stress tile's sheet shows for the card's estimate: the level, each reason with the day's value next to the
/// usual one, and the days the usual values come from; without a level, one line that says why there is none. Reading
/// it changes nothing: only "Add to entry" changes the entry (`EditorDraft.toggle`, with `item`).
struct StressDetail: Equatable {
    let estimate: StressEstimate
    /// The card's stress tile: what "Add to entry" adds (nothing without a level).
    let item: DayItem

    /// One reason: its words ("Resting heart rate +6 bpm") and the day's value next to the usual one ("Resting 63 bpm ·
    /// usual 57 bpm"; nil when it would say the same as the words, as for the wrist temperature).
    struct Row: Equatable {
        let text: String
        let values: String?
    }

    static let notMedical = "An estimate for your journal, not a medical value."
    static let needsHRV =
        "OpenJournal needs \(StressModel.minimumHRVDays) days of HRV from your Apple Watch to estimate stress."
    static let noHRV = "No HRV for this day."

    /// "Add to entry", or "Remove from entry" when the entry has the estimate.
    static func addTitle(isAdded: Bool) -> String {
        isAdded ? "Remove from entry" : "Add to entry"
    }

    var level: StressLevel? {
        guard case .level(let level, _, _, _) = estimate else { return nil }
        return level
    }

    /// Only an estimate with a level can go into the entry.
    var canAdd: Bool { item.extra != nil }

    /// The sheet's one line without a level; nil with one.
    var message: String? {
        switch estimate {
        case .level: nil
        case .notEnoughData: Self.needsHRV
        case .noHRVForDay: Self.noHRV
        }
    }

    /// The reasons in the estimate's order (HRV, resting heart rate, sleep, wrist temperature, breathing rate), each
    /// with its first letter as a capital. Empty without a level.
    var rows: [Row] {
        guard case .level(_, let factors, _, _) = estimate else { return [] }
        return factors.map { factor in
            let text = factor.text.prefix(1).uppercased() + factor.text.dropFirst()
            let values = Self.values(factor)
            return Row(text: text, values: values.lowercased() == text.lowercased() ? nil : values)
        }
    }

    /// "Based on 19 Nov 2026 to 18 Dec 2026": the oldest and the newest of the 30 days before with HRV, in the locale's
    /// medium dates. Nil without a level.
    func basedOn(locale: Locale) -> String? {
        guard case .level(_, _, let from, let to) = estimate else { return nil }
        let first = EntryDay.dateTitle(from, style: .abbreviated, locale: locale)
        let last = EntryDay.dateTitle(to, style: .abbreviated, locale: locale)
        return "Based on \(first) to \(last)"
    }

    /// The day's value and the usual one in the factor's unit, rounded as the reasons are: "HRV 41 ms · usual 52 ms",
    /// "Resting 63 bpm · usual 57 bpm", "Sleep 5 h 10 min · usual 6 h 10 min", "Breathing 15.2 per minute · usual
    /// 14.0". The wrist temperature only as its change: "Wrist temperature +0.4 °C" ("−" U+2212 when cooler, "as usual"
    /// at 0.0). Decimals with ".", as in the reasons (`StressModel`), so a row never mixes two decimal marks.
    static func values(_ factor: StressFactor) -> String {
        switch factor.kind {
        case .hrv:
            return "HRV \(whole(factor.value)) ms · usual \(whole(factor.usual)) ms"
        case .resting:
            return "Resting \(whole(factor.value)) bpm · usual \(whole(factor.usual)) bpm"
        case .sleep:
            let slept = DayText.duration(factor.value) ?? "0 min"
            let usual = DayText.duration(factor.usual) ?? "0 min"
            return "Sleep \(slept) · usual \(usual)"
        case .wristTemperature:
            let tenths = whole((factor.value - factor.usual) * 10)
            guard tenths != 0 else { return "Wrist temperature as usual" }
            return "Wrist temperature \(tenths > 0 ? "+" : "")\(decimal(tenths)) °C"
        case .breathing:
            let value = decimal(whole(factor.value * 10))
            return "Breathing \(value) per minute · usual \(decimal(whole(factor.usual * 10)))"
        }
    }

    /// Rounded to a whole number; 0 for a number that is not finite or is out of range.
    private static func whole(_ value: Double) -> Int {
        guard value.isFinite, abs(value) < 1e9 else { return 0 }
        return Int(value.rounded())
    }

    /// Tenths as a number with one decimal: 152 → "15.2", -2 → "−0.2" (U+2212).
    private static func decimal(_ tenths: Int) -> String {
        let size = abs(tenths)
        return "\(tenths < 0 ? "\u{2212}" : "")\(size / 10).\(size % 10)"
    }
}

extension StressLevel {
    /// Calm colors, never red (plan call 5): Low teal, Normal the secondary gray, Elevated amber, High the app's
    /// indigo accent. Teal and amber are darker in light mode and lighter in dark mode, so each level keeps at least
    /// 3:1 against the card, its tiles and the sheet.
    var color: Color { Color(uiColor: uiColor) }

    var uiColor: UIColor {
        switch self {
        case .low: Self.adaptive(light: 0x00788A, dark: 0x40C8E0)
        case .normal: .secondaryLabel
        case .elevated: Self.adaptive(light: 0xB25F00, dark: 0xFFB340)
        case .high: UIColor(named: "AccentColor") ?? .systemIndigo
        }
    }

    private static func adaptive(light: Int, dark: Int) -> UIColor {
        UIColor { traits in rgb(traits.userInterfaceStyle == .dark ? dark : light) }
    }

    private static func rgb(_ value: Int) -> UIColor {
        UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}

/// The stress tile's sheet ("Stress"): the level, large and in its color; each reason with the day's value next to
/// the usual one; the days the usual values come from; and "An estimate for your journal, not a medical value.". Its
/// one button, "Add to entry" ("Remove from entry" when added), is the only way the estimate goes into the entry.
/// Without a level it shows only why there is none. It reads the card's model, so the lock (which clears the card)
/// leaves it nothing to show, and it closes.
struct StressDetailSheet: View {
    let model: YourDayModel
    let draft: EditorDraft

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    var body: some View {
        let detail = model.stressDetail
        NavigationStack {
            ScrollView {
                if let detail {
                    content(detail)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("stressDetail")
                }
            }
            .safeAreaBar(edge: .bottom) {
                if let detail, detail.canAdd {
                    addButton(detail)
                }
            }
            .navigationTitle("Stress")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("stressDetailDoneButton")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: detail == nil) { _, isGone in
            if isGone { dismiss() }
        }
    }

    private func content(_ detail: StressDetail) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if let level = detail.level {
                header(level)
                reasons(detail.rows)
                VStack(alignment: .leading, spacing: 6) {
                    if let basedOn = detail.basedOn(locale: locale) {
                        Text(basedOn)
                    }
                    Text(StressDetail.notMedical)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } else if let message = detail.message {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("stressMessage")
            }
        }
    }

    private func header(_ level: StressLevel) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.title2.weight(.semibold))
                .accessibilityHidden(true)
            Text(level.title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("stressLevel")
        }
        .foregroundStyle(level.color)
    }

    /// The reasons, a line between each, on the sheet's own background (so the secondary text keeps its contrast, also
    /// on the glass of the medium height); VoiceOver reads each one as a whole.
    private func reasons(_ rows: [StressDetail.Row]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 {
                    Divider()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.text)
                    if let values = row.values {
                        Text(values)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.values.map { "\(row.text). \($0)" } ?? row.text)
                .accessibilityIdentifier("stressFactor")
            }
        }
    }

    /// Adds the estimate to the entry, or takes it out again.
    private func addButton(_ detail: StressDetail) -> some View {
        Button {
            draft.toggle(detail.item)
        } label: {
            Text(StressDetail.addTitle(isAdded: draft.isAdded(detail.item)))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .accessibilityIdentifier("stressAddButton")
    }
}
