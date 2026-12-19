import OpenJournalCore
import SwiftUI
import UIKit

/// Gives the picture of a photo that is still only on this iPhone (a pending link), from the photo library.
/// The library code (plan 2b-1 Task 3) provides it through `\.pendingPhotoLoader`.
protocol PendingPhotoLoading: Sendable {
    func image(for photo: PendingPhoto, size: ImmichMediaSize) async -> UIImage?
    /// The picture scaled to just fill a cell of `fill` pixels.
    func image(for photo: PendingPhoto, fill: PixelSize) async -> UIImage?
}

extension PendingPhotoLoading {
    /// A loader that cannot scale gives its large picture.
    func image(for photo: PendingPhoto, fill: PixelSize) async -> UIImage? {
        await image(for: photo, size: .preview)
    }
}

extension EnvironmentValues {
    /// Immich media for the views. Nil before the journal opens, or without an Immich key.
    @Entry var mediaLoader: (any MediaLoading)? = nil
    /// Photos still on this iPhone. Nil until the library code provides it.
    @Entry var pendingPhotoLoader: (any PendingPhotoLoading)? = nil
}

/// Why a picture or a video of an Immich link cannot show.
enum MediaFailure: Equatable, Sendable {
    /// Immich says the asset is not there (404) or it is in Immich's trash. The link stays in the entry.
    case missing
    /// Immich cannot give it now: offline, a refused key, or Immich cannot say whether it has the asset. Never treated
    /// as missing.
    case offline
    /// Immich has the asset but did not give this picture or video: a new upload whose thumbnail Immich has not made
    /// yet, or an error on Immich's side for that one asset. Immich answers, so it is not offline.
    case processing

    /// Sorts a load error. A transport error is offline at once. An answer from Immich that is not a picture asks
    /// `exists(id:)`: Immich's "not found" makes the asset missing; an asset that is there is processing. Nil when the
    /// load was cancelled.
    static func classify(_ error: Error, id: String, media: any MediaLoading) async -> MediaFailure? {
        if error is CancellationError { return nil }
        if let error = error as? URLError { return error.code == .cancelled ? nil : .offline }
        if (error as? ImmichMediaError) == .notAnAssetId { return .missing }
        if let error = error as? ImmichError, error == .unauthorized || error == .forbidden { return .offline }
        do {
            return try await media.exists(id: id) ? .processing : .missing
        } catch {
            return .offline
        }
    }
}

/// Loads the picture of one media link and says what to show until it can.
@MainActor @Observable
final class MediaImageModel {
    enum State: Equatable {
        case loading
        case image(UIImage)
        /// "Not in Immich": a neutral placeholder.
        case missing
        /// Immich cannot give the picture now: a cached smaller picture, or nil for the blurred placeholder.
        case offline(UIImage?)
        /// A photo still on this iPhone that the library cannot show (yet).
        case onIPhone
        /// "Processing in Immich": Immich has the asset but not its picture yet (a photo linked just after its upload).
        case processing
        /// Immich refused the key (401, 403): a cached smaller picture, or nil for the placeholder. Waiting does not
        /// help; a new key in Settings does.
        case keyRefused(UIImage?)
    }

    static let keyRefusedText = "Immich refused the key"
    static let keyRefusedHint = "Change it in Settings."

    /// Immich refused the key (not offline, not missing).
    static func isKeyRefusal(_ error: Error) -> Bool {
        guard let error = error as? ImmichError else { return false }
        return error == .unauthorized || error == .forbidden
    }

    static let missingText = "Not in Immich"
    static let onIPhoneText = "On iPhone"
    static let processingText = "Processing in Immich"

    let ref: MediaRef
    let size: ImmichMediaSize
    /// Nil: the whole picture. Otherwise the picture is scaled down to just fill a cell of this many pixels.
    let fill: PixelSize?
    private(set) var state: State
    @ObservationIgnored private let media: (any MediaLoading)?
    @ObservationIgnored private let library: (any PendingPhotoLoading)?
    /// How long a picture that Immich is still processing waits before the one more try.
    @ObservationIgnored private let processingRetryDelay: Duration
    /// The first wait before an offline picture is tried again; each next wait is twice as long.
    @ObservationIgnored private let retryDelay: Duration
    /// After a network change, the wait for the path to settle before the next try.
    @ObservationIgnored private let retrySettle: Duration

    /// The longest wait between two tries while Immich cannot give the picture.
    static let maxRetryDelay: Duration = .seconds(300)

    /// The wait after `delay`: twice as long, at most `maxRetryDelay`.
    static func nextDelay(after delay: Duration) -> Duration {
        min(delay * 2, maxRetryDelay)
    }

    init(
        ref: MediaRef, size: ImmichMediaSize, fill: PixelSize? = nil, media: (any MediaLoading)?,
        library: (any PendingPhotoLoading)? = nil, processingRetryDelay: Duration = .seconds(4),
        retryDelay: Duration = .seconds(30), retrySettle: Duration = .seconds(2)
    ) {
        self.ref = ref
        self.size = size
        self.fill = fill
        self.media = media
        self.library = library
        self.processingRetryDelay = processingRetryDelay
        self.retryDelay = retryDelay
        self.retrySettle = retrySettle
        state = Self.initialState(ref: ref, size: size, fill: fill, media: media)
    }

    /// A picture that is in memory shows at once, with no loading frame.
    static func initialState(
        ref: MediaRef, size: ImmichMediaSize, fill: PixelSize? = nil, media: (any MediaLoading)?
    ) -> State {
        guard case .immich(let id) = ref.link, let image = media?.cachedImage(id: id, size: size, fill: fill) else {
            return .loading
        }
        return .image(image)
    }

    func load() async {
        switch ref.link {
        case .immich(let id): await loadImmich(id)
        case .pending(let photo): await loadPending(photo)
        }
    }

    /// Loads, then, while Immich cannot give the picture (`.offline`), tries again: after each network change (once
    /// the path settled, `retrySettle`), and after `retryDelay`, each wait twice as long up to `maxRetryDelay`. A key
    /// that Immich refused is tried again only after a network change (a new key loads every cell again). The offline
    /// picture stays while it tries. It ends with any other state, without Immich, or when the cell goes away (its
    /// task is cancelled).
    func run() async {
        guard case .immich(let id) = ref.link else {
            await load()
            return
        }
        var delay = retryDelay
        while true {
            let seen = media?.network?.value
            await loadImmich(id)
            let keyRefused: Bool
            switch state {
            case .offline: keyRefused = false
            case .keyRefused: keyRefused = true
            default: return
            }
            guard let media, !Task.isCancelled else { return }
            if keyRefused, media.network == nil { return }
            await Self.waitForRetry(
                after: keyRefused ? nil : delay, settle: retrySettle, network: media.network, seen: seen)
            guard !Task.isCancelled else { return }
            delay = Self.nextDelay(after: delay)
        }
    }

    /// Returns after `delay` (never when nil), or `settle` after the first network change since `seen` (at once when
    /// the network changed during the last try), or when the task is cancelled.
    private nonisolated static func waitForRetry(
        after delay: Duration?, settle: Duration, network: NetworkGeneration?, seen: Int?
    ) async {
        await withTaskGroup(of: Void.self) { group in
            if let delay { group.addTask { try? await Task.sleep(for: delay) } }
            if let network, let seen {
                group.addTask {
                    await network.waitForChange(after: seen)
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(for: settle)
                }
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// Immich's picture. When Immich has the asset but not the picture yet (`.processing`: a photo linked just after
    /// its upload), it shows "Processing in Immich" and tries once more after `processingRetryDelay`; it stays there
    /// when the picture is still not ready. Never "offline" for an Immich that answers.
    private func loadImmich(_ id: String) async {
        if case .image = state { return }
        guard let media else {
            state = .offline(nil)
            return
        }
        for attempt in 0..<2 {
            do {
                state = .image(try await media.image(id: id, size: size, fill: fill))
                return
            } catch {
                guard let failure = await MediaFailure.classify(error, id: id, media: media), !Task.isCancelled else {
                    return
                }
                switch failure {
                case .missing:
                    state = .missing
                    return
                case .offline:
                    // Offline full screen still shows the thumbnail when this iPhone has it.
                    let fallback = size == .preview ? await media.storedImage(id: id, size: .thumbnail) : nil
                    guard !Task.isCancelled else { return }
                    state = Self.isKeyRefusal(error) ? .keyRefused(fallback) : .offline(fallback)
                    return
                case .processing:
                    state = .processing
                    guard attempt == 0 else { return }
                    try? await Task.sleep(for: processingRetryDelay)
                    guard !Task.isCancelled else { return }
                }
            }
        }
    }

    private func loadPending(_ photo: PendingPhoto) async {
        let picture: UIImage?
        if let library, let fill {
            picture = await library.image(for: photo, fill: fill)
        } else {
            picture = await library?.image(for: photo, size: size)
        }
        guard let image = picture else {
            if !Task.isCancelled { state = .onIPhone }
            return
        }
        guard !Task.isCancelled else { return }
        state = .image(image)
    }
}

/// The picture of one media link: an Immich thumbnail or preview, a photo still on this iPhone, or a placeholder
/// ("Not in Immich", "Processing in Immich", blurred while Immich is offline). It fills the space it is given; give it
/// a frame.
struct MediaImageView: View {
    let ref: MediaRef
    var size: ImmichMediaSize = .thumbnail
    var contentMode: ContentMode = .fill
    /// The cell's size in pixels, to decode the picture scaled down to fill it. Nil: the whole picture.
    var fill: PixelSize? = nil

    @Environment(\.mediaLoader) private var media
    @Environment(\.pendingPhotoLoader) private var library
    @State private var model: MediaImageModel?

    /// What the picture's load depends on: a change loads it again.
    struct LoadKey: Equatable {
        let ref: MediaRef
        let size: ImmichMediaSize
        let fill: PixelSize?
        /// The media layer itself, not only whether there is one: a new Immich key makes a new one.
        let media: ObjectIdentifier?
        let hasLibrary: Bool
    }

    static func loadKey(
        ref: MediaRef, size: ImmichMediaSize, fill: PixelSize?, media: (any MediaLoading)?,
        library: (any PendingPhotoLoading)?
    ) -> LoadKey {
        LoadKey(
            ref: ref, size: size, fill: fill, media: media.map { ObjectIdentifier($0) }, hasLibrary: library != nil)
    }

    var body: some View {
        // A view that gets another link keeps its old model until the task runs: never show the old picture.
        let current = model.flatMap { $0.ref == ref && $0.size == size && $0.fill == fill ? $0 : nil }
        let state = current?.state ?? MediaImageModel.initialState(ref: ref, size: size, fill: fill, media: media)
        Color.clear
            .overlay { content(state) }
            .clipped()
            .contentShape(.rect)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.accessibilityLabel(ref: ref, state: state))
            .accessibilityAddTraits(.isImage)
            .task(id: Self.loadKey(ref: ref, size: size, fill: fill, media: media, library: library)) {
                let model = MediaImageModel(ref: ref, size: size, fill: fill, media: media, library: library)
                self.model = model
                await model.run()
            }
    }

    @ViewBuilder private func content(_ state: MediaImageModel.State) -> some View {
        switch state {
        case .image(let image), .offline(.some(let image)):
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: contentMode)
        case .loading:
            ZStack {
                Rectangle().fill(Color(.secondarySystemBackground))
                if size == .preview { ProgressView() }
            }
        case .missing:
            MediaPlaceholder(systemImage: "photo.badge.exclamationmark", text: MediaImageModel.missingText)
        case .offline(.none):
            BlurredMediaPlaceholder()
        case .onIPhone:
            MediaPlaceholder(systemImage: "iphone", text: MediaImageModel.onIPhoneText)
        case .processing:
            MediaPlaceholder(systemImage: "hourglass", text: MediaImageModel.processingText)
        case .keyRefused(.some(let image)):
            // Full screen: the thumbnail this iPhone has, and why there is no more.
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: contentMode)
                .overlay(alignment: .bottom) {
                    Label(
                        "\(MediaImageModel.keyRefusedText). \(MediaImageModel.keyRefusedHint)", systemImage: "key.slash"
                    )
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .glassEffect()
                    .padding(.bottom, 12)
                }
        case .keyRefused(.none):
            MediaPlaceholder(systemImage: "key.slash", text: Self.keyRefusedPlaceholderText(size: size))
        }
    }

    /// The words of the refused-key placeholder: full screen also says where to change the key.
    static func keyRefusedPlaceholderText(size: ImmichMediaSize) -> String {
        size == .preview
            ? "\(MediaImageModel.keyRefusedText). \(MediaImageModel.keyRefusedHint)" : MediaImageModel.keyRefusedText
    }

    static func accessibilityLabel(ref: MediaRef, state: MediaImageModel.State) -> String {
        let kind =
            switch ref.type {
            case .photo: "Photo"
            case .video: "Video"
            case .livePhoto: "Live Photo"
            }
        let note: String? =
            switch state {
            case .missing: MediaImageModel.missingText
            case .offline(.none): "Immich is offline"
            case .onIPhone: MediaImageModel.onIPhoneText
            case .processing: MediaImageModel.processingText
            case .loading: "Loading"
            case .keyRefused: "\(MediaImageModel.keyRefusedText). \(MediaImageModel.keyRefusedHint)"
            case .image, .offline(.some): nil
            }
        let caption = ref.caption?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [kind, note, caption].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// A neutral placeholder with a symbol and a short text. The text drops out when the space is too small.
struct MediaPlaceholder: View {
    let systemImage: String
    let text: String

    var body: some View {
        ZStack {
            Rectangle().fill(Color(.secondarySystemBackground))
            ViewThatFits {
                VStack(spacing: 4) {
                    Image(systemName: systemImage).imageScale(.large)
                    Text(text)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                }
                .padding(6)
                Image(systemName: systemImage)
            }
            .foregroundStyle(.secondary)
        }
    }
}

/// What shows for a picture that Immich cannot give now and this iPhone has not kept: soft blurred shapes and a small
/// offline symbol.
struct BlurredMediaPlaceholder: View {
    var body: some View {
        ZStack {
            Rectangle().fill(Color(.secondarySystemBackground))
            GeometryReader { proxy in
                let side = min(proxy.size.width, proxy.size.height)
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.22))
                        .frame(width: side * 0.9, height: side * 0.9)
                        .position(x: proxy.size.width * 0.3, y: proxy.size.height * 0.35)
                    Circle()
                        .fill(Color(.systemGray3).opacity(0.6))
                        .frame(width: side * 0.8, height: side * 0.8)
                        .position(x: proxy.size.width * 0.75, y: proxy.size.height * 0.7)
                }
                .blur(radius: max(8, side * 0.18))
            }
            Image(systemName: "icloud.slash")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .clipped()
    }
}

#Preview("Placeholders") {
    let missing = MediaRef(link: .immich(assetId: "not-a-uuid"), type: .photo)
    HStack {
        MediaImageView(ref: missing).frame(width: 120, height: 120)
        MediaPlaceholder(systemImage: "photo.badge.exclamationmark", text: MediaImageModel.missingText)
            .frame(width: 120, height: 120)
        BlurredMediaPlaceholder().frame(width: 120, height: 120)
    }
}
