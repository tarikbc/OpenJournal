import Foundation
import OpenJournalCore
import Testing
import UserNotifications
@testable import OpenJournal

/// The bedtime reminder: the plain day marker, the daily plan (journal days, the 5 a.m. rule, 14 days ahead), the
/// bedtime check that the "Check today's journal" action runs, the Reminders settings, and a tap that opens the day.
/// Every test uses `FakeNotifications` and a marker in a temporary folder: never the iPhone's notification center or
/// the real marker folder.
@MainActor
struct RemindersTests {
    /// "yyyy-MM-dd HH:mm" on this iPhone's clock.
    static func at(_ text: String) -> Date {
        let parts = text.split(whereSeparator: { $0 == "-" || $0 == " " || $0 == ":" }).compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard parts.count == 5,
            let date = calendar.date(
                from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4]))
        else { preconditionFailure("not a time: \(text)") }
        return date
    }

    private static let daily = ReminderSettings(dailyEnabled: true, minutes: 1350)

    private static func defaults() -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: "RemindersTests-\(UUID().uuidString)") else {
            preconditionFailure("no defaults")
        }
        return defaults
    }

    // MARK: Marker

    /// The file is not encrypted and can be read while the iPhone is locked: it keeps only yesterday, today and
    /// tomorrow (the check reads today; a day around it covers a clock or time zone change).
    @Test func markerKeepsOnlyTheDaysAroundToday() throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        try marker.setLastNudged("2026-12-17")
        try marker.update(
            daysWithEntries: ["2026-12-01", "2026-12-16", "2026-12-17", "2026-12-18", "2026-12-19", "2026-12-20", "x"],
            today: "2026-12-18")
        // 12-16 is one day too old, and 12-20 is one day too far.
        #expect(
            marker.read()
                == HabitMarker.Content(days: ["2026-12-17", "2026-12-18", "2026-12-19"], lastNudgedDay: "2026-12-17"))
        // An update keeps the reminded day; a new reminded day keeps the days.
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        try marker.setLastNudged("2026-12-18")
        #expect(marker.read() == HabitMarker.Content(days: ["2026-12-18"], lastNudgedDay: "2026-12-18"))
    }

    @Test func markerReadsEmptyWhenMissingOrBroken() throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        #expect(marker.read() == .empty)
        try FileManager.default.createDirectory(at: marker.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: marker.fileURL)
        #expect(marker.read() == .empty)
        // A broken file is replaced at the next update.
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        #expect(marker.read().days == ["2026-12-18"])
    }

    @Test func markerOutsideTheStore() throws {
        let store = AppModel.defaultStoreDirectory.standardizedFileURL.pathComponents
        let folder = HabitMarker.defaultDirectory.standardizedFileURL.pathComponents
        #expect(!folder.starts(with: store))
        #expect(folder.last == "OpenJournal-reminders")
        #expect(HabitMarker().directory == HabitMarker.defaultDirectory)

        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        // Read the values again from the disk (a URL caches them).
        let file = try URL(fileURLWithPath: marker.fileURL.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        let directory = try URL(fileURLWithPath: marker.directory.path, isDirectory: true)
            .resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(file.isExcludedFromBackup == true)
        #expect(directory.isExcludedFromBackup == true)
        // The file holds journal days only.
        #expect(try String(contentsOf: marker.fileURL, encoding: .utf8) == #"{"days":["2026-12-18"]}"#)
        #expect(!LocalStore.holdsData(in: marker.directory))
    }

    // MARK: Daily plan

    @Test func planSkipsDaysWithEntries() {
        let plan = ReminderPlan.requests(
            daysWithEntries: ["2026-12-18"], settings: Self.daily, now: Self.at("2026-12-18 20:00"))
        #expect(plan.count == 13)
        #expect(plan.first?.id == "oj.bedtime.2026-12-19")
        #expect(plan.first?.day == "2026-12-19")
        #expect(plan.first?.fireAt == DateComponents(year: 2026, month: 12, day: 19, hour: 22, minute: 30))
        #expect(plan.last?.day == "2026-12-31")
        #expect(Set(plan.map(\.id)).count == 13)
        // A filled day in the middle is skipped too.
        let filled = ReminderPlan.requests(
            daysWithEntries: ["2026-12-18", "2026-12-25"], settings: Self.daily, now: Self.at("2026-12-18 20:00"))
        #expect(filled.count == 12)
        #expect(!filled.contains { $0.day == "2026-12-25" })
    }

    @Test func planDropsPassedTimes() {
        let plan = ReminderPlan.requests(daysWithEntries: [], settings: Self.daily, now: Self.at("2026-12-18 23:00"))
        #expect(plan.count == 13)
        #expect(plan.first?.id == "oj.bedtime.2026-12-19")
        // Before 22:30 today's reminder is still in the plan.
        let early = ReminderPlan.requests(daysWithEntries: [], settings: Self.daily, now: Self.at("2026-12-18 22:29"))
        #expect(early.count == 14)
        #expect(early.first?.id == "oj.bedtime.2026-12-18")
    }

    @Test func afterMidnightPlanUsesJournalDay() {
        // 00:30 on the 19th is still the journal day of the 18th; its 22:30 has passed.
        let plan = ReminderPlan.requests(daysWithEntries: [], settings: Self.daily, now: Self.at("2026-12-19 00:30"))
        #expect(plan.count == 13)
        #expect(!plan.contains { $0.day == "2026-12-18" })
        #expect(plan.first?.day == "2026-12-19")
        #expect(plan.first?.fireAt == DateComponents(year: 2026, month: 12, day: 19, hour: 22, minute: 30))
        #expect(plan.last?.day == "2026-12-31")
    }

    @Test func earlyMorningTimeFiresNextDate() {
        let oneAM = ReminderSettings(dailyEnabled: true, minutes: 60)
        let plan = ReminderPlan.requests(daysWithEntries: [], settings: oneAM, now: Self.at("2026-12-18 20:00"))
        #expect(plan.count == 14)
        #expect(plan.first?.day == "2026-12-18")
        #expect(plan.first?.fireAt == DateComponents(year: 2026, month: 12, day: 19, hour: 1, minute: 0))
        // At 00:30 the reminder for the 18th (at 01:00 on the 19th) is still ahead.
        let late = ReminderPlan.requests(daysWithEntries: [], settings: oneAM, now: Self.at("2026-12-19 00:30"))
        #expect(late.first?.day == "2026-12-18")
        #expect(late.first?.fireAt == DateComponents(year: 2026, month: 12, day: 19, hour: 1, minute: 0))
        // 04:59 is still after midnight; 05:00 is the earliest time on the day itself.
        let lateNight = ReminderSettings(dailyEnabled: true, minutes: 299)
        #expect(
            ReminderPlan.requests(daysWithEntries: [], settings: lateNight, now: Self.at("2026-12-18 20:00")).first?
                .fireAt == DateComponents(year: 2026, month: 12, day: 19, hour: 4, minute: 59))
        let five = ReminderSettings(dailyEnabled: true, minutes: 300)
        let morning = ReminderPlan.requests(daysWithEntries: [], settings: five, now: Self.at("2026-12-18 04:00"))
        #expect(morning.first?.day == "2026-12-18")
        #expect(morning.first?.fireAt == DateComponents(year: 2026, month: 12, day: 18, hour: 5, minute: 0))
    }

    @Test func planOffWhenDisabled() async {
        let off = ReminderSettings(dailyEnabled: false, minutes: 1350)
        #expect(ReminderPlan.requests(daysWithEntries: [], settings: off, now: Self.at("2026-12-18 20:00")).isEmpty)
        let center = FakeNotifications()
        center.setPending(["oj.bedtime.2026-12-19", "oj.bedtime.2026-12-20", "other.app.id"])
        await ReminderPlan.reschedule(
            daysWithEntries: [], settings: off, now: Self.at("2026-12-18 20:00"), center: center)
        #expect(center.removedPending.sorted() == ["oj.bedtime.2026-12-19", "oj.bedtime.2026-12-20"])
        #expect(center.pending == ["other.app.id"])
        #expect(center.added.isEmpty)
    }

    @Test func rescheduleKeepsOneReminderADay() async {
        let center = FakeNotifications()
        // From before: a pending reminder for a day that has an entry now, and delivered ones.
        center.setPending(["oj.bedtime.2026-12-20"])
        center.setDelivered(["oj.bedtime.2026-12-17", "oj.bedtime.2026-12-18", "oj.bedtime.test"])
        await ReminderPlan.reschedule(
            daysWithEntries: ["2026-12-17", "2026-12-20"], settings: Self.daily, now: Self.at("2026-12-18 20:00"),
            alreadyReminded: ["2026-12-19"], center: center)
        #expect(center.removedPending == ["oj.bedtime.2026-12-20"])
        // The delivered reminder of the day that now has an entry goes; the others stay.
        #expect(center.removedDelivered == ["oj.bedtime.2026-12-17"])
        // No second reminder for the 18th (delivered) or the 19th (reminded by the bedtime check).
        let days = center.added.map(\.day)
        #expect(!days.contains("2026-12-18") && !days.contains("2026-12-19") && !days.contains("2026-12-20"))
        #expect(days.first == "2026-12-21")
        #expect(days.count == 11)
        // With notifications off nothing is added, but stale reminders still go.
        let denied = FakeNotifications(status: .denied)
        denied.setPending(["oj.bedtime.2026-12-20"])
        await ReminderPlan.reschedule(
            daysWithEntries: ["2026-12-20"], settings: Self.daily, now: Self.at("2026-12-18 20:00"), center: denied)
        #expect(denied.removedPending == ["oj.bedtime.2026-12-20"])
        #expect(denied.added.isEmpty)
    }

    @Test func notificationTextHasOnlyTheDate() {
        let request = ReminderPlan.request(day: "2026-12-18", fireAt: nil, locale: Locale(identifier: "en_US"))
        #expect(request.title == "Write about your day")
        #expect(request.body == "Friday, December 18 has no entry yet.")
        #expect(request.id == "oj.bedtime.2026-12-18")
        #expect(request.fireAt == nil)
        // The date is the timeline header's, in the iPhone's language.
        let portuguese = Locale(identifier: "pt_BR")
        #expect(
            ReminderPlan.request(day: "2026-12-18", fireAt: nil, locale: portuguese).body
                == "\(EntryDay.headerTitle("2026-12-18", locale: portuguese)) has no entry yet.")
    }

    // MARK: Bedtime check

    @Test func checkRemindsOnce() async throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let center = FakeNotifications()
        let now = Self.at("2026-12-18 23:10")
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: now) == .reminded)
        #expect(center.added.count == 1)
        #expect(center.added.first?.id == "oj.bedtime.2026-12-18")
        #expect(center.added.first?.day == "2026-12-18")
        #expect(center.added.first?.fireAt == nil)
        #expect(marker.read().lastNudgedDay == "2026-12-18")
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: now) == .alreadyReminded)
        // Cleared from Notification Center: the check still reminded today.
        center.setDelivered([])
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: now) == .alreadyReminded)
        #expect(center.added.count == 1)
    }

    @Test func checkSilentWhenDayHasEntry() async throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        let center = FakeNotifications()
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: Self.at("2026-12-18 23:10")) == .hasEntry)
        #expect(center.added.isEmpty)
        #expect(marker.read().lastNudgedDay == nil)
        // The intent's value: true only for a day with an entry.
        #expect(CheckTodaysJournalIntent.supportedModes == [.background])
        #expect(CheckTodaysJournalIntent.authenticationPolicy == .alwaysAllowed)
    }

    @Test func checkAfterMidnightUsesJournalDay() async throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        let center = FakeNotifications()
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: Self.at("2026-12-19 00:30")) == .hasEntry)
        #expect(center.added.isEmpty)

        // An entry on the 19th only: at 00:30 the 18th is still today, and it has none.
        let other = HabitMarker.temporary()
        defer { other.cleanUp() }
        try other.update(daysWithEntries: ["2026-12-19"], today: "2026-12-19")
        #expect(await BedtimeCheck.run(marker: other, center: center, now: Self.at("2026-12-19 00:30")) == .reminded)
        #expect(center.added.map(\.id) == ["oj.bedtime.2026-12-18"])
    }

    @Test func checkSkipsWhenFallbackDelivered() async {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let center = FakeNotifications()
        center.setDelivered(["oj.bedtime.2026-12-18"])
        let now = Self.at("2026-12-18 23:10")
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: now) == .alreadyReminded)
        #expect(center.added.isEmpty)
        #expect(marker.read().lastNudgedDay == nil)
        // Yesterday's reminder does not count for today.
        let yesterday = FakeNotifications()
        yesterday.setDelivered(["oj.bedtime.2026-12-17"])
        #expect(await BedtimeCheck.run(marker: marker, center: yesterday, now: now) == .reminded)
    }

    @Test func checkWithNotificationsOff() async {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        for status in [UNAuthorizationStatus.denied, .notDetermined] {
            let center = FakeNotifications(status: status)
            #expect(
                await BedtimeCheck.run(marker: marker, center: center, now: Self.at("2026-12-18 23:10"))
                    == .notificationsOff)
            #expect(center.added.isEmpty)
            // The action never shows the permission prompt.
            #expect(center.authorizationRequests == 0)
        }
        #expect(marker.read().lastNudgedDay == nil)
    }

    @Test func testRunDoesNotUseUpTheDay() async {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let center = FakeNotifications()
        let now = Self.at("2026-12-18 23:10")
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: now, test: true) == .reminded)
        #expect(center.added.map(\.id) == ["oj.bedtime.test"])
        #expect(center.added.first?.day == "2026-12-18")
        #expect(marker.read().lastNudgedDay == nil)
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: now) == .reminded)
        #expect(center.added.map(\.id) == ["oj.bedtime.test", "oj.bedtime.2026-12-18"])
        // A test after the day's reminder still sends the test reminder.
        #expect(await BedtimeCheck.run(marker: marker, center: center, now: now, test: true) == .reminded)
        #expect(center.added.count == 3)
    }

    // MARK: Settings

    @Test func settingsDefaultToOffAt2230() {
        var config = AppConfig(defaults: Self.defaults())
        #expect(config.reminderSettings == ReminderSettings(dailyEnabled: false, minutes: 1350))
        config.reminderSettings = ReminderSettings(dailyEnabled: true, minutes: 1290)
        #expect(config.reminderSettings == ReminderSettings(dailyEnabled: true, minutes: 1290))
        config.reminderSettings = ReminderSettings(dailyEnabled: true, minutes: 1440)
        #expect(config.reminderSettings.minutes == 1350)
        #expect(RemindersCopy.minutes(of: RemindersCopy.date(minutes: 1290)) == 1290)
        #expect(RemindersCopy.minutes(of: RemindersCopy.date(minutes: 0)) == 0)
    }

    @Test func dailySwitchAsksForPermission() async {
        let defaults = Self.defaults()
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let changes = Counter()

        // Not asked yet, and allowed: on, stored, scheduled.
        let center = FakeNotifications(status: .notDetermined, grants: true)
        let model = RemindersModel(
            config: AppConfig(defaults: defaults), center: center, marker: marker, onChange: { changes.value += 1 })
        await model.setDaily(true)
        #expect(center.authorizationRequests == 1)
        #expect(model.settings.dailyEnabled && !model.notificationsOff)
        #expect(AppConfig(defaults: defaults).reminderSettings.dailyEnabled)
        #expect(changes.value == 1)
        model.setMinutes(21 * 60)
        #expect(AppConfig(defaults: defaults).reminderSettings == ReminderSettings(dailyEnabled: true, minutes: 1260))
        #expect(changes.value == 2)
        await model.setDaily(false)
        #expect(!AppConfig(defaults: defaults).reminderSettings.dailyEnabled)
        #expect(changes.value == 3)

        // Not allowed: the switch stays off.
        let refused = FakeNotifications(status: .notDetermined, grants: false)
        let denied = RemindersModel(
            config: AppConfig(defaults: defaults), center: refused, marker: marker, onChange: { changes.value += 1 })
        await denied.setDaily(true)
        #expect(!denied.settings.dailyEnabled && denied.notificationsOff)
        #expect(!AppConfig(defaults: defaults).reminderSettings.dailyEnabled)
        #expect(changes.value == 3)
        // Denied before: no prompt, still off.
        await denied.setDaily(true)
        #expect(refused.authorizationRequests == 1)
        #expect(!denied.settings.dailyEnabled)
        await denied.refresh()
        #expect(denied.notificationsOff)
    }

    @Test func testNowSendsTheTestReminder() async throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let center = FakeNotifications(status: .notDetermined, grants: true)
        let model = RemindersModel(
            config: AppConfig(defaults: Self.defaults()), center: center, marker: marker,
            now: { Self.at("2026-12-18 23:10") }, onChange: {})
        #expect(await model.testNow() == .reminded)
        #expect(center.authorizationRequests == 1)
        #expect(center.added.map(\.id) == [BedtimeCheck.testID])
        #expect(model.testResult == .reminded)
        #expect(RemindersCopy.testResult(.reminded) == "Reminder sent.")
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        #expect(await model.testNow() == .hasEntry)
        #expect(RemindersCopy.testResult(.hasEntry) == "Today has an entry. No reminder.")

        let off = RemindersModel(
            config: AppConfig(defaults: Self.defaults()), center: FakeNotifications(status: .denied),
            marker: HabitMarker.temporary(), now: { Self.at("2026-12-18 23:10") }, onChange: {})
        #expect(await off.testNow() == .notificationsOff)
        #expect(off.notificationsOff)
    }

    // MARK: Tap

    @Test func tapOpensThatDay() async throws {
        let rig = try ReminderRig()
        let model = rig.model(currentDate: { Self.at("2026-12-18 20:00") })
        await model.unlock()
        #expect(model.screen == .journal)
        let router = NotificationRouter()
        router.model = model
        router.handle(userInfo: ["day": "2026-12-17"])
        #expect(model.habitRoute == .newEntry(day: "2026-12-17"))
        model.clearRoute()
        for userInfo: [AnyHashable: Any] in [["day": "x"], ["day": "2026-02-31"], ["day": 17], [:]] {
            router.handle(userInfo: userInfo)
            #expect(model.habitRoute == nil)
        }
        // A day that has an entry now opens the entry.
        let saved = try await #require(model.repository).save(
            Entry(
                id: UUID(), day: "2026-12-16", timeZone: TimeZone.current.identifier,
                createdAt: Self.at("2026-12-16 21:00"), updatedAt: Self.at("2026-12-16 21:00"), body: "Text."),
            original: nil)
        router.handle(userInfo: ["day": "2026-12-16"])
        #expect(model.habitRoute == .entry(saved.id))
        model.clearRoute()

        // A tap that comes before the app's model waits for it.
        let early = NotificationRouter()
        early.handle(userInfo: ["day": "2026-12-15"])
        #expect(early.waitingDay == "2026-12-15")
        early.model = model
        #expect(early.waitingDay == nil)
        #expect(model.habitRoute == .newEntry(day: "2026-12-15"))
    }
}

@MainActor
private final class Counter {
    var value = 0
}

/// A set-up app on an in-memory server with fake notifications and a temporary marker.
@MainActor
private struct ReminderRig {
    let vault = MemoryVault()
    let api = InMemoryJournalAPI()
    let defaults: UserDefaults
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("RemindersTests-\(UUID().uuidString)", isDirectory: true)
    let notifications = FakeNotifications()
    let marker = HabitMarker.temporary()

    init() throws {
        guard let defaults = UserDefaults(suiteName: "RemindersTests-\(UUID().uuidString)") else {
            preconditionFailure("no defaults")
        }
        self.defaults = defaults
        var config = AppConfig(defaults: defaults)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = URL(string: "https://immich.example.test")
        try vault.storeJournalKey(.generate())
        try vault.store("token", for: .deviceToken)
        try vault.store("immich", for: .immichAPIKey)
    }

    func model(currentDate: @escaping () -> Date) -> AppModel {
        let api = api
        return AppModel(
            vault: vault, config: AppConfig(defaults: defaults), storeDirectory: directory,
            makeAPI: { _, _ in api }, makeKeyringServer: { _, _ in api }, currentDate: currentDate,
            notificationCenter: NotificationCenter(), notifications: notifications, marker: marker)
    }
}

/// Records the reminders the app adds and removes, as the notification center keeps them: a request with no time is
/// delivered at once; an add with the id of a pending request replaces it. Never the iPhone's notification center.
final class FakeNotifications: NotificationScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: UNAuthorizationStatus
    private let grants: Bool
    private var _added: [ReminderRequest] = []
    private var _pending: [String] = []
    private var _delivered: [String] = []
    private var _removedPending: [String] = []
    private var _removedDelivered: [String] = []
    private var _authorizationRequests = 0

    /// `grants`: the answer to the permission prompt when `status` is `.notDetermined`.
    init(status: UNAuthorizationStatus = .authorized, grants: Bool = true) {
        _status = status
        self.grants = grants
    }

    var status: UNAuthorizationStatus {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }

    /// Every add, in order.
    var added: [ReminderRequest] { lock.withLock { _added } }
    var pending: [String] { lock.withLock { _pending } }
    var delivered: [String] { lock.withLock { _delivered } }
    var removedPending: [String] { lock.withLock { _removedPending } }
    var removedDelivered: [String] { lock.withLock { _removedDelivered } }
    var authorizationRequests: Int { lock.withLock { _authorizationRequests } }

    func setPending(_ ids: [String]) { lock.withLock { _pending = ids } }
    func setDelivered(_ ids: [String]) { lock.withLock { _delivered = ids } }

    func authorization() async -> UNAuthorizationStatus { status }

    func requestAuthorization() async -> Bool {
        lock.withLock {
            _authorizationRequests += 1
            if _status == .notDetermined { _status = grants ? .authorized : .denied }
            return _status.allowsReminders
        }
    }

    func add(_ request: ReminderRequest) async throws {
        lock.withLock {
            _added.append(request)
            _pending.removeAll { $0 == request.id }
            if request.fireAt == nil {
                _delivered.removeAll { $0 == request.id }
                _delivered.append(request.id)
            } else {
                _pending.append(request.id)
            }
        }
    }

    func pendingIDs() async -> [String] { pending }
    func deliveredIDs() async -> [String] { delivered }

    func removePending(_ ids: [String]) async {
        lock.withLock {
            _removedPending += ids
            _pending.removeAll { ids.contains($0) }
        }
    }

    func removeDelivered(_ ids: [String]) async {
        lock.withLock {
            _removedDelivered += ids
            _delivered.removeAll { ids.contains($0) }
        }
    }
}

extension HabitMarker {
    /// A marker in a new temporary folder: never the app's real marker folder.
    static func temporary() -> HabitMarker {
        HabitMarker(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("HabitMarker-\(UUID().uuidString)", isDirectory: true))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}
