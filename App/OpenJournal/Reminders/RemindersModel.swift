import Foundation
import Observation
import UserNotifications

/// Settings › Journal › Reminders: the daily reminder switch and its time, and "Test now" for the bedtime check.
/// `AppModel` makes it at unlock and drops it on lock. Each change of the settings is stored at once
/// (`AppConfig.reminderSettings`) and calls `onChange`, which schedules the reminders again.
@MainActor @Observable
final class RemindersModel {
    private(set) var settings: ReminderSettings
    /// The app may not show notifications (denied in the Settings app).
    private(set) var notificationsOff = false
    /// The result of the last "Test now".
    private(set) var testResult: BedtimeCheck.Result?

    @ObservationIgnored private var config: AppConfig
    @ObservationIgnored private let center: any NotificationScheduling
    @ObservationIgnored private let marker: HabitMarker
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let onChange: @MainActor () -> Void

    init(
        config: AppConfig, center: any NotificationScheduling, marker: HabitMarker,
        now: @escaping () -> Date = Date.init, onChange: @escaping @MainActor () -> Void
    ) {
        self.config = config
        self.center = center
        self.marker = marker
        self.now = now
        self.onChange = onChange
        settings = config.reminderSettings
    }

    /// Reads the notification permission again (on appear, and back from the Settings app).
    func refresh() async {
        notificationsOff = await center.authorization() == .denied
    }

    /// On: asks for the notification permission first when the app has not asked yet. When it is not given, the
    /// switch stays off and `notificationsOff` is set.
    func setDaily(_ on: Bool) async {
        guard on else {
            store(ReminderSettings(dailyEnabled: false, minutes: settings.minutes))
            return
        }
        guard await allowed() else { return }
        store(ReminderSettings(dailyEnabled: true, minutes: settings.minutes))
    }

    /// The daily time, in minutes after midnight.
    func setMinutes(_ minutes: Int) {
        let minutes = ReminderSettings.clamped(minutes)
        guard minutes != settings.minutes else { return }
        store(ReminderSettings(dailyEnabled: settings.dailyEnabled, minutes: minutes))
    }

    /// Runs the bedtime check now, with the test reminder (it does not use up today's reminder). Asks for the
    /// notification permission first when the app has not asked yet.
    @discardableResult
    func testNow() async -> BedtimeCheck.Result {
        if await center.authorization() == .notDetermined { _ = await center.requestAuthorization() }
        let result = await BedtimeCheck.run(marker: marker, center: center, now: now(), test: true)
        notificationsOff = result == .notificationsOff
        testResult = result
        return result
    }

    // MARK: Helpers

    private func allowed() async -> Bool {
        let allowed: Bool
        switch await center.authorization() {
        case .notDetermined: allowed = await center.requestAuthorization()
        case let status: allowed = status.allowsReminders
        }
        notificationsOff = !allowed
        return allowed
    }

    private func store(_ new: ReminderSettings) {
        settings = new
        config.reminderSettings = new
        onChange()
    }
}

/// The words of the Reminders screen.
enum RemindersCopy {
    static let intro = "iOS does not tell apps when Sleep Focus turns on. A Shortcuts automation can. Set it up once:"
    static let steps = [
        "1. Open the Shortcuts app and tap Automation.",
        "2. Tap +, then choose Focus › Sleep › When Turning On.",
        "3. Choose Run Immediately.",
        "4. Add the action “Check today's journal” from OpenJournal.",
        "5. In Settings › Focus › Sleep, allow notifications from OpenJournal.",
    ]
    static let bedtimeFooter = "You can also use Charger › Is Connected. Then the check runs each time you charge."
    static let dailyFooter =
        "OpenJournal reminds you only when the day has no entry. The reminder shows the date, never your text."
    static let notificationsOff = "Notifications are off for OpenJournal. Turn them on in the Settings app."

    static func testResult(_ result: BedtimeCheck.Result) -> String {
        switch result {
        case .hasEntry: "Today has an entry. No reminder."
        case .reminded: "Reminder sent."
        case .alreadyReminded: "You already have a reminder for today."
        case .notificationsOff: notificationsOff
        }
    }

    /// A time of day for the time picker, on a fixed date (only the hour and the minute count).
    static func date(minutes: Int, calendar: Calendar = .current) -> Date {
        let minutes = ReminderSettings.clamped(minutes)
        let parts = DateComponents(year: 2001, month: 1, day: 1, hour: minutes / 60, minute: minutes % 60)
        return calendar.date(from: parts) ?? Date(timeIntervalSinceReferenceDate: 0)
    }

    /// The minutes after midnight of the time picker's `date`.
    static func minutes(of date: Date, calendar: Calendar = .current) -> Int {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
}
