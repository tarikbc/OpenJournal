import OpenJournalCore
import Photos
import PhotosUI
import SwiftUI
import UIKit

/// Today's photos (screen 2): one journal day's photos and the places they were taken, to pick before writing.
/// From "+" it opens first and can be skipped; from the editor it adds to the open entry. `onFinish` gets the picks
/// (Add, or Skip from "+"); Close gives nothing.
struct TodayPhotosView: View {
    @State private var model: TodayPhotosModel
    let onFinish: (TodaySelection) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    /// Bumped after "Choose more photos", to read the day again.
    @State private var reloads = 0

    init(model: TodayPhotosModel, onFinish: @escaping (TodaySelection) -> Void) {
        _model = State(initialValue: model)
        self.onFinish = onFinish
    }

    private struct LoadKey: Equatable {
        let day: String
        let reloads: Int
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    daySwitcher
                        .frame(maxWidth: .infinity)
                    notes
                    grid
                    placesSection
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .safeAreaBar(edge: .bottom) { finishButton }
            // While the picks are added, only Close (which stops the adding) closes the sheet.
            .interactiveDismissDisabled(model.isAdding)
            // Any other close (the lock, the editor going away) stops a running Add too.
            .onDisappear { model.close() }
            .navigationTitle(model.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        model.close()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("todayCloseButton")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { finish() } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.glassProminent)
                        .disabled(!model.hasPicks || model.isAdding)
                        .accessibilityLabel("Add to entry")
                }
            }
            .alert(
                model.addFailures == 1 ? "Could not add 1 photo" : "Could not add \(model.addFailures) photos",
                isPresented: failureBinding
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("It is only on this iPhone and could not be read. Try again, or remove it from the selection.")
            }
        }
        .task(id: LoadKey(day: model.day, reloads: reloads)) { await model.load() }
        // Below full height, the system draws the sheet inset, in glass, with the journal above it.
        .presentationDetents([.fraction(0.94), .large])
        .accessibilityIdentifier("todayPhotosSheet")
    }

    // MARK: Day switcher

    private var daySwitcher: some View {
        HStack(spacing: 0) {
            Button { model.previousDay() } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(.rect)
            }
            .accessibilityLabel("Previous day")
            .accessibilityIdentifier("previousDayButton")
            VStack(spacing: 0) {
                Text(Self.dayTitle(model.day))
                    .font(.headline)
                Text(model.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("todaySummary")
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
            Button { model.nextDay() } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44).contentShape(.rect)
            }
            .disabled(!model.canGoForward)
            .accessibilityLabel("Next day")
            .accessibilityIdentifier("nextDayButton")
        }
        .buttonStyle(.plain)
        .fontWeight(.semibold)
        .padding(3)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    static func dayTitle(_ day: String) -> String {
        guard let date = EntryDay.date(from: day) else { return day }
        return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }

    // MARK: Notes

    @ViewBuilder private var notes: some View {
        if let checking = model.checking {
            HStack(spacing: 10) {
                ProgressView(value: Double(checking.done), total: Double(max(checking.total, 1)))
                    .frame(width: 60)
                Text(
                    "Checking \(TodayPhotosModel.plural(checking.total, "photo")) on this iPhone: \(checking.done) done"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        if model.immichOffline {
            note("Immich cannot be reached. Only the photos on this iPhone show.", systemImage: "wifi.slash")
        }
        switch model.access {
        case .denied:
            VStack(alignment: .leading, spacing: 4) {
                note("OpenJournal cannot see the photos on this iPhone. Only photos from Immich show.",
                     systemImage: "photo.badge.exclamationmark")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .font(.footnote.weight(.semibold))
            }
        case .limited:
            VStack(alignment: .leading, spacing: 4) {
                note("OpenJournal sees only the iPhone photos you chose.", systemImage: "photo.on.rectangle")
                Button("Choose more photos") {
                    Task {
                        await LimitedLibraryPicker.present()
                        reloads += 1
                    }
                }
                .font(.footnote.weight(.semibold))
                .accessibilityIdentifier("chooseMorePhotosButton")
            }
        case .full, .notDetermined:
            EmptyView()
        }
    }

    private func note(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    // MARK: Grid

    @ViewBuilder private var grid: some View {
        if model.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 160)
        } else if model.cells.isEmpty {
            Text(model.checking == nil ? "No photos on this day." : "No photos from Immich on this day.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
                ForEach(Array(model.cells.enumerated()), id: \.element.id) { index, cell in
                    Button { model.toggle(cell) } label: {
                        TodayPhotoCell(cell: cell, selected: model.isSelected(cell), library: model.library)
                            .clipShape(Self.cellShape(index: index))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("todayCell")
                }
            }
        }
    }

    /// The first row's outer corners follow the sheet's round corners.
    static func cellShape(index: Int) -> UnevenRoundedRectangle {
        let big: CGFloat = 22
        let small: CGFloat = 8
        return UnevenRoundedRectangle(
            topLeadingRadius: index == 0 ? big : small, bottomLeadingRadius: small, bottomTrailingRadius: small,
            topTrailingRadius: index == 2 ? big : small, style: .continuous)
    }

    // MARK: Places

    @ViewBuilder private var placesSection: some View {
        if !model.places.isEmpty || model.isFindingPlaces {
            VStack(alignment: .leading, spacing: 6) {
                Text("Places from these photos")
                    .font(.footnote.weight(.semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(Array(model.places.enumerated()), id: \.element.id) { index, place in
                        if index > 0 { Divider().padding(.leading, 56) }
                        placeRow(place)
                    }
                    if model.isFindingPlaces {
                        if !model.places.isEmpty { Divider().padding(.leading, 56) }
                        HStack(spacing: 12) {
                            ProgressView().frame(width: 32, height: 32)
                            Text("Finding places…").font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.vertical, 12)
                        .padding(.horizontal, 12)
                    }
                }
                .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 22, style: .continuous))
            }
        }
    }

    private func placeRow(_ place: PhotoPlace) -> some View {
        let chosen = model.isChosen(place)
        return Button { model.toggle(place) } label: {
            HStack(spacing: 12) {
                Image(systemName: "mappin")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(chosen ? Color.white : Color.primary)
                    .frame(width: 32, height: 32)
                    .background(chosen ? Color.accentColor : Color(.systemGray5), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.place.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(Self.placeDetail(place))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: chosen ? "checkmark" : "plus")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(chosen ? "\(place.place.name), added" : "Add \(place.place.name)")
        .accessibilityValue(Self.placeDetail(place))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// "8:40 – 11:15 · 9 photos".
    static func placeDetail(_ place: PhotoPlace) -> String {
        let first = place.first.formatted(date: .omitted, time: .shortened)
        let last = place.last.formatted(date: .omitted, time: .shortened)
        let times = first == last ? first : "\(first) – \(last)"
        return "\(times) · \(TodayPhotosModel.plural(place.count, "photo"))"
    }

    // MARK: Finish

    private var finishButton: some View {
        Button { finish() } label: {
            ZStack {
                Text(model.finishTitle).opacity(model.isAdding ? 0 : 1)
                if model.isAdding { ProgressView() }
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(FinishButtonStyle(prominent: model.hasPicks))
        .controlSize(.large)
        .disabled(!model.canFinish)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .accessibilityIdentifier("todayFinishButton")
    }

    private func finish() {
        Task {
            guard let selection = await model.finish() else { return }
            onFinish(selection)
            dismiss()
        }
    }

    private var failureBinding: Binding<Bool> {
        Binding(get: { model.addFailures > 0 }, set: { if !$0 { model.addFailures = 0 } })
    }
}

/// The tinted glass button for Add, the plain glass button for Skip.
private struct FinishButtonStyle: PrimitiveButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        if prominent {
            Button(role: configuration.role, action: configuration.trigger) { configuration.label }
                .buttonStyle(.glassProminent)
        } else {
            Button(role: configuration.role, action: configuration.trigger) { configuration.label }
                .buttonStyle(.glass)
        }
    }
}

/// One square of the grid: the picture, the time, the pick circle, a video's length, and "On iPhone".
struct TodayPhotoCell: View {
    let cell: TodayPhotosModel.Cell
    let selected: Bool
    let library: LibraryPhotos

    var body: some View {
        picture
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .topLeading) {
                badge { Text(cell.time.formatted(date: .omitted, time: .shortened)) }
                    .padding(6)
            }
            .overlay(alignment: .bottomLeading) {
                if cell.duration != nil || cell.isOnIPhone {
                    badge {
                        HStack(spacing: 3) {
                            if let duration = cell.duration {
                                Image(systemName: "play.fill").font(.system(size: 8))
                                Text(Self.length(duration))
                            }
                            if cell.isOnIPhone {
                                if cell.duration == nil { Text("On iPhone") } else { Image(systemName: "iphone") }
                            }
                        }
                    }
                    .padding(6)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                pickCircle.padding(6)
            }
            .contentShape(.rect)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder private var picture: some View {
        if let ref = cell.immichRef {
            MediaImageView(ref: ref, size: .thumbnail)
        } else if case .onIPhone(let asset) = cell.item {
            LibraryAssetImage(localIdentifier: asset.localIdentifier, library: library)
        }
    }

    private func badge(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.72), in: .capsule)
    }

    private var pickCircle: some View {
        ZStack {
            Circle().fill(selected ? Color.accentColor : Color.white.opacity(0.25))
            Circle().strokeBorder(.white, lineWidth: 2)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .heavy))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 24, height: 24)
        .shadow(color: .black.opacity(0.2), radius: 2)
    }

    /// "0:24", "12:05", "1:02:03".
    static func length(_ seconds: TimeInterval) -> String {
        let duration = Duration.seconds(seconds.rounded())
        return seconds >= 3600
            ? duration.formatted(.time(pattern: .hourMinuteSecond))
            : duration.formatted(.time(pattern: .minuteSecond))
    }

    private var accessibilityText: String {
        let kind =
            switch cell.type {
            case .photo: "Photo"
            case .livePhoto: "Live Photo"
            case .video: "Video"
            }
        var parts = ["\(kind) at \(cell.time.formatted(date: .omitted, time: .shortened))"]
        if let duration = cell.duration { parts.append(Self.length(duration)) }
        if cell.isOnIPhone { parts.append("still on this iPhone") }
        return parts.joined(separator: ", ")
    }
}

/// The picture of a photo or video in this iPhone's library (an "On iPhone" cell).
struct LibraryAssetImage: View {
    let localIdentifier: String
    let library: LibraryPhotos
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                } else if failed {
                    MediaPlaceholder(systemImage: "iphone", text: MediaImageModel.onIPhoneText)
                } else {
                    Rectangle().fill(Color(.secondarySystemBackground))
                }
            }
            .clipped()
            .task(id: localIdentifier) {
                let loaded = await library.image(localIdentifier: localIdentifier, size: .thumbnail)
                guard !Task.isCancelled else { return }
                image = loaded
                failed = loaded == nil
            }
    }
}

/// The system sheet to choose more photos for limited access. With `PHPhotoLibraryPreventAutomaticLimitedAccessAlert`
/// set, iOS never shows it by itself.
@MainActor
enum LimitedLibraryPicker {
    static func present() async {
        guard let controller = topViewController() else { return }
        _ = await PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var controller = scene?.keyWindow?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        return controller
    }
}
