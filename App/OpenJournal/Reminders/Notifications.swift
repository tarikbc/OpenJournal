import Foundation
import OpenJournalCore
import UserNotifications

/// The local notifications the reminders use. `SystemNotifications` is the iPhone's; tests use a fake.
protocol NotificationScheduling: Sendable {
    func authorization() async -> UNAuthorizationStatus
    /// Shows the system prompt when the app has not asked yet. True when reminders may show.
    func requestAuthorization() async -> Bool
    /// Adds (or replaces, for the same id) a reminder.
    func add(_ request: ReminderRequest) async throws
    func pendingIDs() async -> [String]
    func deliveredIDs() async -> [String]
    func removePending(_ ids: [String]) async
    func removeDelivered(_ ids: [String]) async
}

/// `UNUserNotificationCenter.current()`. A reminder carries only its journal day (`userInfo["day"]`) for the tap.
struct SystemNotifications: NotificationScheduling {
    private var center: UNUserNotificationCenter { .current() }

    func authorization() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func add(_ request: ReminderRequest) async throws {
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.body = request.body
        content.sound = .default
        content.interruptionLevel = .active
        content.userInfo = [NotificationRouter.dayKey: request.day]
        let trigger = request.fireAt.map { UNCalendarNotificationTrigger(dateMatching: $0, repeats: false) }
        try await center.add(UNNotificationRequest(identifier: request.id, content: content, trigger: trigger))
    }

    func pendingIDs() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
    }

    func deliveredIDs() async -> [String] {
        await center.deliveredNotifications().map(\.request.identifier)
    }

    func removePending(_ ids: [String]) async {
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    func removeDelivered(_ ids: [String]) async {
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}

/// The notification center's delegate (set in `AppDelegate`'s `didFinishLaunching`). A tap on a reminder opens its
/// journal day through `AppModel.open(day:)`: a new entry when the day is still empty, else its entry or its list.
/// While the journal is locked the day opens after Face ID. A day that comes before the model exists waits for it.
@MainActor
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()
    nonisolated static let dayKey = "day"

    weak var model: AppModel? {
        didSet { openWaitingDay() }
    }

    /// A tapped day that came before `model` was set.
    private(set) var waitingDay: String?

    override init() {
        super.init()
    }

    /// A tap on a reminder with this `userInfo`. Anything but a valid "yyyy-MM-dd" in `day` opens nothing.
    func handle(userInfo: [AnyHashable: Any]) {
        open(day: userInfo[Self.dayKey] as? String)
    }

    private func open(day: String?) {
        guard let day, let target = CalendarDay(day) else { return }
        if let model {
            model.open(day: target.text)
        } else {
            waitingDay = target.text
        }
    }

    private func openWaitingDay() {
        guard let model, let day = waitingDay else { return }
        waitingDay = nil
        model.open(day: day)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let day = response.notification.request.content.userInfo[Self.dayKey] as? String
        await open(day: day)
    }

    /// How a reminder that comes while the app is open shows: as a banner too, but only in the list while the editor
    /// is open on the reminder's day (that day is being written). "Test now" (`BedtimeCheck.testID`) always shows its
    /// banner.
    nonisolated static func presentation(
        id: String, day: String?, editorDay: String?
    ) -> UNNotificationPresentationOptions {
        if id != BedtimeCheck.testID, let day, day == editorDay { return [.list] }
        return [.banner, .list]
    }

    /// `presentation(id:day:editorDay:)` for a request as the notification center gives it.
    nonisolated static func presentation(
        for request: UNNotificationRequest, editorDay: String?
    ) -> UNNotificationPresentationOptions {
        presentation(
            id: request.identifier, day: request.content.userInfo[dayKey] as? String, editorDay: editorDay)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let request = notification.request
        let editorDay = await model?.openEditorDay
        return Self.presentation(for: request, editorDay: editorDay)
    }
}
