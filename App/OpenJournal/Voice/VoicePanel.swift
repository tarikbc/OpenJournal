import SwiftUI
import UIKit

/// The voice panel above the editor's toolbar while the microphone button is in use (`VoicePanelModel`): "Asking for
/// access…" while it asks for the permissions and starts; "Listening…" with what it hears now in grey (never in the
/// entry), the language menu and Stop; "Downloading the speech model…" while the language's model downloads; a note
/// when the microphone or speech access is off, or when listening failed.
struct VoicePanel: View {
    let model: VoicePanelModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.state {
            case .idle:
                EmptyView()
            case .asking:
                HStack(spacing: 10) {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Asking for access…")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Asking for access to the microphone and speech recognition")
                    .accessibilityIdentifier("voiceAskingText")
                    Spacer(minLength: 8)
                    stopButton
                }
            case .listening:
                listening
            case .downloading(let done):
                HStack(spacing: 10) {
                    Text("Downloading the speech model…")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                    stopButton
                }
                ProgressView(value: min(max(done, 0), 1))
                    .accessibilityLabel("Speech model")
            case .denied:
                note("Microphone or speech access is off.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("voiceOpenSettingsButton")
            case .failed:
                note("Could not listen. Try again.")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voicePanel")
    }

    @ViewBuilder private var listening: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .accessibilityHidden(true)
            Text("Listening…")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            languageMenu
            stopButton
        }
        if !model.volatileText.isEmpty {
            Text(model.volatileText)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .truncationMode(.head)
                .accessibilityIdentifier("voiceVolatileText")
        }
    }

    private var languageMenu: some View {
        Menu {
            ForEach(model.languages, id: \.self) { locale in
                Button {
                    Task { await model.choose(locale) }
                } label: {
                    if let language = model.language, VoicePanelModel.same(language, locale) {
                        Label(Self.fullName(locale), systemImage: "checkmark")
                    } else {
                        Text(Self.fullName(locale))
                    }
                }
            }
        } label: {
            Label(model.language.map { Self.shortName($0, among: model.languages) } ?? "", systemImage: "globe")
                .font(.subheadline)
                .lineLimit(1)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Language")
        .accessibilityValue(model.language.map(Self.fullName) ?? "")
        .accessibilityIdentifier("voiceLanguageMenu")
    }

    private var stopButton: some View {
        Button("Stop") { Task { await model.stop() } }
            .buttonStyle(.glassProminent)
            .accessibilityIdentifier("voiceStopButton")
    }

    /// A note with its close button.
    private func note(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button { Task { await model.stop() } } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .frame(width: 28, height: 28)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("voiceCloseButton")
        }
    }

    /// "English (United States)", in the app's language.
    static func fullName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// "English", or "English (US)" when the menu has another English.
    static func shortName(_ locale: Locale, among languages: [Locale]) -> String {
        guard let code = locale.language.languageCode?.identifier else { return fullName(locale) }
        let name = Locale.current.localizedString(forLanguageCode: code) ?? code
        let twins = languages.filter { $0.language.languageCode?.identifier == code }
        guard twins.count > 1, let region = locale.region?.identifier else { return name }
        return "\(name) (\(region))"
    }
}
