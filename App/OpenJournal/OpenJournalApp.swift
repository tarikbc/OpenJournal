import SwiftUI
import UIKit
import UserNotifications

@main
struct OpenJournalApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = OpenJournalApp.makeModel()

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }

    /// The app model for the life of the process. A reminder tap opens its day on it (`NotificationRouter`).
    @MainActor private static func makeModel() -> AppModel {
        // At launch only (no export runs yet): the system's zip of an export the app was stopped in goes.
        ExportModel.sweepSystemZips()
        #if DEBUG
        if CommandLine.arguments.contains("-uitest-memory") {
            let model = AppModel.uitestMemory()
            NotificationRouter.shared.model = model
            AppModel.uitestReminderTap()
            return model
        }
        #endif
        let model = AppModel(vault: KeychainVault(), config: AppConfig())
        model.startNetworkMonitor()
        NotificationRouter.shared.model = model
        return model
    }
}

/// Sets the notification center's delegate before launching ends, as iOS asks, so a tap on a reminder that launched
/// the app reaches `NotificationRouter`.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
        return true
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
        // Settings › Appearance, for every screen: the lock screen, setup and every sheet.
        .background(WindowAppearance(appearance: model.appearance).allowsHitTesting(false).accessibilityHidden(true))
        .onChange(of: scenePhase, initial: true) { _, phase in model.scenePhase(phase) }
        // A widget's link (`openjournal://today`): today's entry or a new one, after Face ID like a reminder tap.
        .onOpenURL { model.open(url: $0) }
        .onChange(of: model.appearance, initial: true) { _, appearance in
            PrivacyWindow.shared.appearance = appearance
        }
        .onChange(of: model.isCovered, initial: true) { _, covered in PrivacyWindow.shared.setCovered(covered) }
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
                needsRecoveryKey: model.lock.needsRecoveryKey, message: model.lock.lockoutMessage,
                onUnlock: { Task { await model.unlock() } },
                onUseRecoveryKey: { model.beginRecovery() }
            )
            .task(id: model.unlockRequest) { await model.unlock() }
            .fullScreenCover(isPresented: recoveryBinding) {
                if let flow = model.recoveryFlow {
                    SetupView(flow: flow)
                        .safeAreaInset(edge: .top) {
                            HStack {
                                Button { model.cancelRecovery() } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.glass)
                                    .accessibilityLabel("Cancel")
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                        }
                        .onChange(of: flow.step) { _, step in
                            if step == .done { Task { await model.recoveryFinished() } }
                        }
                }
            }
        case .journal:
            JournalListView(model: model)
                .environment(\.mediaLoader, model.media)
                .environment(\.pendingPhotoLoader, model.library)
                .environment(\.videoPlayback, model.videoPlayback)
                .environment(\.mapSnapshots, model.mapSnapshots)
                .environment(\.photoPositions, model.photoPositions)
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
    }

    private var recoveryBinding: Binding<Bool> {
        Binding(get: { model.recoveryFlow != nil }, set: { if !$0 { model.cancelRecovery() } })
    }
}

/// Applies Settings › Appearance to the app's window (`overrideUserInterfaceStyle`): every screen and every sheet on it
/// follows at once. (`.preferredColorScheme` from dark back to nil leaves a sheet that is open dark.)
private struct WindowAppearance: UIViewRepresentable {
    let appearance: Appearance

    func makeUIView(context: Context) -> StyleView { StyleView() }

    func updateUIView(_ view: StyleView, context: Context) {
        view.style = appearance.userInterfaceStyle
    }

    final class StyleView: UIView {
        var style: UIUserInterfaceStyle = .unspecified {
            didSet { window?.overrideUserInterfaceStyle = style }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            window?.overrideUserInterfaceStyle = style
        }
    }
}

extension Appearance {
    /// The window's style: unspecified follows the iPhone.
    var userInterfaceStyle: UIUserInterfaceStyle {
        colorScheme.map(UIUserInterfaceStyle.init) ?? .unspecified
    }
}

/// An opaque screen over everything while the app is not active.
struct PrivacyCover: View {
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

/// A window above everything the app shows, sheets and full-screen covers included, so the app-switcher snapshot
/// never shows entries or a typed recovery key. It never takes touches and never becomes the key window.
@MainActor
final class PrivacyWindow {
    static let shared = PrivacyWindow()
    private var window: UIWindow?
    /// Settings › Appearance: the cover follows the app's light or dark mode, not only the iPhone's.
    var appearance: Appearance = .system {
        didSet { window?.overrideUserInterfaceStyle = appearance.userInterfaceStyle }
    }

    func setCovered(_ covered: Bool) {
        if covered {
            // No keyboard or predictive bar in the snapshot.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            if !isAttached {
                window?.isHidden = true
                window = makeWindow()
            }
            window?.isHidden = false
        } else {
            window?.isHidden = true
        }
    }

    /// The window exists and its scene is still connected.
    private var isAttached: Bool {
        guard let scene = window?.windowScene else { return false }
        return UIApplication.shared.connectedScenes.contains(scene)
    }

    private func makeWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return nil
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level(UIWindow.Level.alert.rawValue + 1000)
        window.isUserInteractionEnabled = false
        window.overrideUserInterfaceStyle = appearance.userInterfaceStyle
        let host = UIHostingController(rootView: PrivacyCover())
        host.view.backgroundColor = .systemBackground
        window.rootViewController = host
        return window
    }
}
