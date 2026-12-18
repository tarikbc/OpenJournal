import SwiftUI

/// Shows the away addresses, edits the home addresses, and tests each one.
struct AddressesView: View {
    @Bindable var model: AddressesModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    awayRow(model.serverAway, field: .serverAway)
                    homeRow(text: $model.serverHome, field: .serverHome, example: "http://yourserver.local:8097")
                } header: {
                    Text("OpenJournal server")
                } footer: {
                    usingText(model.serverUsing)
                }
                if let immichAway = model.immichAway {
                    Section {
                        awayRow(immichAway, field: .immichAway)
                        homeRow(text: $model.immichHome, field: .immichHome, example: "http://yourserver.local:2283")
                        if let hostNote = model.immichHostNote {
                            Text(hostNote).font(.footnote).foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Immich")
                    } footer: {
                        usingText(model.immichUsing)
                    }
                }
                Section {
                    if let note = model.note {
                        Text(note).font(.callout)
                    }
                    Text(AddressesModel.cleartextNote).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Addresses")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.note == nil ? "Cancel" : "Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if await model.save() == .saved { dismiss() }
                        }
                    }
                    .disabled(model.isSaving)
                }
            }
            .task { await model.refreshUsing() }
        }
    }

    private func awayRow(_ url: URL, field: AddressesModel.Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Away address").font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(url.absoluteString)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                testButton(field)
            }
            checkText(field)
        }
    }

    private func homeRow(text: Binding<String>, field: AddressesModel.Field, example: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Home address (optional)", text: text)
                    .accessibilityIdentifier(field == .serverHome ? "serverHomeField" : "immichHomeField")
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Spacer()
                testButton(field)
            }
            Text("Used when you are at home, for example \(example)")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let error = model.errors[field] {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            checkText(field)
        }
    }

    private func testButton(_ field: AddressesModel.Field) -> some View {
        Button("Test") { Task { await model.test(field) } }
            .buttonStyle(.borderless)
            .disabled(model.checks[field] == .testing)
    }

    @ViewBuilder private func checkText(_ field: AddressesModel.Field) -> some View {
        if let check = model.checks[field] {
            Text(check.text)
                .font(.footnote)
                .foregroundStyle(check == .unreachable ? .orange : .secondary)
        }
    }

    @ViewBuilder private func usingText(_ using: AddressesModel.Using?) -> some View {
        if let using {
            Text(using.text)
        } else {
            Text("Checking…")
        }
    }
}
