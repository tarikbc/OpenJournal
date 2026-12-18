import AppIntents
import Foundation
import OpenJournalCore

/// The bedtime check: sends one reminder when today's journal day has no entry. It reads only the plain day marker
/// (`HabitMarker`), never the journal: the journal key opens only with Face ID, and the check runs in the background,
/// usually with the iPhone locked. It never touches the Keychain or `AppModel`.
enum BedtimeCheck {
    enum Result: Equatable, Sendable {
        /// The marker has today's journal day: no reminder.
        case hasEntry
        /// A reminder was sent.
        case reminded
        /// Today already has a reminder (from this check, or the daily one is still in Notification Center).
        case alreadyReminded
        /// The app may not show notifications.
        case notificationsOff
    }

    /// The id of the reminder that "Test now" sends. It never uses up the day's reminder.
    static let testID = ReminderPlan.idPrefix + "test"

    /// Today is the journal day at `now` (before 5 a.m., the day before). A test (`test`) sends the reminder with
    /// `testID` even when today already has one, and does not store the day as reminded.
    static func run(
        marker: HabitMarker, center: any NotificationScheduling, now: Date, test: Bool = false,
        locale: Locale = .current
    ) async -> Result {
        let today = EntryDay.journalDay(for: now)
        let content = marker.read()
        if content.days.contains(today) { return .hasEntry }
        guard await center.authorization().allowsReminders else { return .notificationsOff }
        if !test {
            if content.lastNudgedDay == today { return .alreadyReminded }
            if await center.deliveredIDs().contains(ReminderPlan.id(for: today)) { return .alreadyReminded }
        }
        let reminder = ReminderPlan.request(day: today, fireAt: nil, locale: locale)
        let request = test
            ? ReminderRequest(id: testID, day: today, title: reminder.title, body: reminder.body, fireAt: nil)
            : reminder
        do {
            try await center.add(request)
        } catch {
            return .notificationsOff
        }
        if !test { try? marker.setLastNudged(today) }
        return .reminded
    }
}

/// "Check today's journal": an action for a Shortcuts automation (Focus › Sleep › When Turning On, or Charger › Is
/// Connected). It runs in the background, with no UI, and also while the iPhone is locked. It returns true when today
/// has an entry, so a shortcut can use the value.
struct CheckTodaysJournalIntent: AppIntent {
    static let title: LocalizedStringResource = "Check today's journal"
    static let description: IntentDescription? = IntentDescription("Sends a reminder when today has no journal entry.")
    static let supportedModes: IntentModes = [.background]
    /// The automation runs when Sleep Focus turns on, often with the iPhone locked. The action tells only whether today
    /// has an entry.
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let result = await BedtimeCheck.run(marker: HabitMarker(), center: SystemNotifications(), now: Date())
        return .result(value: result == .hasEntry)
    }
}

struct OpenJournalShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CheckTodaysJournalIntent(),
            phrases: ["Check today's journal in \(.applicationName)"],
            shortTitle: "Check today's journal",
            systemImageName: "book.closed")
    }
}
