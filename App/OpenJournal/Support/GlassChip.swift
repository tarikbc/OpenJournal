import SwiftUI

/// A filter chip on Liquid Glass: prominent (the accent) when on, clear glass when off. Search's chips and the Places
/// page's year chips.
struct GlassChip: View {
    let title: String
    let identifier: String
    let isOn: Bool
    let action: () -> Void

    init(_ title: String, identifier: String, isOn: Bool, action: @escaping () -> Void) {
        self.title = title
        self.identifier = identifier
        self.isOn = isOn
        self.action = action
    }

    var body: some View {
        let button = Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        if isOn {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.glass)
        }
    }
}
