import SwiftUI

/// Settings › Security › Check recovery key: tells whether a typed recovery key opens this journal, and puts the
/// keyring back when the server lost it (`KeyringKeeper.check`). When no keyring exists anywhere, the key must be typed
/// a second time before it becomes the way back into the journal.
///
/// The typed key lives only in this page's state while the journal is open: the lock closes Settings and this page
/// with it, a check still running is cancelled, and a key that worked is cleared from the fields.
struct RecoveryCheckView: View {
    let model: AppModel

    @State private var text = ""
    /// The key typed a second time (only when `asksAgain`).
    @State private var again = ""
    /// The server has no keyring and this iPhone no copy: the second field shows.
    @State private var asksAgain = false
    @State private var result: KeyringKeeper.CheckResult?
    @State private var task: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                keyField("Recovery key", text: $text, identifier: "recoveryKeyField")
                if asksAgain {
                    keyField("Type it again", text: $again, identifier: "recoveryKeyAgainField")
                }
            } footer: {
                if asksAgain {
                    Text(RecoveryCheckCopy.text(.typeAgain))
                        .accessibilityIdentifier("recoveryCheckTypeAgain")
                }
            }
            Section {
                Button(action: check) {
                    HStack {
                        Text("Check")
                        Spacer()
                        if task != nil { ProgressView() }
                    }
                }
                .disabled(!canCheck)
                .accessibilityIdentifier("recoveryCheckButton")
                if let result, result != .typeAgain {
                    resultLine(result)
                }
            }
        }
        .navigationTitle("Check recovery key")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            task?.cancel()
            text = ""
            again = ""
        }
    }

    private func keyField(_ title: String, text: Binding<String>, identifier: String) -> some View {
        SecureField(title, text: text)
            .font(.system(.body, design: .monospaced))
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .accessibilityIdentifier(identifier)
    }

    private func resultLine(_ result: KeyringKeeper.CheckResult) -> some View {
        let good = result == .opens || result == .putBack
        return Label {
            Text(RecoveryCheckCopy.text(result))
                .foregroundStyle(good ? Color.primary : Color.red)
        } icon: {
            Image(systemName: good ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(good ? Color.green : Color.red)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recoveryCheckResult")
    }

    private var canCheck: Bool {
        task == nil && !Self.isBlank(text) && (!asksAgain || !Self.isBlank(again))
    }

    private func check() {
        let typed = text
        let typedAgain = asksAgain ? again : nil
        result = nil
        task = Task {
            let answer = await model.checkRecoveryKey(typed, again: typedAgain)
            task = nil
            guard !Task.isCancelled, let answer else { return }
            result = answer
            switch answer {
            case .typeAgain:
                asksAgain = true
            case .opens, .putBack:
                text = ""
                again = ""
                asksAgain = false
            case .keysDiffer:
                again = ""
            case .wrongKey, .typo, .notAKey, .offline:
                break
            }
        }
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// The words of Check recovery key, and of its row in Settings.
enum RecoveryCheckCopy {
    static func text(_ result: KeyringKeeper.CheckResult) -> String {
        switch result {
        case .opens: "This recovery key opens your journal."
        case .putBack: "The server had no journal key. OpenJournal put it back, locked with this recovery key."
        case .wrongKey: "This recovery key does not open this journal."
        case .typo: "There is a typo in the recovery key."
        case .notAKey: "This is not a recovery key."
        case .offline: SetupFlow.serverMessage
        case .typeAgain:
            "The server has no journal key. The key you type becomes the way back into this journal. "
                + "Type it again to put it back."
        case .keysDiffer: "The two keys are not the same."
        }
    }

    /// The line under the Settings row, when the server's keyring needs the user.
    static func statusNote(_ status: KeyringKeeper.Status) -> String? {
        switch status {
        case .missing: "The server has no journal key. Check your recovery key to put it back."
        case .otherJournal: "The server holds another journal's key. Check the server."
        case .unknown, .onServer, .putBack: nil
        }
    }
}
