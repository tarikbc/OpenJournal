import SwiftUI

/// Settings › Change Immich key: a new API key, checked with Immich before it is stored. A key that works closes the
/// page; the Immich status in Settings shows the result.
struct ImmichKeyView: View {
    @State private var model: ImmichKeyModel
    /// The typed key, only while this page is open.
    @State private var key = ""
    @Environment(\.dismiss) private var dismiss

    init(model: ImmichKeyModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        Form {
            Section {
                SecureField("API key", text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("immichKeyField")
            } footer: {
                Text("The key needs asset.read and asset.view.")
            }
            Section {
                Button(action: save) {
                    HStack {
                        Text("Check and save")
                        Spacer()
                        if model.isWorking { ProgressView() }
                    }
                }
                .disabled(model.isWorking || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("immichKeySaveButton")
                if let error = model.errorMessage {
                    Text(error)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("immichKeyError")
                }
            }
        }
        .navigationTitle("Immich key")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save() {
        let typed = key
        Task {
            guard await model.save(apiKey: typed) else { return }
            key = ""
            dismiss()
        }
    }
}
