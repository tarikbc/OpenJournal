import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Screen 6: shows the recovery key once, with Copy, Save to Passwords and a confirmation toggle.
struct RecoveryKeyView: View {
    let recoveryText: String
    let onContinue: () -> Void

    @State private var saved = false
    @State private var copied = false

    private var groups: [String] { recoveryText.split(separator: "-").map(String.init) }
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Your recovery key")
                    .font(.largeTitle.bold())
                Text("This is the only way back into your journal if this iPhone is lost. Keep it somewhere safe.")
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        Text(group)
                            .font(.system(.body, design: .monospaced).weight(.medium))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                .glassEffect(.regular, in: .rect(cornerRadius: 24))
                .accessibilityElement(children: .combine)

                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button(copied ? "Copied" : "Copy", systemImage: "doc.on.doc") {
                            Self.copy(recoveryText)
                            copied = true
                        }
                        ShareLink(item: recoveryText) {
                            Label("Save to Passwords", systemImage: "key.fill")
                        }
                    }
                    .buttonStyle(.glass)
                    .frame(maxWidth: .infinity)
                }

                Toggle("I saved my recovery key", isOn: $saved)

                Button(action: onContinue) {
                    Text("Continue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(!saved)
            }
            .padding(24)
        }
    }

    /// Local only (no Universal Clipboard) and gone after two minutes.
    private static func copy(_ text: String) {
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
    }
}
