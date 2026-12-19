import MapKit
import OpenJournalCore
import SwiftUI
import UIKit

/// Which of an entry's photos and videos a collage shows, and where: one large cell, one small cell, and a map tile or
/// "+N" (the approved collage card). Every link stays in the entry; the collage only picks what to draw.
struct CollageLayout: Equatable, Sendable {
    enum Cell: Hashable, Sendable {
        /// The entry's media at `index`. `more` > 0 draws "+more" over it: the media the collage does not show.
        case media(index: Int, more: Int)
        /// A small Apple map of the entry's first place.
        case map
    }

    enum Shape: Equatable, Sendable {
        /// No collage (no media, no place).
        case none
        /// One cell, the full width.
        case single
        /// The large cell and one cell beside it, both full height.
        case pair
        /// The large cell and two cells stacked beside it.
        case trio
    }

    let shape: Shape
    /// In drawing order: the large cell first.
    let cells: [Cell]

    static let none = CollageLayout(shape: .none, cells: [])

    /// The layout for `mediaCount` photos and videos, with a map tile when `hasPlace`:
    ///
    /// | media | no place                      | place                         |
    /// |-------|-------------------------------|-------------------------------|
    /// | 0     | none                          | the map, full width           |
    /// | 1     | the photo, full width         | photo, map                    |
    /// | 2     | photo, photo                  | photo, photo, map             |
    /// | 3     | photo, photo, photo           | photo, photo "+1", map        |
    /// | n ≥ 4 | photo, photo, photo "+(n-3)"  | photo, photo "+(n-2)", map    |
    static func make(mediaCount: Int, hasPlace: Bool) -> CollageLayout {
        let count = max(mediaCount, 0)
        switch (count, hasPlace) {
        case (0, false):
            return .none
        case (0, true):
            return CollageLayout(shape: .single, cells: [.map])
        case (1, false):
            return CollageLayout(shape: .single, cells: [.media(index: 0, more: 0)])
        case (1, true):
            return CollageLayout(shape: .pair, cells: [.media(index: 0, more: 0), .map])
        case (2, false):
            return CollageLayout(shape: .pair, cells: [.media(index: 0, more: 0), .media(index: 1, more: 0)])
        case (_, true):
            return CollageLayout(
                shape: .trio, cells: [.media(index: 0, more: 0), .media(index: 1, more: count - 2), .map])
        default:
            return CollageLayout(
                shape: .trio,
                cells: [.media(index: 0, more: 0), .media(index: 1, more: 0), .media(index: 2, more: count - 3)])
        }
    }

    /// How many of the entry's media the cells draw.
    var mediaShown: Int {
        cells.filter { if case .media = $0 { true } else { false } }.count
    }
}

/// How a collage sits: inside a timeline card (inset, round outer corners) or at the top edge of the reading view.
enum CollageStyle: Sendable {
    case card
    case edge

    var gap: CGFloat { 3 }
    var inset: CGFloat { self == .card ? 6 : 0 }
    var outerRadius: CGFloat { self == .card ? 24 : 0 }
    var innerRadius: CGFloat { self == .card ? 6 : 0 }
}

/// An entry's collage (`CollageLayout`): pictures from Immich or this iPhone (`MediaImageView`, thumbnails; the
/// reading view's large cell uses the preview), a play symbol on videos, "+N", the map tile, and the
/// "N photos still on iPhone" badge. Placeholders show while Immich cannot be reached or an asset is gone.
struct CollageView: View {
    let media: [MediaRef]
    let place: Place?
    let layout: CollageLayout
    let style: CollageStyle
    /// The height under the top edge that bars cover (the reading view's glass buttons): the play symbols of the top
    /// cells sit below it.
    var topInset: CGFloat = 0
    /// Opens the viewer at a media index. Nil: the cells are not buttons (the whole card is).
    var open: ((Int) -> Void)?

    @Environment(\.displayScale) private var displayScale

    /// What a cell loads: in the reading view every cell loads Immich's preview (as the viewer does); on a card the
    /// large cell loads the preview scaled down to the cell's pixels, and the small cells load thumbnails.
    struct Picture: Equatable, Sendable {
        let size: ImmichMediaSize
        let fill: PixelSize?
    }

    static func picture(style: CollageStyle, isLarge: Bool, cell: CGSize, scale: CGFloat) -> Picture {
        switch style {
        case .edge:
            return Picture(size: .preview, fill: nil)
        case .card:
            guard isLarge, let fill = PixelSize(points: cell, scale: scale) else {
                return Picture(size: .thumbnail, fill: nil)
            }
            return Picture(size: .preview, fill: fill)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let gap = style.gap
            switch layout.shape {
            case .none:
                EmptyView()
            case .single:
                cell(
                    at: 0, corners: corners(top: true, leading: true, trailing: true), atTop: true,
                    size: CGSize(width: width, height: height)
                )
                .frame(width: width, height: height)
            case .pair, .trio:
                let large = ((width - gap) * 2 / 3).rounded()
                let side = width - gap - large
                HStack(spacing: gap) {
                    cell(
                        at: 0, corners: corners(top: true, leading: true, trailing: false), atTop: true,
                        size: CGSize(width: large, height: height)
                    )
                    .frame(width: large, height: height)
                    if layout.shape == .pair {
                        cell(
                            at: 1, corners: corners(top: true, leading: false, trailing: true), atTop: true,
                            size: CGSize(width: side, height: height)
                        )
                        .frame(width: side, height: height)
                    } else {
                        let top = ((height - gap) / 2).rounded()
                        VStack(spacing: gap) {
                            cell(
                                at: 1, corners: corners(top: true, leading: false, trailing: true), atTop: true,
                                size: CGSize(width: side, height: top)
                            )
                            .frame(width: side, height: top)
                            cell(
                                at: 2, corners: corners(top: false, leading: false, trailing: true), atTop: false,
                                size: CGSize(width: side, height: height - gap - top)
                            )
                            .frame(width: side, height: height - gap - top)
                        }
                    }
                }
            }
        }
        .padding([.horizontal, .top], style.inset)
        .overlay(alignment: .bottomLeading) { pendingBadge }
    }

    /// The top corners on the outside of the collage are round like the card; all others are small.
    private func corners(top: Bool, leading: Bool, trailing: Bool) -> UnevenRoundedRectangle {
        let outer = style.outerRadius
        let inner = style.innerRadius
        return UnevenRoundedRectangle(
            topLeadingRadius: top && leading ? outer : inner, bottomLeadingRadius: inner,
            bottomTrailingRadius: inner, topTrailingRadius: top && trailing ? outer : inner, style: .continuous)
    }

    @ViewBuilder private func cell(
        at position: Int, corners: UnevenRoundedRectangle, atTop: Bool, size: CGSize
    ) -> some View {
        if layout.cells.indices.contains(position) {
            switch layout.cells[position] {
            case .map:
                if let place {
                    MapTile(point: GeoPoint(latitude: place.latitude, longitude: place.longitude))
                        .clipShape(corners)
                        .accessibilityLabel("Map of \(place.name)")
                }
            case .media(let index, let more):
                if media.indices.contains(index) {
                    mediaCell(
                        index: index, more: more, inset: atTop ? topInset : 0,
                        picture: Self.picture(style: style, isLarge: position == 0, cell: size, scale: displayScale))
                        .clipShape(corners)
                        .contentShape(corners)
                }
            }
        }
    }

    @ViewBuilder private func mediaCell(index: Int, more: Int, inset: CGFloat, picture request: Picture) -> some View {
        let ref = media[index]
        let picture = MediaImageView(ref: ref, size: request.size, fill: request.fill)
            .overlay {
                if ref.type == .video { PlayBadge(large: style == .edge).padding(.top, inset) }
            }
            .overlay(alignment: .bottomTrailing) {
                if more > 0 {
                    Text("+\(more)")
                        .font((style == .edge ? Font.subheadline : .footnote).weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: .capsule)
                        // Badges on a picture of fixed size stop growing at large text sizes.
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .padding(8)
                        .accessibilityHidden(true)
                }
            }
        if let open {
            Button { open(index) } label: { picture }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.cellLabel(media, index: index, more: more))
                .accessibilityIdentifier("entryMediaCell")
        } else {
            picture
        }
    }

    @ViewBuilder private var pendingBadge: some View {
        let pending = EntryCardContent.pendingCount(media)
        if pending > 0 {
            Label(EntryCardContent.pendingText(pending), systemImage: "iphone")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glassEffect(.regular, in: .capsule)
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
                .padding(style.inset + 8)
                .accessibilityIdentifier("pendingPhotosBadge")
        }
    }

    /// "Open photo 1 of 5", "Open video 2 of 5", "Open 2 more photos" (the media after the cell: "videos" when all are
    /// videos, "photos and videos" when both).
    static func cellLabel(_ media: [MediaRef], index: Int, more: Int) -> String {
        if more > 0 {
            let hidden = media.dropFirst(index + 1).prefix(more)
            let videos = hidden.count { $0.type == .video }
            let kind =
                switch (videos, hidden.count - videos) {
                case (0, _): more == 1 ? "photo" : "photos"
                case (_, 0): more == 1 ? "video" : "videos"
                default: "photos and videos"
                }
            return "Open \(more) more \(kind)"
        }
        let kind =
            switch media[index].type {
            case .photo: "photo"
            case .video: "video"
            case .livePhoto: "Live Photo"
            }
        var label = "Open \(kind) \(index + 1) of \(media.count)"
        if case .pending = media[index].link { label += ", still on this iPhone" }
        return label
    }
}

/// The play symbol over a video, in glass.
private struct PlayBadge: View {
    let large: Bool

    var body: some View {
        Image(systemName: "play.fill")
            .font(large ? .body : .caption)
            .frame(width: large ? 40 : 26, height: large ? 40 : 26)
            .glassEffect(.regular, in: .circle)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .accessibilityHidden(true)
    }
}

// MARK: Map tile

/// A small Apple map around a point, with a pin in the middle. The picture comes from Apple Maps
/// (`MKMapSnapshotter`); the coordinates go nowhere else. Until it comes, or without a network, a plain map
/// background shows.
struct MapTile: View {
    let point: GeoPoint

    @Environment(\.mapSnapshots) private var snapshots
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    /// The picture loaded for a key (the key changes with the size or the appearance).
    @State private var loaded: (key: MapSnapshots.Key, image: UIImage)?

    /// How long a tile waits before it asks Apple Maps: a card that scrolls past quickly asks nothing.
    static let startDelay: Duration = .milliseconds(150)

    var body: some View {
        GeometryReader { proxy in
            let key = MapSnapshots.Key(
                point: point, width: Int(proxy.size.width.rounded()), height: Int(proxy.size.height.rounded()),
                dark: colorScheme == .dark, scale: displayScale)
            let shown = loaded.flatMap { $0.key == key ? $0.image : nil } ?? snapshots?.cached(key)
            ZStack {
                MapBackground()
                if let shown {
                    Image(uiImage: shown)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                Image(systemName: "mappin.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .font(.system(size: min(28, max(18, proxy.size.height * 0.24))))
                    .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .task(id: key) {
                guard let snapshots, key.width > 0, key.height > 0,
                    let image = await snapshots.snapshot(key, after: Self.startDelay)
                else { return }
                loaded = (key, image)
            }
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
    }
}

/// A plain map background (land and two roads), for a tile with no map picture yet.
private struct MapBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let land = dark ? Color(red: 0.17, green: 0.20, blue: 0.22) : Color(red: 0.90, green: 0.92, blue: 0.89)
        let road = dark ? Color(red: 0.24, green: 0.27, blue: 0.30) : Color.white
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(land))
            var first = Path()
            first.move(to: CGPoint(x: 0, y: size.height * 0.7))
            first.addLine(to: CGPoint(x: size.width, y: size.height * 0.34))
            context.stroke(first, with: .color(road), lineWidth: max(3, size.height * 0.07))
            var second = Path()
            second.move(to: CGPoint(x: size.width * 0.33, y: 0))
            second.addLine(to: CGPoint(x: size.width * 0.58, y: size.height))
            context.stroke(second, with: .color(road), lineWidth: max(2, size.height * 0.045))
        }
    }
}

/// Map pictures for the map tiles, in memory only (never on disk), emptied on every lock: a picture shows where an
/// entry was written. One snapshot per point, size and appearance. The least recently used pictures go above
/// `capacity` decoded bytes (the imported journal has hundreds of places).
@MainActor
final class MapSnapshots {
    struct Key: Hashable, Sendable {
        var point: GeoPoint
        var width: Int
        var height: Int
        var dark: Bool
        var scale: CGFloat
    }

    static let defaultCapacity = 32 * 1024 * 1024

    /// Decoded bytes kept at most.
    let capacity: Int
    private var index = LRUIndex<Key>()
    private var images: [Key: UIImage] = [:]
    /// Advanced by `clear()`: a snapshot that started before is not kept.
    private var generation = 0
    private let makeImage: @MainActor (Key) async -> UIImage?

    /// `makeImage` draws the map for a key; the default asks Apple Maps.
    init(capacity: Int = MapSnapshots.defaultCapacity, makeImage: (@MainActor (Key) async -> UIImage?)? = nil) {
        self.capacity = capacity
        self.makeImage = makeImage ?? { await MapSnapshots.appleMap($0) }
    }

    /// The decoded bytes kept now.
    var totalCost: Int { index.totalCost }

    func cached(_ key: Key) -> UIImage? {
        guard let image = images[key] else { return nil }
        index.touch(key)
        return image
    }

    func store(_ image: UIImage, for key: Key) {
        let cost = ThumbnailStore.cost(of: image)
        guard cost <= capacity else { return }
        images[key] = image
        index.insert(key, cost: cost)
        for old in index.evict(toFit: capacity) { images[old] = nil }
    }

    /// The cached picture, or a new one from Apple Maps after waiting `delay` (nil when it fails, or when the task is
    /// cancelled: then, during the wait, nothing is asked).
    func snapshot(_ key: Key, after delay: Duration = .zero) async -> UIImage? {
        if let image = cached(key) { return image }
        if delay > .zero {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return nil }
            if let image = cached(key) { return image }
        }
        let started = generation
        guard let image = await makeImage(key), !Task.isCancelled, generation == started else { return nil }
        store(image, for: key)
        return image
    }

    func clear() {
        generation += 1
        images = [:]
        index.removeAll()
    }

    /// A snapshot about 700 m across, without points of interest.
    private static func appleMap(_ key: Key) async -> UIImage? {
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: key.point.latitude, longitude: key.point.longitude),
            latitudinalMeters: 700, longitudinalMeters: 700)
        options.size = CGSize(width: key.width, height: key.height)
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = key.dark ? .dark : .light
            traits.displayScale = key.scale
        }
        options.pointOfInterestFilter = .excludingAll
        options.showsBuildings = false
        let run = SnapshotRun(MKMapSnapshotter(options: options))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in run.start(continuation) }
        } onCancel: {
            Task { @MainActor in run.cancel() }
        }
    }
}

/// One snapshot: it answers once, with the picture, or nil after a failure or a cancel.
@MainActor
private final class SnapshotRun {
    private let snapshotter: MKMapSnapshotter
    private var continuation: CheckedContinuation<UIImage?, Never>?
    private var cancelled = false

    init(_ snapshotter: MKMapSnapshotter) {
        self.snapshotter = snapshotter
    }

    func start(_ continuation: CheckedContinuation<UIImage?, Never>) {
        guard !cancelled else {
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
        snapshotter.start { [weak self] snapshot, _ in
            self?.finish(snapshot?.image)
        }
    }

    func cancel() {
        cancelled = true
        snapshotter.cancel()
        finish(nil)
    }

    private func finish(_ image: UIImage?) {
        continuation?.resume(returning: image)
        continuation = nil
    }
}

extension EnvironmentValues {
    /// The map pictures of the map tiles (`AppModel.mapSnapshots`). Nil: tiles show the plain map background.
    @Entry var mapSnapshots: MapSnapshots? = nil
}
