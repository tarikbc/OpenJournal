import AVFoundation
import AVKit
import OpenJournalCore
import SwiftUI

/// An entry's photos and videos full screen: swipe between them, pinch to zoom a photo, play a video. A Live Photo
/// shows its still (the motion comes later). Pictures are Immich previews; offline, the cached thumbnail shows.
struct MediaViewer: View {
    let media: [MediaRef]
    @State private var selection: Int
    @Environment(\.dismiss) private var dismiss

    init(media: [MediaRef], selection: Int = 0) {
        self.media = media
        _selection = State(initialValue: media.indices.contains(selection) ? selection : 0)
    }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(Array(media.enumerated()), id: \.offset) { index, ref in
                MediaViewerPage(ref: ref, isCurrent: index == selection)
                    .accessibilityValue(media.count > 1 ? "\(index + 1) of \(media.count)" : "")
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: media.count > 1 ? .always : .never))
        .indexViewStyle(.page(backgroundDisplayMode: .interactive))
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("mediaViewerClose")
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .overlay(alignment: .bottom) {
            if let caption = caption {
                Text(caption)
                    .font(.callout)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(in: .rect(cornerRadius: 18))
                    .padding(.horizontal, 16)
                    .padding(.bottom, media.count > 1 ? 44 : 16)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
    }

    private var caption: String? {
        guard media.indices.contains(selection) else { return nil }
        let text = media[selection].caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}

/// One page of the viewer.
private struct MediaViewerPage: View {
    let ref: MediaRef
    let isCurrent: Bool

    var body: some View {
        switch (ref.type, ref.link) {
        case (.video, .immich(let id)):
            VideoPage(assetId: id, isCurrent: isCurrent)
        case (.video, .pending), (.photo, _), (.livePhoto, _):
            ZoomableView {
                MediaImageView(ref: ref, size: .preview, contentMode: .fit)
            }
            .overlay(alignment: .topTrailing) {
                if ref.type == .livePhoto {
                    Label("Live", systemImage: "livephoto")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .glassEffect()
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

// MARK: Video

/// Loads the player for one Immich video, and keeps it on an address that is allowed now.
///
/// AVFoundation keeps the URL it was given and sends the key with every request it makes for it, also after the
/// iPhone moves to another network. So on every network change (`media.network`, the signal Immich's selector
/// follows) the player is stopped at once and its item removed, so nothing more goes to the old address. Then it is
/// built again through `playbackSource`, which asks the selector again: the home address only while the server's
/// home proof holds on the new network, else the away address. It continues where it stopped. `tearDown()` stops it
/// for good (the page went away, or the journal locked). External playback (AirPlay video) is off: the receiver would
/// load the URL itself and get the key.
@MainActor @Observable
final class VideoModel {
    enum State: Equatable {
        case loading
        case ready(AVPlayer)
        case missing
        case offline
        /// AVFoundation could not play the video that Immich gave (its item failed).
        case unplayable
        /// Immich refused the key (401, 403).
        case keyRefused
    }

    static let unplayableText = "This video cannot play"

    /// True when `error`, or an error under it (`NSUnderlyingErrorKey`), comes from the network (`NSURLErrorDomain`).
    static func isNetworkError(_ error: Error?) -> Bool {
        var current = error.map { $0 as NSError }
        while let error = current {
            if error.domain == NSURLErrorDomain { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Where a player that was built again continues.
    struct ResumePoint: Equatable {
        let time: CMTime
        let wasPlaying: Bool
    }

    let assetId: String
    private(set) var state: State = .loading
    @ObservationIgnored private let media: (any MediaLoading)?
    /// The build that runs now, if any.
    @ObservationIgnored private(set) var building: Task<Void, Never>?
    @ObservationIgnored private(set) var resumePoint: ResumePoint?
    /// Bumped by every teardown: a build or a resume that started before it changes nothing.
    @ObservationIgnored private var generation = 0
    /// Watches the player item's status for a failure; a teardown stops it.
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// The status of a player item, now and after each change (`statuses(of:)`; tests give their own).
    @ObservationIgnored private let statuses: (AVPlayerItem) -> AsyncStream<AVPlayerItem.Status>

    init(
        assetId: String, media: (any MediaLoading)?,
        statuses: @escaping (AVPlayerItem) -> AsyncStream<AVPlayerItem.Status> = VideoModel.statuses(of:)
    ) {
        self.assetId = assetId
        self.media = media
        self.statuses = statuses
    }

    isolated deinit {
        watching?.cancel()
        building?.cancel()
    }

    /// The URL the player streams now, or nil.
    var streamURL: URL? {
        guard case .ready(let player) = state else { return nil }
        return (player.currentItem?.asset as? AVURLAsset)?.url
    }

    /// Builds the player, then follows the network until the task is cancelled.
    func run() async {
        // Listen before the first build, so a change during it is not missed.
        let changes = media?.network?.changes()
        await load()
        guard let changes else { return }
        for await _ in changes {
            networkChanged()
        }
    }

    /// Builds the first player and waits for it.
    func load() async {
        guard case .loading = state, building == nil else { return }
        let task = startBuild()
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The network changed: stop now, then build again on the address the selector picks now. A missing video, or one
    /// that cannot play, is not built again.
    func networkChanged() {
        if state == .missing || state == .unplayable { return }
        tearDown()
        startBuild()
    }

    /// Stops the player and removes its item, so AVFoundation sends no more requests. A running build is dropped.
    func tearDown() {
        generation += 1
        building?.cancel()
        building = nil
        watching?.cancel()
        watching = nil
        if case .ready(let player) = state {
            // A player that was built again and has not continued yet keeps the first point.
            if resumePoint == nil {
                resumePoint = ResumePoint(time: player.currentTime(), wasPlaying: player.timeControlStatus != .paused)
            }
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        if state != .missing { state = .loading }
    }

    func pause() {
        if case .ready(let player) = state { player.pause() }
    }

    /// Every player made here: no external playback.
    static func makePlayer(_ item: AVPlayerItem) -> AVPlayer {
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        return player
    }

    @discardableResult
    private func startBuild() -> Task<Void, Never> {
        let generation = generation
        let task = Task { [weak self] in
            guard let self else { return }
            await build(generation: generation)
        }
        building = task
        return task
    }

    private func build(generation: Int) async {
        defer { if generation == self.generation { building = nil } }
        guard let media else {
            state = .offline
            return
        }
        do {
            let item = try await media.playerItem(id: assetId)
            guard generation == self.generation, !Task.isCancelled else { return }
            // Sound plays with the silent switch on, as in Photos.
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            let player = Self.makePlayer(item)
            state = .ready(player)
            watch(item, of: player, generation: generation)
            if let point = resumePoint { await resume(player, at: point, generation: generation) }
        } catch {
            if MediaImageModel.isKeyRefusal(error) {
                guard generation == self.generation, !Task.isCancelled else { return }
                state = .keyRefused
                return
            }
            guard let failure = await MediaFailure.classify(error, id: assetId, media: media),
                generation == self.generation, !Task.isCancelled
            else { return }
            state = failure == .missing ? .missing : .offline
        }
    }

    /// The item's status now and after each change. A change that comes while the reader is busy is kept (the newest
    /// one), never dropped. The observation ends with the reader.
    nonisolated static func statuses(of item: AVPlayerItem) -> AsyncStream<AVPlayerItem.Status> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            // The item's own value: the change's `newValue` is nil for this Objective-C enum.
            let observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
                continuation.yield(item.status)
            }
            let token = ObservationToken(observation)
            continuation.onTermination = { _ in token.invalidate() }
        }
    }

    /// Follows the item's status: when it fails, the player stops and drops its item (no more requests), and the page
    /// shows why. A network error is offline (the next network change builds the player again); otherwise Immich says
    /// whether the asset is still there: missing, else the video cannot play.
    /// The task holds the model, the player and the item weakly: it never keeps a player alive.
    private func watch(_ item: AVPlayerItem, of player: AVPlayer, generation: Int) {
        watching?.cancel()
        let statuses = statuses(item)
        watching = Task { [weak self, weak item, weak player] in
            for await status in statuses where status == .failed {
                guard let self, let item, let player else { return }
                await failed(item, of: player, generation: generation)
                return
            }
        }
    }

    private func failed(_ item: AVPlayerItem, of player: AVPlayer, generation: Int) async {
        guard generation == self.generation, player.currentItem === item else { return }
        // The next player (after a network change) goes on from here, paused. A rebuilt player that never played
        // keeps the point where the first one stopped.
        if resumePoint == nil { resumePoint = ResumePoint(time: player.currentTime(), wasPlaying: false) }
        player.pause()
        player.replaceCurrentItem(with: nil)
        if Self.isNetworkError(item.error) {
            state = .offline
            return
        }
        guard let media else { return }
        let failure: MediaFailure
        do {
            failure = try await media.exists(id: assetId) ? .processing : .missing
        } catch {
            failure = .offline
        }
        guard generation == self.generation, !Task.isCancelled else { return }
        switch failure {
        case .missing: state = .missing
        case .offline: state = .offline
        case .processing: state = .unplayable
        }
    }

    /// Seeks a rebuilt player to where the old one stopped once it can, and plays on if it played.
    private func resume(_ player: AVPlayer, at point: ResumePoint, generation: Int) async {
        guard let item = player.currentItem else { return }
        for await status in statuses(item) {
            if status == .readyToPlay { break }
            if status == .failed { return }
        }
        guard generation == self.generation, player.currentItem === item else { return }
        _ = await player.seek(to: point.time, toleranceBefore: .zero, toleranceAfter: .zero)
        guard generation == self.generation, player.currentItem === item else { return }
        resumePoint = nil
        if point.wasPlaying { player.play() }
    }
}

/// Holds a key-value observation until the stream that uses it ends.
private final class ObservationToken: @unchecked Sendable {
    private let observation: NSKeyValueObservation

    init(_ observation: NSKeyValueObservation) {
        self.observation = observation
    }

    func invalidate() {
        observation.invalidate()
    }
}

/// The video players that are open. The app stops them all when the journal locks.
@MainActor
final class VideoPlayback {
    private struct Entry {
        weak var model: VideoModel?
    }

    private var entries: [Entry] = []

    nonisolated init() {}

    var count: Int { entries.count { $0.model != nil } }

    func add(_ model: VideoModel) {
        entries.removeAll { $0.model == nil }
        entries.append(Entry(model: model))
    }

    func stopAll() {
        entries.forEach { $0.model?.tearDown() }
        entries.removeAll { $0.model == nil }
    }
}

extension EnvironmentValues {
    /// The app's open video players, so a lock stops them.
    @Entry var videoPlayback: VideoPlayback? = nil
}

private struct VideoPage: View {
    let assetId: String
    let isCurrent: Bool
    @Environment(\.mediaLoader) private var media
    @Environment(\.videoPlayback) private var playback
    @State private var model: VideoModel?

    var body: some View {
        ZStack {
            switch model.flatMap({ $0.assetId == assetId ? $0.state : nil }) ?? .loading {
            case .loading:
                ZStack {
                    MediaImageView(
                        ref: MediaRef(link: .immich(assetId: assetId), type: .video), size: .preview, contentMode: .fit)
                    ProgressView()
                }
            case .ready(let player):
                VideoPlayer(player: player)
            case .missing:
                MediaPlaceholder(systemImage: "video.badge.exclamationmark", text: MediaImageModel.missingText)
            case .unplayable:
                MediaPlaceholder(systemImage: "video.slash", text: VideoModel.unplayableText)
            case .keyRefused:
                ZStack {
                    MediaImageView(
                        ref: MediaRef(link: .immich(assetId: assetId), type: .video), size: .preview, contentMode: .fit)
                    Label(
                        "\(MediaImageModel.keyRefusedText). \(MediaImageModel.keyRefusedHint)", systemImage: "key.slash"
                    )
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .glassEffect()
                }
            case .offline:
                ZStack {
                    MediaImageView(
                        ref: MediaRef(link: .immich(assetId: assetId), type: .video), size: .preview, contentMode: .fit)
                    Label("Immich is offline", systemImage: "icloud.slash")
                        .font(.footnote)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .glassEffect()
                }
            }
        }
        .task(id: VideoKey(assetId: assetId, media: media.map { ObjectIdentifier($0) })) {
            let model = VideoModel(assetId: assetId, media: media)
            playback?.add(model)
            self.model = model
            await model.run()
        }
        .onChange(of: isCurrent) { _, current in
            if !current { model?.pause() }
        }
        .onDisappear { model?.tearDown() }
    }

    /// The media layer itself, not only whether there is one: a new Immich key makes a new one.
    private struct VideoKey: Equatable {
        let assetId: String
        let media: ObjectIdentifier?
    }
}

// MARK: Zoom

/// The zoom and pan of a picture, kept inside the picture's frame.
struct ZoomState: Equatable {
    static let maxScale: CGFloat = 4
    static let doubleTapScale: CGFloat = 2.5

    private(set) var scale: CGFloat = 1
    private(set) var offset: CGSize = .zero
    private var baseScale: CGFloat = 1
    private var baseOffset: CGSize = .zero

    var isZoomed: Bool { scale > 1.01 }

    mutating func magnify(by factor: CGFloat, in size: CGSize) {
        scale = min(max(baseScale * factor, 1), Self.maxScale)
        offset = clamped(baseOffset, in: size)
    }

    mutating func pan(by translation: CGSize, in size: CGSize) {
        guard isZoomed else { return }
        offset = clamped(
            CGSize(width: baseOffset.width + translation.width, height: baseOffset.height + translation.height), in: size)
    }

    /// The gesture ended: the next one starts from here. Back at 1x the picture centres again.
    mutating func settle() {
        if !isZoomed {
            scale = 1
            offset = .zero
        }
        baseScale = scale
        baseOffset = offset
    }

    mutating func toggle() {
        scale = isZoomed ? 1 : Self.doubleTapScale
        offset = .zero
        settle()
    }

    /// The picture's edges never move inside the frame.
    private func clamped(_ offset: CGSize, in size: CGSize) -> CGSize {
        let limitX = max(0, (size.width * scale - size.width) / 2)
        let limitY = max(0, (size.height * scale - size.height) / 2)
        return CGSize(
            width: min(max(offset.width, -limitX), limitX), height: min(max(offset.height, -limitY), limitY))
    }
}

/// Pinch to zoom up to 4x, drag to move while zoomed, double tap to zoom in or out. At 1x a horizontal swipe still
/// goes to the next page.
struct ZoomableView<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var zoom = ZoomState()

    var body: some View {
        GeometryReader { proxy in
            content
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(zoom.scale)
                .offset(zoom.offset)
                .contentShape(.rect)
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { value in zoom.magnify(by: value.magnification, in: proxy.size) }
                        .onEnded { _ in withAnimation(.spring(duration: 0.25)) { zoom.settle() } }
                )
                // Only while zoomed: the drag then takes the touch from the page swipe.
                .gesture(
                    DragGesture()
                        .onChanged { value in zoom.pan(by: value.translation, in: proxy.size) }
                        .onEnded { _ in zoom.settle() },
                    including: zoom.isZoomed ? .all : .subviews
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(duration: 0.3)) { zoom.toggle() }
                }
                .accessibilityZoomAction { action in
                    withAnimation {
                        switch action.direction {
                        case .zoomIn: zoom.magnify(by: 1.5, in: proxy.size)
                        case .zoomOut: zoom.magnify(by: 1 / 1.5, in: proxy.size)
                        @unknown default: break
                        }
                        zoom.settle()
                    }
                }
        }
        .clipped()
    }
}

#Preview("Viewer") {
    MediaViewer(media: [
        MediaRef(link: .immich(assetId: "8d3c5e2a-0d6f-4c39-9b5c-1f0f6a2a9e11"), type: .photo, caption: "A caption"),
        MediaRef(link: .immich(assetId: "not-a-uuid"), type: .video),
    ])
}
