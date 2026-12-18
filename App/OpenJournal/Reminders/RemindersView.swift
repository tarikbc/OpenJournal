import SwiftUI
import UIKit

/// Settings › Journal › Reminders: the guide for the Shortcuts automation ("Check today's journal" when Sleep Focus
/// turns on) with "Open Shortcuts" and "Test now", and the daily reminder with its time.
struct RemindersView: View {
    let model: RemindersModel

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var testing = false

    var body: some View {
        Form {
            Section {
                Text(RemindersCopy.intro)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(RemindersCopy.steps, id: \.self) { step in
                        Text(step)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("remindersSteps")
                Button("Open Shortcuts") {
                    if let url = URL(string: "shortcuts://") { openURL(url) }
                }
                .accessibilityIdentifier("openShortcutsButton")
                Button {
                    test()
                } label: {
                    HStack {
                        Text("Test now")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing)
                .accessibilityIdentifier("remindersTestButton")
                if let result = model.testResult {
                    Text(RemindersCopy.testResult(result))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("remindersTestResult")
                    if result == .notificationsOff { notificationSettingsButton }
                }
            } header: {
                Text("At bedtime")
            } footer: {
                Text(RemindersCopy.bedtimeFooter)
            }

            Section {
                Toggle("Daily reminder", isOn: dailyBinding)
                    .accessibilityIdentifier("dailyReminderToggle")
                if model.settings.dailyEnabled {
                    DatePicker("Time", selection: timeBinding, displayedComponents: .hourAndMinute)
                        .accessibilityIdentifier("reminderTimePicker")
                }
                if model.notificationsOff, model.testResult != .notificationsOff {
                    Text(RemindersCopy.notificationsOff)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("notificationsOffNote")
                    notificationSettingsButton
                }
            } header: {
                Text("Every day")
            } footer: {
                Text(RemindersCopy.dailyFooter)
            }
        }
        .navigationTitle("Reminders")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refresh() } }
        }
    }

    private var notificationSettingsButton: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
        }
        .accessibilityIdentifier("notificationSettingsButton")
    }

    private var dailyBinding: Binding<Bool> {
        Binding(
            get: { model.settings.dailyEnabled },
            set: { on in Task { await model.setDaily(on) } })
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: { RemindersCopy.date(minutes: model.settings.minutes) },
            set: { model.setMinutes(RemindersCopy.minutes(of: $0)) })
    }

    private func test() {
        testing = true
        Task {
            await model.testNow()
            testing = false
        }
    }
}
