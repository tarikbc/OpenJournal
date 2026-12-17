import SwiftUI

@main
struct OpenJournalApp: App {
    @State private var model = OpenJournalApp.makeModel()

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }

    @MainActor private static func makeModel() -> AppModel {
        #if DEBUG
        if CommandLine.arguments.contains("-uitest-memory") { return AppModel.uitestMemory() }
        #endif
        return AppModel(vault: KeychainVault(), config: AppConfig())
    }
}

struct RootView: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            content
            if model.isCovered { PrivacyCover() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in model.scenePhase(phase) }
        .alert("OpenJournal", isPresented: errorBinding) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.screen {
        case .setup:
            if let flow = model.setupFlow {
                SetupView(flow: flow)
                    .onChange(of: flow.step) { _, step in
                        if step == .done { model.setupFinished() }
                    }
            }
        case .locked:
            LockView(
                needsRecoveryKey: model.lock.needsRecoveryKey,
                onUnlock: { Task { await model.unlock() } },
                onUseRecoveryKey: { model.beginRecovery() }
            )
            .task(id: model.unlockRequest) { await model.unlock() }
            .fullScreenCover(isPresented: recoveryBinding) {
                if let flow = model.recoveryFlow {
                    SetupView(flow: flow)
                        .onChange(of: flow.step) { _, step in
                            if step == .done { Task { await model.recoveryFinished() } }
                        }
                }
            }
        case .journal:
            JournalListView(model: model)
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
    }

    private var recoveryBinding: Binding<Bool> {
        Binding(get: { model.recoveryFlow != nil }, set: { if !$0 { model.cancelRecovery() } })
    }
}

/// An opaque screen over everything while the app is not active.
private struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Color(.systemBackground)
            Image(systemName: "book.closed.fill")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}
