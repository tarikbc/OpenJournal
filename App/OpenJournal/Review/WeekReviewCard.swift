import OpenJournalCore
import SwiftUI

/// The calendar's "Week in review" card on a Sunday, above the months: how many of the week's 7 journal days have an
/// entry, the week's moods, sleep, workouts and places (each only when there is one; the same lines as the review
/// entry, `WeekReview.factLines`), and "Write the weekly review", which opens a new entry on the Sunday with these
/// facts as bullets.
struct WeekReviewCard: View {
    let facts: WeekReviewFacts
    let sleepAverage: TimeInterval?
    let healthWorkouts: Int?
    let write: () -> Void

    private static let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    var body: some View {
        let lines = WeekReview.factLines(facts, sleepAverage: sleepAverage, healthWorkouts: healthWorkouts)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(WeekReviewCopy.title, systemImage: "calendar.badge.checkmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Text(WeekReviewCopy.daysWritten(facts.daysWritten))
                    .font(.title3.weight(.bold))
            }
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(lines, id: \.self) { line in
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Button(action: write) {
                Text(WeekReviewCopy.writeButton)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("writeReviewButton")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: Self.shape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("weekReviewCard")
    }
}

/// The card's words.
enum WeekReviewCopy {
    static let title = "Week in review"
    static let writeButton = "Write the weekly review"

    /// "5 of 7 days written".
    static func daysWritten(_ count: Int) -> String {
        "\(count) of 7 days written"
    }
}
