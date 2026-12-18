import SwiftUI

/// Pair again (a sheet from the timeline's "Not paired" note and from Settings › Sync): a new invite code from the
/// server. A pairing that works locks the journal; Face ID opens it again on the new pairing, and the entries on this
/// iPhone sync then. The typed code lives only in this sheet.
struct RepairView: View {
    @State private var model: RepairModel
    @State private var code = ""
    @Environment(\.dismiss) private var dismiss

    static let explanation =
        "Make a new invite on the server (`openjournal invite`), then enter the code. Your entries stay on this iPhone."

    init(model: RepairModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Invite code", text: $code)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("inviteCodeField")
                } header: {
                    // `LocalizedStringKey` so the command shows as code.
                    Text(LocalizedStringKey(Self.explanation))
                        .textCase(nil)
                        .font(.subheadline)
                }
                Section {
                    Button(action: pair) {
                        HStack {
                            Text("Pair")
                            Spacer()
                            if model.isWorking { ProgressView() }
                        }
                    }
                    .disabled(model.isWorking || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("pairButton")
                    if let error = model.errorMessage {
                        Text(error)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("pairError")
                    }
                }
            }
            .navigationTitle("Pair again")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("pairCancelButton")
                }
            }
        }
    }

    private func pair() {
        let typed = code
        Task {
            let outcome = await model.pair(inviteCode: typed)
            guard outcome != nil else { return }
            code = ""
            if outcome == .paired { dismiss() }
        }
    }
}
