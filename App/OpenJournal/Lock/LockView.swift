import SwiftUI

struct LockView: View {
    var needsRecoveryKey = false
    /// Under the unlock button after a failed unlock (`AppLock.lockoutMessage`): Face ID is locked, or the Keychain
    /// could not be read.
    var message: String?
    let onUnlock: () -> Void
    let onUseRecoveryKey: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "book.closed.fill")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
                .frame(width: 104, height: 104)
                .glassEffect(.regular, in: .circle)
                .accessibilityHidden(true)
            Text("OpenJournal is locked")
                .font(.title2.bold())
                .padding(.top, 24)
            Text(needsRecoveryKey
                 ? "Face ID changed on this iPhone. Enter your recovery key to unlock."
                 : "Your entries are encrypted. Face ID opens them on this iPhone.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.horizontal, 32)
            Spacer()
            VStack(spacing: 12) {
                if needsRecoveryKey {
                    recoveryButton.buttonStyle(.glassProminent)
                    unlockButton.buttonStyle(.glass)
                    messageText
                } else {
                    unlockButton.buttonStyle(.glassProminent)
                    messageText
                    recoveryButton.buttonStyle(.glass)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

private extension LockView {
    var unlockButton: some View {
        Button(action: onUnlock) {
            Label("Unlock with Face ID", systemImage: "faceid")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }

    @ViewBuilder var messageText: some View {
        if let message {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("lockMessage")
        }
    }

    var recoveryButton: some View {
        Button(action: onUseRecoveryKey) {
            Text("Use recovery key")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }
}

#Preview {
    LockView(onUnlock: {}, onUseRecoveryKey: {})
}
