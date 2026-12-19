import OpenJournalCore
import SwiftUI

/// The editor's mood check-in, as the Health app's State of Mind: how the day felt on a seven-step slider, the feeling
/// words (the chosen side's first), and what had the biggest impact. Words of the entry that are not Apple's show as
/// plain chips and are kept. Save (on for a new check-in, else after a change) gives the check-in to the editor;
/// "Remove mood" shows when the entry has a mood. Nothing is saved until the editor's Done. A new check-in with a
/// suggestion (`MoodSheetModel.suggest()`) says "Suggesting a mood…" under the slider, then shows the model's mood
/// picked; the user can change it or Cancel.
struct MoodSheet: View {
    let model: MoodSheetModel
    let onSave: (MoodCheckIn) -> Void
    let onRemove: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    valence
                    labels
                    associations
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            // The chips stop clearly above "Remove mood".
            .scrollEdgeEffectStyle(.hard, for: .bottom)
            .navigationTitle("How did the day feel?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                        .accessibilityIdentifier("moodCancelButton")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        onSave(model.result)
                        dismiss()
                    } label: {
                        Image(systemName: "checkmark")
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!model.hasChanges)
                    .accessibilityLabel("Save")
                    .accessibilityIdentifier("moodSaveButton")
                }
            }
            .safeAreaBar(edge: .bottom) {
                if model.hasMood {
                    Button(role: .destructive) {
                        onRemove()
                        dismiss()
                    } label: {
                        Text("Remove mood")
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("moodRemoveButton")
                }
            }
            .animation(.snappy, value: model.valence)
            .animation(.snappy, value: model.isSuggesting)
        }
        .presentationDetents([.medium, .large])
        .task { await model.suggest() }
    }

    // MARK: Sections

    private var valence: some View {
        VStack(spacing: 8) {
            Slider(value: valenceBinding, in: 1...7, step: 1) {
                Text("How did the day feel?")
            }
            .accessibilityValue(model.valence.title)
            .accessibilityIdentifier("moodValenceSlider")
            Text(model.valence.title)
                .font(.title3.weight(.semibold))
                .contentTransition(.opacity)
                .accessibilityIdentifier("moodValenceTitle")
            if model.isSuggesting {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(MoodSuggestionsCopy.suggesting)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("moodSuggesting")
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    private var labels: some View {
        section("What describes this feeling?") {
            ChipFlow {
                ForEach(model.otherLabels, id: \.self) { word in
                    KeptChip(text: word)
                }
                ForEach(model.orderedLabels, id: \.self) { label in
                    WordChip(text: label.title, isSelected: model.labels.contains(label)) { model.toggle(label) }
                        .accessibilityIdentifier("moodLabel-\(label.rawValue)")
                }
            }
        }
    }

    private var associations: some View {
        section("What's having the biggest impact?") {
            ChipFlow {
                ForEach(model.otherAssociations, id: \.self) { word in
                    KeptChip(text: word)
                }
                ForEach(MoodAssociation.allCases, id: \.self) { association in
                    WordChip(text: association.title, isSelected: model.associations.contains(association)) {
                        model.toggle(association)
                    }
                    .accessibilityIdentifier("moodAssociation-\(association.rawValue)")
                }
            }
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    /// The slider's value is the step (1 Very Unpleasant ... 7 Very Pleasant).
    private var valenceBinding: Binding<Double> {
        Binding(
            get: { Double(model.valence.rawValue) },
            set: { model.valence = MoodValence(rawValue: Int($0.rounded())) ?? .neutral })
    }
}

/// A word to pick: the accent fill when picked.
private struct WordChip: View {
    let text: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color(.secondarySystemBackground)),
                    in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A word of the entry that is not Apple's: kept as it is, not a button.
private struct KeptChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5)))
            .accessibilityLabel("\(text), kept")
            .accessibilityIdentifier("moodKeptWord")
    }
}

/// Chips in rows as wide as the sheet: a chip that does not fit goes to the next row.
private struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = rows(subviews, width: width)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = size(of: subviews[index], width: bounds.width)
                subviews[index].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: size.width, height: size.height))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    /// A chip's own size, never wider than the row.
    private func size(of subview: LayoutSubview, width: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard ideal.width > width else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    private func rows(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = size(of: subviews[index], width: width)
            if !row.indices.isEmpty, row.width + spacing + size.width > width {
                rows.append(row)
                row = Row()
            }
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
