import SwiftUI
import UIKit

struct SetupView: View {
    let flow: SetupFlow

    @State private var serverURL = ""
    @State private var serverHomeURL = ""
    @State private var inviteCode = ""
    @State private var immichURL = ""
    @State private var immichHomeURL = ""
    @State private var immichKey = ""
    @State private var recoveryText = ""

    var body: some View {
        content
            .onAppear {
                if serverURL.isEmpty, let stored = flow.storedServerURL { serverURL = stored.absoluteString }
                if serverHomeURL.isEmpty, let stored = flow.storedServerHomeURL { serverHomeURL = stored.absoluteString }
            }
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .server: serverScreen
        case .immich: immichScreen
        case .choose(let hasKeyring): chooseScreen(hasKeyring: hasKeyring)
        case .restore: restoreScreen
        case .showRecoveryKey:
            if let key = flow.pendingRecoveryKey {
                RecoveryKeyView(recoveryText: key.displayText, errorMessage: flow.errorMessage, onContinue: flow.confirmRecoveryKeySaved)
            }
        case .done: EmptyView()
        }
    }

    // MARK: Screens

    private var serverScreen: some View {
        SetupPage(
            title: "Connect your server",
            line: "Enter your OpenJournal server address and the invite code from the server.",
            flow: flow
        ) {
            urlField("https://journal.example.com", text: $serverURL)
            homeField(text: $serverHomeURL, example: "http://yourserver.local:8097")
            SecureField("Invite code", text: $inviteCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
        } action: {
            guard let url = Self.url(from: serverURL) else { return flow.rejectAddress() }
            let home = HomeAddressInput(serverHomeURL)
            if case .invalid(let error) = home { return flow.rejectHomeAddress(error) }
            let code = inviteCode
            await flow.connectServer(url: url, homeURL: home.url, inviteCode: code, deviceName: UIDevice.current.name)
            inviteCode = ""
        }
    }

    private var immichScreen: some View {
        SetupPage(
            title: "Connect Immich",
            line: "OpenJournal links your photos from Immich. It never copies them.",
            flow: flow
        ) {
            urlField("https://photos.example.com", text: $immichURL)
            homeField(text: $immichHomeURL, example: "http://yourserver.local:2283")
            SecureField("API key", text: $immichKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
        } action: {
            guard let url = Self.url(from: immichURL) else { return flow.rejectAddress() }
            let home = HomeAddressInput(immichHomeURL)
            if case .invalid(let error) = home { return flow.rejectHomeAddress(error) }
            let key = immichKey
            await flow.connectImmich(url: url, homeURL: home.url, apiKey: key)
            immichKey = ""
        }
    }

    private func chooseScreen(hasKeyring: Bool) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Your journal").font(.largeTitle.bold())
            if hasKeyring {
                Text("This server already has a journal. Enter its recovery key.")
                    .foregroundStyle(.secondary)
                keyringResetHint
            } else {
                Text("Start a new journal or restore one you already have.")
                    .foregroundStyle(.secondary)
            }
            errorText
            if !hasKeyring {
                Button {
                    Task { _ = await flow.createNewJournal() }
                } label: {
                    Text("Create a new journal").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(flow.isWorking)
            }
            if hasKeyring {
                Button {
                    flow.chooseRestore()
                } label: {
                    Text("Restore with recovery key").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            } else {
                Button {
                    flow.chooseRestore()
                } label: {
                    Text("Restore with recovery key").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
            }
            Spacer()
        }
        .padding(24)
    }

    private var restoreScreen: some View {
        SetupPage(
            title: "Restore your journal",
            line: "Type the recovery key you saved when you made the journal.",
            flow: flow,
            extras: {
                if flow.offersNewJournal {
                    Button("Create a new journal") {
                        recoveryText = ""
                        flow.startNewJournalInstead()
                    }
                    .buttonStyle(.glass)
                    .disabled(flow.isWorking)
                }
                if flow.canGoBack {
                    Button("Back") {
                        recoveryText = ""
                        flow.back()
                    }
                    .buttonStyle(.glass)
                    .disabled(flow.isWorking)
                } else if flow.canReturnToChoose {
                    // Setup stopped after the keyring upload: no choice to go back to yet.
                    keyringResetHint
                    Button("Back") {
                        Task {
                            await flow.returnToChoose()
                            if flow.step != .restore { recoveryText = "" }
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled(flow.isWorking)
                }
            }
        ) {
            TextField("Recovery key", text: $recoveryText, axis: .vertical)
                .lineLimit(3...6)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .padding(12)
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
        } action: {
            let text = recoveryText
            await flow.restore(recoveryText: text)
            if flow.step != .restore { recoveryText = "" }
        }
    }

    // MARK: Helpers

    /// `LocalizedStringKey` so the command shows as code.
    private var keyringResetHint: some View {
        Text(LocalizedStringKey(SetupFlow.keyringResetHint))
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private var errorText: some View {
        Group {
            if let message = flow.errorMessage {
                Text(message).foregroundStyle(.red).font(.callout)
            }
        }
    }

    private func urlField(_ prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text)
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.roundedBorder)
    }

    /// The optional home address field and its hint.
    private func homeField(text: Binding<String>, example: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            urlField("Home address (optional)", text: text)
            Text("Used when you are at home, for example \(example)")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private static func url(from text: String) -> URL? {
        URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Title, line, fields, error text and a Continue button.
private struct SetupPage<Fields: View, Extras: View>: View {
    let title: String
    let line: String
    let flow: SetupFlow
    let fields: Fields
    let extras: Extras
    let action: () async -> Void

    init(
        title: String, line: String, flow: SetupFlow,
        @ViewBuilder extras: () -> Extras = { EmptyView() },
        @ViewBuilder fields: () -> Fields, action: @escaping () async -> Void
    ) {
        self.title = title
        self.line = line
        self.flow = flow
        self.extras = extras()
        self.fields = fields()
        self.action = action
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title).font(.largeTitle.bold())
            Text(line).foregroundStyle(.secondary)
            fields
            if let message = flow.errorMessage {
                Text(message).foregroundStyle(.red).font(.callout)
            }
            Button {
                Task { await action() }
            } label: {
                if flow.isWorking {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("Continue").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(flow.isWorking)
            extras
            Spacer()
        }
        .padding(24)
    }
}
