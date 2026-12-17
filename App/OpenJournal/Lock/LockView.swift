import SwiftUI

struct LockView: View {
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
            Text("Your entries are encrypted. Face ID opens them on this iPhone.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.horizontal, 32)
            Spacer()
            VStack(spacing: 12) {
                Button(action: onUnlock) {
                    Label("Unlock with Face ID", systemImage: "faceid")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                Button("Use recovery key", action: onUseRecoveryKey)
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.glass)
                    .controlSize(.large)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

#Preview {
    LockView(onUnlock: {}, onUseRecoveryKey: {})
}
