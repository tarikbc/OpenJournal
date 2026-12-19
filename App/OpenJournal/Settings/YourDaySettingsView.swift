import SwiftUI

/// Settings › Journal › Your day: the switch for the editor's "Your day" card, and where its data comes from. On, the
/// next card reads its day at once (its first load asks for Health and calendar access); off, the editor shows no card.
/// Before the user picks ("Show my day" or "Not now" in the card), the card shows its intro and the switch is on.
struct YourDaySettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle("Show Your day in the editor", isOn: shownBinding)
                    .accessibilityIdentifier("yourDayToggle")
            } footer: {
                Text(Self.footer)
            }
        }
        .navigationTitle("Your day")
        .navigationBarTitleDisplayMode(.inline)
    }

    static let footer =
        "Sleep, heart, movement and workouts come from Apple Health; events from your calendars; places from your "
        + "photos. They stay on this iPhone. Only what you tap goes into an entry, encrypted with it. Health and "
        + "Calendar access can be changed in the iPhone's Settings."

    private var shownBinding: Binding<Bool> {
        Binding(get: { model.yourDayChoice != .off }, set: { model.yourDayChoice = $0 ? .on : .off })
    }
}
