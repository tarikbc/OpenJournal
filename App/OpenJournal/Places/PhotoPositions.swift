import Foundation
import Observation
import OpenJournalCore
import SwiftUI

/// The Immich reads that photo positions need. The media layer's `ImmichEndpoint` (`ImmichMedia.endpoint`: the address
/// from the selector with the failover, on the session without a URL cache) is the real one; tests use fakes.
protocol PhotoPositionReading: Sendable {
    /// The assets taken on the window's local day, with their EXIF.
    func assets(on window: DayWindow) async throws -> [ImmichAsset]
    /// One asset by id, with its EXIF; nil when Immich does not have it.
    func asset(id: String) async throws -> ImmichAsset?
}

extension FailoverEndpoint: PhotoPositionReading where Client == ImmichClient {}

/// Where the journal's Immich photos were taken, for the map's entries with no place (`JournalMap.assetsToRead`):
/// one point per Immich asset id, from the asset's EXIF in Immich.
///
/// A load reads one batch per journal day, at most `maxConcurrentReads` batches at a time. A batch with at least
/// `minimumIdsForDaySearch` ids runs Immich's day search and reads the ids it did not answer one by one; a smaller
/// batch reads its ids one by one (a day search brings every photo of the day with its EXIF). Found points wait in a
/// buffer and go into `positions` every `publishEvery` finished entries and at the end, so the map does not redraw
/// for each photo. An id counts as checked (never read again by this store) only once its batch is published: a load
/// that is cancelled publishes the batches it finished and leaves the rest for the next load.
///
/// Points live in memory only, while the journal is open: never on disk, in logs or in UserDefaults. The app makes
/// this store at unlock; the lock calls `clear()` and drops it. `clear()` is final: a page that still holds the store
/// after the lock reads nothing more with it. Nothing here logs asset ids or points, and it only reads from Immich.
@MainActor @Observable
final class PhotoPositions {
    enum State: Equatable {
        /// Nothing read yet, a load was cancelled before its end, or `clear()` ran.
        case idle
        /// `done` of `total` entries read (the entries with photos to read).
        case loading(done: Int, total: Int)
        case finished
        /// No Immich, or Immich failed (offline, a refused key, a bad answer): the map shows entry places only.
        case unavailable
    }

    /// The most batches (journal days) read at the same time.
    static let maxConcurrentReads = 4
    /// Found points go into `positions` after this many finished entries (and at the end of a load).
    static let publishEvery = 20
    /// A day with fewer ids to read reads them one by one instead of running the day search.
    nonisolated static let minimumIdsForDaySearch = 3

    private(set) var state: State = .idle {
        didSet {
            let reading = if case .loading = state { true } else { false }
            if reading != isReading { isReading = reading }
        }
    }
    /// A load is reading (`state` is `.loading`). It changes only when a read starts or ends, so a view that reads it
    /// is not drawn again for each step of the progress.
    private(set) var isReading = false
    /// The point of each Immich asset id that has one.
    private(set) var positions: [String: GeoPoint] = [:]

    @ObservationIgnored private let source: (any PhotoPositionReading)?
    @ObservationIgnored private let maxConcurrentReads: Int
    /// Ids read and published, with or without a point.
    @ObservationIgnored private var checked: Set<String> = []
    /// Read, not yet published.
    @ObservationIgnored private var buffer = Buffer()
    /// The loads that run or wait; `clear()` cancels them.
    @ObservationIgnored private var loads: [Int: Task<Void, Never>] = [:]
    /// The newest load: the next one waits for it.
    @ObservationIgnored private var lastLoad: Task<Void, Never>?
    @ObservationIgnored private var nextLoadID = 0
    /// Advanced by `clear()`: a load or a batch of an older generation stores nothing.
    @ObservationIgnored private var generation = 0
    /// Set by `clear()`: the store never reads again.
    @ObservationIgnored private var isCleared = false

    /// `source` nil (no Immich address or key): every load ends `.unavailable`.
    init(source: (any PhotoPositionReading)?, maxConcurrentReads: Int = PhotoPositions.maxConcurrentReads) {
        self.source = source
        self.maxConcurrentReads = max(1, maxConcurrentReads)
    }

    /// Reads the points of the Immich photos of `entries` that this store has not checked yet. One load runs at a
    /// time: a call during a load waits for it, then reads what is still unchecked. Cancelling the caller ends the load
    /// quietly (`.idle`) and keeps what it finished. After `clear()`, it reads nothing and returns.
    func load(_ entries: [Entry]) async {
        guard !isCleared else { return }
        guard source != nil else {
            state = .unavailable
            return
        }
        let previous = lastLoad
        let generation = self.generation
        let id = nextLoadID
        nextLoadID += 1
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.loads[id] = nil }
            guard self.generation == generation, !Task.isCancelled else { return }
            await self.readBatches(of: entries, generation: generation)
        }
        loads[id] = task
        lastLoad = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The journal locked (or Immich's key changed): stops the load, and empties the points, the checked ids and the
    /// buffer. A read that ends after this stores nothing, and no read starts after it: the store is done (the app
    /// makes a new one at the next unlock).
    func clear() {
        isCleared = true
        generation += 1
        loads.values.forEach { $0.cancel() }
        loads = [:]
        positions = [:]
        checked = []
        buffer = Buffer()
        state = .idle
    }

    // MARK: Reading

    /// One journal day's ids to read, and the number of entries they come from.
    private struct Batch: Sendable {
        let day: String
        let ids: [String]
        let entries: Int
    }

    private enum Outcome: Sendable {
        /// Every id of the batch was read; `found` holds those with a point.
        case read(Batch, found: [String: GeoPoint])
        case failed
        case cancelled
    }

    private struct Buffer {
        var found: [String: GeoPoint] = [:]
        var read: Set<String> = []
    }

    /// Reads the unchecked photos of `entries`, one batch per journal day, and publishes them (see the type's notes).
    private func readBatches(of entries: [Entry], generation: Int) async {
        guard let source else { return }
        let batches = batches(for: entries)
        let total = batches.reduce(0) { $0 + $1.entries }
        guard total > 0 else {
            // After a failed read, the photos that failed are still not read: the Immich line stays.
            if state != .unavailable { state = .finished }
            return
        }
        state = .loading(done: 0, total: total)
        var waiting = batches[...]
        var done = 0
        var unpublished = 0
        var failed = false
        await withTaskGroup(of: Outcome.self) { group in
            for batch in waiting.prefix(maxConcurrentReads) {
                group.addTask { await Self.read(batch, from: source) }
            }
            waiting = waiting.dropFirst(maxConcurrentReads)
            for await outcome in group {
                guard self.generation == generation else { continue }
                switch outcome {
                case .read(let batch, let found):
                    buffer.found.merge(found) { _, new in new }
                    buffer.read.formUnion(batch.ids)
                    done += batch.entries
                    unpublished += batch.entries
                    if unpublished >= Self.publishEvery {
                        publish()
                        unpublished = 0
                    }
                    state = .loading(done: done, total: total)
                case .failed:
                    failed = true
                case .cancelled:
                    break
                }
                // After an error or a cancel, no new batch starts.
                guard !failed, !Task.isCancelled, let next = waiting.popFirst() else { continue }
                group.addTask { await Self.read(next, from: source) }
            }
        }
        guard self.generation == generation else { return }
        publish()
        state = failed ? .unavailable : done == total ? .finished : .idle
    }

    /// The batches for `entries`: per journal day, the Immich ids of the map's entries with no place
    /// (`JournalMap.assetsToRead`) that are asset ids and not checked yet, in entry and media order.
    private func batches(for entries: [Entry]) -> [Batch] {
        var days: [String] = []
        var ids: [String: [String]] = [:]
        var seen: [String: Set<String>] = [:]
        var counts: [String: Int] = [:]
        for entry in entries {
            let wanted = (JournalMap.assetsToRead(in: [entry])[entry.day] ?? [])
                .filter { ImmichMedia.isAssetId($0) && !checked.contains($0) }
            guard !wanted.isEmpty else { continue }
            if ids[entry.day] == nil { days.append(entry.day) }
            for id in wanted where seen[entry.day, default: []].insert(id).inserted {
                ids[entry.day, default: []].append(id)
            }
            counts[entry.day, default: 0] += 1
        }
        return days.map { Batch(day: $0, ids: ids[$0] ?? [], entries: counts[$0] ?? 0) }
    }

    /// Reads one batch. Reads inside a batch run one after the other, so a batch is one read in flight. Any error ends
    /// the batch with nothing read.
    private nonisolated static func read(_ batch: Batch, from source: any PhotoPositionReading) async -> Outcome {
        do {
            var answered: [String: ImmichAsset] = [:]
            if batch.ids.count >= minimumIdsForDaySearch, let window = try? DayWindow(day: batch.day) {
                let wanted = Set(batch.ids)
                for asset in try await source.assets(on: window) where wanted.contains(asset.id) {
                    answered[asset.id] = asset
                }
            }
            var found: [String: GeoPoint] = [:]
            for id in batch.ids {
                let asset: ImmichAsset?
                if let known = answered[id] {
                    asset = known
                } else {
                    try Task.checkCancellation()
                    asset = try await source.asset(id: id)
                }
                // Missing, in Immich's trash, or no GPS: checked, with no point.
                if let asset, !asset.isTrashed,
                    let point = GeoPoint(latitude: asset.latitude, longitude: asset.longitude)
                {
                    found[id] = point
                }
            }
            return .read(batch, found: found)
        } catch {
            return Task.isCancelled || error is CancellationError ? .cancelled : .failed
        }
    }

    /// Moves the buffer into `positions` and its ids into the checked set.
    private func publish() {
        if !buffer.found.isEmpty { positions.merge(buffer.found) { _, new in new } }
        checked.formUnion(buffer.read)
        buffer = Buffer()
    }
}

extension EnvironmentValues {
    /// The open journal's photo positions (`AppModel.photoPositions`). Nil while the journal is locked.
    @Entry var photoPositions: PhotoPositions? = nil
}
