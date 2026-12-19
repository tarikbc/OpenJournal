import Foundation
import Observation
import OpenJournalCore

/// A line the "Your day" card shows instead of a part it cannot read.
enum YourDayNote: Sendable, Equatable {
    /// Calendar access is off (the line offers "Open Settings").
    case calendarOff
    /// Health has nothing for the day. Health hides read denials, so a denial looks the same.
    case noHealthData
}

/// The editor's "Your day" card for one journal day: its tiles (sleep, stress, mood, movement, workouts, events), the
/// places of its photos, and the prompts they suggest.
///
/// It asks nothing until the user taps "Show my day" or turns the card on in Settings: then the first load asks Health
/// and then the calendar, each only when the system never asked. It reads only while the card is expanded. Health, the
/// calendar and the photo places are read at once, and each part shows as it ends. A second load while one runs waits
/// for it (nothing is asked twice). A day change and `clear()` drop a load that still runs: its parts never show. A
/// cancelled load stops: it asks and shows nothing more.
///
/// What it reads lives in memory only, the stress estimate made from it too: nothing is logged, stored, sent or written
/// to UserDefaults (only the two flags `AppConfig.yourDay` and `AppConfig.yourDayExpanded`). The card never changes the
/// draft: the editor adds only what the user taps. The app keeps the last card it made: the editor's closing and the
/// lock call `clear()`, also while a view still holds it.
@MainActor @Observable
final class YourDayModel: Identifiable {
    enum Phase: Equatable {
        /// Not asked yet: the card offers "Show my day" and "Not now".
        case intro
        /// A load runs, the view is about to call `load()`, or a load was cancelled (the next `load()` starts again).
        case loading
        /// Every part of the last load ended.
        case ready
        /// The journal locked: nothing shows, and nothing is read again.
        case cleared
    }

    /// The draft's journal day ("yyyy-MM-dd").
    private(set) var day: String
    private(set) var phase: Phase
    /// "Show my day", "Not now", or Settings (`AppConfig.yourDay`). The editor hides the card when it is `.off`.
    private(set) var choice: YourDayChoice
    private(set) var items: [DayItem] = []
    private(set) var places: [PhotoPlace] = []
    private(set) var prompts: [String] = []
    private(set) var notes: [YourDayNote] = []
    /// The day's stress estimate (`HealthDay.stress`), for the stress tile's sheet and the live mood suggestion's
    /// context. In memory only; a day change and the lock clear it.
    private(set) var stress: StressEstimate?
    /// The card is open. Remembered for every entry (`AppConfig.yourDayExpanded`). Collapsed, it reads nothing.
    var isExpanded: Bool {
        didSet { config.yourDayExpanded = isExpanded }
    }

    /// Today's journal day: a prompt says "today's" for it.
    @ObservationIgnored private let today: String
    @ObservationIgnored private var config: AppConfig
    @ObservationIgnored private let health: (any HealthReading)?
    @ObservationIgnored private let calendar: (any CalendarReading)?
    @ObservationIgnored private let placeFinder: (any DayPlaceFinding)?
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private let locale: Locale
    /// The parts of the shown day read so far (nil: Health's part has not ended).
    @ObservationIgnored private var healthDay: HealthDay?
    @ObservationIgnored private var events: [EventFact] = []
    @ObservationIgnored private var calendarOff = false
    /// Bumped by each new load, `setDay` and `clear()`: only the parts of the current load show.
    @ObservationIgnored private var generation = 0
    /// The load that runs (nil when none does). A second `load()` waits for it.
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    /// One part of a load, as it ends.
    private enum Part: Sendable {
        case health(HealthDay)
        case events([EventFact])
        case places([PhotoPlace])
    }

    /// `day` is the draft's journal day and `today` the journal day now. `health` nil: no Health on this iPhone. It
    /// asks and reads nothing.
    init(
        day: String, today: String, config: AppConfig, health: (any HealthReading)?,
        calendar: (any CalendarReading)?, places: (any DayPlaceFinding)?, timeZone: TimeZone = .current,
        locale: Locale = .current
    ) {
        self.day = day
        self.today = today
        self.config = config
        self.health = health
        self.calendar = calendar
        placeFinder = places
        self.timeZone = timeZone
        self.locale = locale
        let choice = config.yourDay
        self.choice = choice
        phase = choice == .notAsked ? .intro : .loading
        isExpanded = config.yourDayExpanded
    }

    // MARK: Choice

    /// "Show my day": turns the card on for every entry, then loads (that first load asks for access).
    func showMyDay() async {
        setChoice(.on)
        if phase == .intro { phase = .loading }
        await load()
    }

    /// "Not now": turns the card off for every entry (the view hides it). Settings turns it on again.
    func notNow() {
        setChoice(.off)
    }

    private func setChoice(_ choice: YourDayChoice) {
        config.yourDay = choice
        self.choice = choice
    }

    // MARK: Loading

    /// Reads the day: first asks what the system never asked (Health, then the calendar), then reads Health, the
    /// day's events (with calendar access) and the photo places at once. Each part shows as it ends; the phase is
    /// `.ready` when all ended. Does nothing while collapsed, after `clear()`, or when the card is not on.
    ///
    /// While a load runs, a second call waits for it and starts nothing (a permission sheet shows once). When the
    /// caller is cancelled, the load stops: it asks and shows nothing more, and the phase stays `.loading` (the next
    /// call starts again).
    func load() async {
        guard isExpanded, phase != .cleared, choice == .on else { return }
        let task: Task<Void, Never>
        if let running = loadTask, !running.isCancelled {
            task = running
        } else {
            generation += 1
            phase = .loading
            let generation = generation
            task = Task { await self.read(generation) }
            loadTask = task
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The load of `generation` still counts: no day change or lock since it started, and it is not cancelled.
    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && !Task.isCancelled
    }

    private func read(_ generation: Int) async {
        defer { if generation == self.generation { loadTask = nil } }
        guard isCurrent(generation) else { return }
        let day = day
        let timeZone = timeZone
        let health = health?.isAvailable == true ? health : nil
        if let health, await health.needsRequest() { await health.requestAccess() }
        // After the lock, a day change or a cancel, no other sheet and no read.
        guard isCurrent(generation) else { return }
        var access = calendar?.access()
        if let calendar, access == .notAsked { access = await calendar.requestAccess() }
        guard isCurrent(generation) else { return }
        calendarOff = access == .denied
        if access != .allowed { events = [] }
        let calendar = access == .allowed ? calendar : nil
        let window = DayWindows.journalDay(day, timeZone: timeZone)
        let placeFinder = placeFinder
        await withTaskGroup(of: Part.self) { group in
            if let health {
                group.addTask { .health(await HealthDayLoader.load(day: day, reader: health, timeZone: timeZone)) }
            }
            if let calendar, let window {
                group.addTask { .events(await calendar.events(in: window)) }
            }
            if let placeFinder {
                group.addTask { .places(await placeFinder.places(onDay: day)) }
            }
            // A part of a dropped load (a day change, the lock) or of a cancelled one never shows: a cancelled
            // Health read can end empty, which is not "No Health data".
            for await part in group where isCurrent(generation) {
                switch part {
                case .health(let read): healthDay = read
                case .events(let read): events = read
                case .places(let read): places = read
                }
                publish()
            }
        }
        guard isCurrent(generation) else { return }
        publish()
        phase = .ready
    }

    /// The tiles, prompts and notes from what the load read so far.
    private func publish() {
        let facts = DayFacts(
            day: day, sleep: healthDay?.sleep, stress: healthDay?.stress, mood: healthDay?.mood,
            movement: healthDay?.movement, workouts: healthDay?.workouts ?? [],
            weekWorkouts: healthDay?.weekWorkouts ?? 0, events: events)
        items = DayItems.items(facts, locale: locale, timeZone: timeZone)
        stress = healthDay?.stress
        prompts = DayPrompts.prompts(facts, placeCount: places.count, isToday: day == today)
        var notes: [YourDayNote] = []
        if calendarOff { notes.append(.calendarOff) }
        if healthDay?.isEmpty == true { notes.append(.noHealthData) }
        self.notes = notes
    }

    // MARK: Stress

    /// The day's stress level, when the estimate has one: the live mood suggestion's context (`AppModel`).
    var stressLevel: StressLevel? {
        guard case .level(let level, _, _, _)? = stress else { return nil }
        return level
    }

    /// What the stress tile's sheet shows: the estimate and its tile. Nil without a stress tile (no estimate, no HRV at
    /// all, or the card was cleared).
    var stressDetail: StressDetail? {
        guard let stress, let item = items.first(where: { $0.kind == .stress }) else { return nil }
        return StressDetail(estimate: stress, item: item)
    }

    // MARK: Day and lock

    /// The draft's day changed: the shown day goes, a running load is dropped, and the new day loads. The same day
    /// does nothing.
    func setDay(_ day: String) async {
        guard day != self.day else { return }
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        self.day = day
        empty()
        if phase == .ready { phase = .loading }
        await load()
    }

    /// The journal locked: a running load stops and is dropped, everything read goes, and no load reads again.
    func clear() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        empty()
        phase = .cleared
    }

    private func empty() {
        healthDay = nil
        events = []
        calendarOff = false
        items = []
        stress = nil
        places = []
        prompts = []
        notes = []
    }
}
