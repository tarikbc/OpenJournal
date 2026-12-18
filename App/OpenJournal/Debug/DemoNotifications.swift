#if DEBUG
import Foundation
import UserNotifications

/// In-memory notifications for the `-uitest-memory` launch mode: no system prompt and nothing on the screen. A
/// request with no time counts as delivered at once; a timed one stays pending.
final class DemoNotifications: NotificationScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var status: UNAuthorizationStatus
    private var pending: [String] = []
    private var delivered: [String] = []

    init(status: UNAuthorizationStatus) {
        self.status = status
    }

    func authorization() async -> UNAuthorizationStatus { lock.withLock { status } }

    func requestAuthorization() async -> Bool {
        lock.withLock {
            if status == .notDetermined { status = .authorized }
            return status.allowsReminders
        }
    }

    func add(_ request: ReminderRequest) async throws {
        lock.withLock {
            pending.removeAll { $0 == request.id }
            if request.fireAt == nil {
                delivered.removeAll { $0 == request.id }
                delivered.append(request.id)
            } else {
                pending.append(request.id)
            }
        }
    }

    func pendingIDs() async -> [String] { lock.withLock { pending } }
    func deliveredIDs() async -> [String] { lock.withLock { delivered } }
    func removePending(_ ids: [String]) async { lock.withLock { pending.removeAll { ids.contains($0) } } }
    func removeDelivered(_ ids: [String]) async { lock.withLock { delivered.removeAll { ids.contains($0) } } }
}
#endif
