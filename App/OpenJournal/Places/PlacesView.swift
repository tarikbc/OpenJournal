import OpenJournalCore
import SwiftUI

/// The Places page (G2), from the timeline's Places button: every entry on one map, with the year chips on top and,
/// at the bottom, a glass panel with the photo read's progress, the Immich line and the "no place" line. A pin or a
/// group of pins opens its entries in a sheet; a row there opens the entry once the sheet has closed.
///
/// Each part reads only what it shows, so the store's progress (hundreds of updates in a read) redraws the progress
/// line alone, never the pins. The lock closes the page with the timeline.
struct PlacesView: View {
    let today: String
    let open: (UUID) -> Void

    @State private var model: PlacesModel
    /// The entry a sheet row chose: it opens once the sheet has closed.
    @State private var chosen: UUID?

    init(
        repository: JournalRepository, positions: PhotoPositions, focus: PlacesFocus?, today: String,
        open: @escaping (UUID) -> Void
    ) {
        _model = State(initialValue: PlacesModel(repository: repository, positions: positions, focus: focus))
        self.today = today
        self.open = open
    }

    var body: some View {
        PlacesMapLayer(model: model)
            .ignoresSafeArea()
            .safeAreaBar(edge: .top) { PlacesYearChips(model: model) }
            .safeAreaBar(edge: .bottom) { PlacesPanel(model: model) }
            .navigationTitle("Places")
            .navigationBarTitleDisplayMode(.inline)
            .task { await model.appear() }
            .sheet(item: $model.selection, onDismiss: openChosen) { selection in
                PlaceEntriesSheet(entries: model.entries(for: selection.entryIDs), today: today) { id in
                    chosen = id
                    model.selection = nil
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
    }

    private func openChosen() {
        guard let id = chosen else { return }
        chosen = nil
        open(id)
    }
}

/// The map with the pins of the chosen year. It reads the entries, the photo points, the year and whether the photo
/// read runs, not the store's progress.
private struct PlacesMapLayer: View {
    let model: PlacesModel

    var body: some View {
        PlacesMapView(pins: model.pins, focus: model.focus?.center, isReading: model.isReadingPhotos) {
            model.select($0)
        }
    }
}

/// "All" and one chip per year with entries on the map. A year chip picks that year, or turns it off again. A chosen
/// year that loses its last entry turns off (`PlacesModel.yearsChanged`).
private struct PlacesYearChips: View {
    let model: PlacesModel

    var body: some View {
        let year = model.year
        let years = model.years
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                GlassChip("All", identifier: "placesChip-all", isOn: year == nil) { model.year = nil }
                ForEach(years, id: \.self) { chip in
                    GlassChip(String(chip), identifier: "placesChip-\(chip)", isOn: year == chip) {
                        model.year = year == chip ? nil : chip
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .onChange(of: years) { _, years in model.yearsChanged(to: years) }
    }
}

/// The glass panel under the map: the progress line while photos are read, the Immich line when they cannot be, and
/// the "no place" line.
private struct PlacesPanel: View {
    let model: PlacesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PlacesProgressLine(model: model)
            PlacesImmichLine(model: model)
            PlacesUnplacedLine(model: model)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

/// "Finding photo places… N of M": reads only the store's state.
private struct PlacesProgressLine: View {
    let model: PlacesModel

    var body: some View {
        if let line = model.progressLine {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(line)
                    .monospacedDigit()
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(line)
            .accessibilityIdentifier("placesProgress")
        }
    }
}

/// The Immich line: reads only the store's state.
private struct PlacesImmichLine: View {
    let model: PlacesModel

    var body: some View {
        if let line = model.immichLine {
            Label(line, systemImage: "info.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line)
                .accessibilityIdentifier("placesImmichLine")
        }
    }
}

/// "2 entries have no place.": reads the entries, the photo points and the year.
private struct PlacesUnplacedLine: View {
    let model: PlacesModel

    var body: some View {
        Text(model.unplacedLine)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .accessibilityIdentifier("placesUnplacedLine")
    }
}
