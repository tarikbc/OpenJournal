import OpenJournalCore
import SwiftUI

/// A mood that Apple's on-device model suggested for the entry Done just saved (`AppModel.offerMood(after:)`). In
/// memory only.
struct MoodDoneOffer: Identifiable, Equatable {
    /// This offer (a new one for each line).
    let id = UUID()
    /// The entry as Done saved it: "Add" saves over exactly this.
    let shown: Entry
    let suggestion: MoodSuggestion

    /// "Add mood: Happy · Fitness?".
    var text: String { MoodSuggestionsCopy.addMood(suggestion.checkIn) }
}

/// The Done line (plan call 7): at the bottom of the timeline, above "+", after Done saved an entry with no mood. It
/// shows the model's mood with "Add" and a dismiss button, for 10 seconds (`AppModel.moodDoneLineTime`; 30 while
/// VoiceOver runs) or until one of them is tapped. Nothing is added without a tap on "Add". VoiceOver reads its text
/// when it appears. Its background is opaque, so the cards behind it never show through.
struct MoodDoneLine: View {
    let offer: MoodDoneOffer
    let add: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(offer.text)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Add", action: add)
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .accessibilityIdentifier("moodDoneAdd")
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("moodDoneDismiss")
        }
        .padding(.leading, 16)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .background(Color(.tertiarySystemBackground), in: .capsule)
        .overlay(Capsule().strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("moodDoneLine")
        // Each new line is read out once.
        .task(id: offer.id) { AccessibilityNotification.Announcement(offer.text).post() }
    }
}
