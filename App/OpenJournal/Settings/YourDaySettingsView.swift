import SwiftUI

/// Settings › Journal › Your day: the switch for the editor's "Your day" card, and where its data comes from. On, the
/// next card reads its day at once (its first load asks for Health and calendar access); off, the editor shows no card.
/// Before the user picks ("Show my day" or "Not now" in the card), the card shows its intro and the switch is on.
///
/// "Save moods to Apple Health" (only where Health is): on asks Health to allow writing State of Mind (the switch shows
/// on, dimmed, while Health asks), and the mood check-ins saved with Done then go to Health too. When Health does not
/// allow it, the switch goes back off and the footer says so. The same when the screen opens with the switch on but
/// Health no longer allows it (changed in the Health app).
struct YourDaySettingsView: View {
    let model: AppModel
    /// Health did not allow writing moods: the last time the switch was turned on, or when the screen opened.
    @State private var healthDenied = false
    /// The switch was turned on and Health is asking: it shows on until the answer.
    @State private var askingHealth = false

    var body: some View {
        Form {
            Section {
                Toggle("Show Your day in the editor", isOn: shownBinding)
                    .accessibilityIdentifier("yourDayToggle")
                if model.canSaveMoodsToHealth {
                    Toggle("Save moods to Apple Health", isOn: moodBinding)
                        .disabled(askingHealth)
                        .accessibilityIdentifier("moodToHealthToggle")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if healthDenied {
                        Text(Self.deniedNote)
                            .accessibilityIdentifier("moodToHealthDenied")
                    }
                    Text(Self.footer)
                }
            }
        }
        .navigationTitle("Your day")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if model.turnOffMoodToHealthIfDenied() { healthDenied = true }
        }
    }

    static let footer =
        "Sleep, stress, mood, movement and workouts come from Apple Health; events from your calendars; places from "
        + "your photos. They stay on this iPhone. Only what you tap goes into an entry, encrypted with it. Health and "
        + "Calendar access can be changed in the iPhone's Settings. Moods you check in go to Apple Health only when "
        + "\"Save moods to Apple Health\" is on."

    static let deniedNote = "Health did not allow it. You can change this in the Health app."

    private var shownBinding: Binding<Bool> {
        Binding(get: { model.yourDayChoice != .off }, set: { model.yourDayChoice = $0 ? .on : .off })
    }

    private var moodBinding: Binding<Bool> {
        Binding(
            get: { model.moodToHealth || askingHealth },
            set: { on in
                healthDenied = false
                askingHealth = on
                Task {
                    let status = await model.setMoodToHealth(on)
                    askingHealth = false
                    healthDenied = status == .denied
                }
            })
    }
}
