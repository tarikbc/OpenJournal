import OpenJournalCore
import SwiftUI

/// Settings (screen 8): a sheet over the timeline (More › Settings) with the sync status and notices, Pair again, the
/// addresses and the Immich key, the lock and the recovery key check, and the journal's appearance, habit start and
/// reminders. The journal's lock closes it with the timeline, and every sheet and page on it.
struct SettingsView: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var status: SyncStatusModel
    /// The Addresses sheet over Settings.
    @State private var addresses: AddressesModel?
    /// The Pair again sheet over Settings.
    @State private var repair: RepairModel?
    @State private var isSyncing = false

    init(model: AppModel) {
        self.model = model
        _status = State(initialValue: SyncStatusModel(model: model))
    }

    var body: some View {
        NavigationStack {
            Form {
                syncSection
                securitySection
                journalSection
                aboutSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settingsDoneButton")
                }
            }
            .task { await status.refresh() }
            .sheet(item: $addresses, onDismiss: refreshStatus) { addresses in
                AddressesView(model: addresses)
            }
            .sheet(item: $repair) { repair in
                RepairView(model: repair)
            }
        }
    }

    // MARK: Sync

    private var syncSection: some View {
        Section("Sync") {
            // The relative time moves on while Settings stays open.
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                LabeledContent(
                    "OpenJournal server", value: SyncStatusModel.text(status.server, now: model.currentDate()))
            }
            .accessibilityIdentifier("serverStatusRow")
            if status.server == .unpaired {
                Button("Pair again") { repair = model.makeRepairModel() }
                    .accessibilityIdentifier("pairAgainRow")
            }
            notices
            LabeledContent {
                Text(SyncStatusModel.text(status.immich))
            } label: {
                Text("Immich")
                Text("Read only")
            }
            .accessibilityIdentifier("immichStatusRow")
            Button("Addresses") { addresses = model.makeAddressesModel() }
                .accessibilityIdentifier("addressesRow")
            Button(action: syncNow) {
                HStack {
                    Text("Sync now")
                    Spacer()
                    if isSyncing { ProgressView() }
                }
            }
            .disabled(isSyncing)
            .accessibilityIdentifier("syncNowRow")
            if let keyModel = model.makeImmichKeyModel(onSaved: refreshStatus) {
                NavigationLink("Change Immich key") { ImmichKeyView(model: keyModel) }
                    .accessibilityIdentifier("immichKeyRow")
            }
        }
    }

    /// Conflict copies of the last sync, entries that do not open, entries not sent (`SyncNotices.settingsLines`).
    @ViewBuilder private var notices: some View {
        let lines = model.repository.map { SyncNotices(repository: $0).settingsLines } ?? []
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lines, id: \.self) { Text($0) }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("syncNoticesRow")
        }
    }

    /// Syncs, then reads the statuses again (the address in use may have changed).
    private func syncNow() {
        isSyncing = true
        Task {
            await model.startSync().value
            await status.refresh()
            isSyncing = false
        }
    }

    private func refreshStatus() {
        Task { await status.refresh() }
    }

    // MARK: Security

    private var securitySection: some View {
        Section {
            LabeledContent("Face ID", value: "Always on")
            Picker("Lock after", selection: lockAfterBinding) {
                ForEach(AppModel.lockAfterChoices, id: \.self) { seconds in
                    Text(SettingsCopy.lockAfter(seconds)).tag(seconds)
                }
            }
            .accessibilityIdentifier("lockAfterPicker")
            NavigationLink {
                RecoveryCheckView(model: model)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check recovery key")
                    if let note = RecoveryCheckCopy.statusNote(model.keyrings.status) {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("checkRecoveryKeyRow")
        } header: {
            Text("Security")
        } footer: {
            Text(SettingsCopy.faceIDFooter)
        }
    }

    private var lockAfterBinding: Binding<TimeInterval> {
        Binding(get: { model.lock.lockAfter }, set: { model.setLockAfter($0) })
    }

    // MARK: Journal

    private var journalSection: some View {
        Section("Journal") {
            Picker("Appearance", selection: appearanceBinding) {
                ForEach(Appearance.allCases, id: \.self) { appearance in
                    Text(SettingsCopy.appearance(appearance)).tag(appearance)
                }
            }
            .accessibilityIdentifier("appearancePicker")
            if let calendar = model.calendar {
                NavigationLink {
                    HabitStartView(calendar: calendar)
                } label: {
                    LabeledContent("Habit start", value: HabitStartSetting.text(calendar))
                }
                .accessibilityIdentifier("habitStartRow")
            }
            if let reminders = model.reminders {
                NavigationLink("Reminders") { RemindersView(model: reminders) }
                    .accessibilityIdentifier("remindersRow")
            }
        }
    }

    private var appearanceBinding: Binding<Appearance> {
        Binding(get: { model.appearance }, set: { model.appearance = $0 })
    }

    // MARK: About

    private var aboutSection: some View {
        Section {
        } footer: {
            VStack(spacing: 4) {
                Text(SettingsCopy.encrypted)
                Text(SettingsCopy.version())
                    .accessibilityIdentifier("appVersion")
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
        }
    }
}

/// Settings › Journal › Habit start: a day up to today, or the automatic start.
struct HabitStartView: View {
    let calendar: CalendarModel

    var body: some View {
        Form {
            Section {
                DatePicker(
                    "Habit start", selection: dateBinding, in: HabitStartSetting.range(calendar),
                    displayedComponents: .date
                )
                .datePickerStyle(.graphical)
                .accessibilityIdentifier("habitStartPicker")
            } footer: {
                Text(HabitStartSetting.text(calendar))
            }
            Section {
                Button("Use automatic") { HabitStartSetting.useAutomatic(on: calendar) }
                    .disabled(calendar.habitStart == nil)
                    .accessibilityIdentifier("useAutomaticButton")
            }
        }
        .navigationTitle("Habit start")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var dateBinding: Binding<Date> {
        Binding(get: { HabitStartSetting.date(calendar) }, set: { HabitStartSetting.choose($0, on: calendar) })
    }
}

/// The habit start as Settings shows and sets it. It reads and writes `CalendarModel.habitStart`, the setting's only
/// writer, so the open calendar and Settings always agree. Days are journal days (`CalendarDay`), and "today" is the
/// calendar's journal day (before 5 a.m., the day before).
@MainActor
enum HabitStartSetting {
    /// "1 Sep 2024" for a chosen start, "1 Sep 2024 (automatic)" for the automatic one, "Automatic" when there is none
    /// yet (no entries). The iPhone's abbreviated date, as the calendar's "since …" (`locale` is for tests).
    static func text(_ calendar: CalendarModel, locale: Locale = .current) -> String {
        let stats = calendar.stats
        guard let start = stats.start else { return "Automatic" }
        let date = EntryDay.dateTitle(start.text, style: .abbreviated, locale: locale)
        return calendar.habitStart == nil ? "\(date) (automatic)" : date
    }

    /// The picker's day, at noon: the start in use, else today.
    static func date(_ calendar: CalendarModel) -> Date {
        let day = calendar.stats.start ?? calendar.today
        return EntryDay.date(from: day.text) ?? Date()
    }

    /// The picker's days: up to today's journal day.
    static func range(_ calendar: CalendarModel) -> PartialRangeThrough<Date> {
        ...(EntryDay.date(from: calendar.today.text) ?? Date())
    }

    /// Chooses the journal day of `date` as the start. A day after today is ignored.
    static func choose(_ date: Date, on calendar: CalendarModel) {
        guard let day = CalendarDay(EntryDay.string(from: date)), day <= calendar.today else { return }
        calendar.habitStart = day.text
    }

    static func useAutomatic(on calendar: CalendarModel) {
        calendar.habitStart = nil
    }
}

/// The words of Settings.
enum SettingsCopy {
    static let faceIDFooter =
        "The journal key opens only with Face ID on this iPhone. If Face ID changes, you need your recovery key once."
    static let encrypted = "Entries are end-to-end encrypted."

    /// "Immediately", "1 minute", "5 minutes", "15 minutes", "1 hour" (`AppModel.lockAfterChoices`).
    static func lockAfter(_ seconds: TimeInterval) -> String {
        switch Int(seconds) {
        case 0: "Immediately"
        case 3600: "1 hour"
        case 60: "1 minute"
        case let value: "\(value / 60) minutes"
        }
    }

    static func appearance(_ appearance: Appearance) -> String {
        switch appearance {
        case .system: "Same as iPhone"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// "OpenJournal 1.0 (1)": the version and the build of the app.
    static func version(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "OpenJournal \(version) (\(build))"
    }
}
