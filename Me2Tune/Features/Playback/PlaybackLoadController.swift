import Foundation
import Observation

/// Owns requests and the one successor already submitted to the audio engine.
@MainActor
@Observable
final class PlaybackLoadController {
    private let playerCore: any AudioPlayerCoreProtocol
    private let stateManager: PlaybackStateManager
    private let registry: FailedTrackRegistry
    private let onTrackPrepared: @MainActor (AudioTrack) async -> Void
    private let onTrackLoaded: @MainActor (AudioTrack) -> Void
    private let repeatModeProvider: @MainActor () -> RepeatMode
    private let onPause: @MainActor () -> Void
    private let onTrackRequested: @MainActor (AudioTrack, Bool) -> Void
    let order: PlaybackOrderState

    private(set) var generation = UUID()
    private(set) var submitted: PlaybackOrderState.Selection?
    private(set) var preparingID: UUID?
    private(set) var hasLoadedTrack = false
    private(set) var hasEnded = false
    var hasPendingStart: Bool { pendingStart != nil }
    private var pendingStart: PlaybackOrderState.Selection?
    @ObservationIgnored private var preload: (id: UUID, task: Task<Void, Never>)?
    private var waitingForSuccessor = false
    private var decodedCurrent = false
    private var loadingAutomatic = true
    private(set) var wantsPlayback = false

    init(
        playerCore: any AudioPlayerCoreProtocol,
        stateManager: PlaybackStateManager,
        registry: FailedTrackRegistry,
        onTrackPrepared: @escaping @MainActor (AudioTrack) async -> Void,
        onTrackLoaded: @escaping @MainActor (AudioTrack) -> Void,
        repeatModeProvider: @escaping @MainActor () -> RepeatMode,
        onPause: @escaping @MainActor () -> Void,
        onTrackRequested: @escaping @MainActor (AudioTrack, Bool) -> Void,
        order: PlaybackOrderState = PlaybackOrderState()
    ) {
        self.playerCore = playerCore
        self.stateManager = stateManager
        self.registry = registry
        self.onTrackPrepared = onTrackPrepared
        self.onTrackLoaded = onTrackLoaded
        self.repeatModeProvider = repeatModeProvider
        self.onPause = onPause
        self.onTrackRequested = onTrackRequested
        self.order = order
    }

    func synchronizeOrder() {
        let ids = stateManager.currentTracks.map(\.id)
        if order.ids.isEmpty {
            order.reset(ids: ids, currentID: stateManager.currentTrackID, shuffling: order.isShuffling)
        } else {
            order.reconcile(ids: ids)
        }
    }

    func start(_ selection: PlaybackOrderState.Selection, automatic: Bool = false,
               autoplay: Bool = true, resumeTime: TimeInterval? = nil) {
        invalidate()
        wantsPlayback = autoplay
        loadingAutomatic = automatic
        order.request(selection)
        pendingStart = selection
        onTrackRequestedIfPresent(selection.id, resuming: resumeTime != nil)
        playerCore.prepareForTrackSwitch()
        let request = generation
        let source = stateManager.playingSource
        Task { @MainActor [weak self] in
            guard let self else { return }
            var target = selection
            var attempted: Set<UUID> = []
            while self.generation == request, self.stateManager.playingSource == source,
                  let track = self.stateManager.currentTracks.first(where: { $0.id == target.id }),
                  attempted.insert(target.id).inserted {
                self.order.request(target)
                self.pendingStart = target
                self.preparingID = track.id
                let success: Bool
                if self.registry.isMarked(track.id) { success = false }
                else { success = await self.prepare(track, startingAt: resumeTime ?? 0) }
                guard self.generation == request, self.stateManager.playingSource == source else { return }
                self.preparingID = nil
                self.synchronizeOrder()
                guard self.order.ids.contains(track.id) else { return }
                if success {
                    self.hasLoadedTrack = true
                    self.onTrackLoaded(track)
                    if self.wantsPlayback { self.playerCore.play() }
                    return
                }
                self.pendingStart = nil
                if resumeTime != nil {
                    self.order.cancelRequest()
                    self.onPause()
                    return
                }
                self.registry.mark(track.id)
                if automatic && self.repeatModeProvider() == .one { break }
                guard let next = self.order.next(repeatMode: self.repeatModeProvider(), automatic: false,
                                                 failed: self.registry.snapshot().union(attempted)) else { break }
                target = next
                self.onTrackRequestedIfPresent(target.id)
            }
            guard self.generation == request else { return }
            self.order.cancelRequest()
            self.pendingStart = nil
            self.hasEnded = true
            self.onPause()
        }
    }

    private func prepare(_ track: AudioTrack, startingAt time: TimeInterval) async -> Bool {
        let request = generation
        let source = stateManager.playingSource
        guard await playerCore.loadTrack(track, startingAt: time),
              generation == request, stateManager.playingSource == source else { return false }
        // Explicit loads and paused restores keep their presentation-ready timing.
        await onTrackPrepared(track)
        return generation == request && stateManager.playingSource == source
    }

    private func onTrackRequestedIfPresent(_ id: UUID, resuming: Bool = false) {
        if let track = stateManager.currentTracks.first(where: { $0.id == id }) { onTrackRequested(track, resuming) }
    }

    func restore(_ track: AudioTrack) async -> Bool {
        invalidate()
        let request = generation
        pendingStart = order.select(track.id)
        preparingID = track.id
        let success = await prepare(track, startingAt: 0)
        guard generation == request else { return false }
        preparingID = nil
        hasLoadedTrack = success
        guard success else {
            pendingStart = nil
            if wantsPlayback {
                // Play was pressed while the restored file was still opening.
                loadingAutomatic = false
                handleDecodingFailure(for: track, isCurrent: true)
            }
            return false
        }
        if wantsPlayback { playerCore.play() }
        return true
    }

    func invalidate() {
        generation = UUID()
        submitted = nil
        preparingID = nil
        pendingStart = nil
        cancelPreload()
        waitingForSuccessor = false
        decodedCurrent = false
        hasEnded = false
        hasLoadedTrack = false
        order.cancelRequest()
    }

    func stop() {
        invalidate()
        wantsPlayback = false
        playerCore.prepareForTrackSwitch()
    }

    func setPlaybackIntent(_ playing: Bool) {
        wantsPlayback = playing
    }

    func confirmStarted(_ track: AudioTrack) {
        let wasDecoded = decodedCurrent
        let wasPending = pendingStart != nil
        let selection: PlaybackOrderState.Selection
        if let pendingStart, pendingStart.id == track.id {
            selection = pendingStart
            self.pendingStart = nil
        } else if let submitted, submitted.id == track.id {
            loadingAutomatic = true
            selection = submitted
            self.submitted = nil
        } else { return }
        order.confirm(selection)
        waitingForSuccessor = false
        hasLoadedTrack = true
        hasEnded = false
        decodedCurrent = false
        if wasPending && wasDecoded { enqueueNextTrack() }
    }

    private func cancelPreload() {
        preload?.task.cancel()
        preload = nil
    }

    func enqueueNextTrack(after track: AudioTrack? = nil) {
        decodedCurrent = true
        guard pendingStart == nil, submitted == nil, preload == nil else { return }
        synchronizeOrder()
        // Restored paused tracks may finish decoding before their first audible start.
        if order.currentID == nil, let track {
            order.reset(ids: order.ids, currentID: track.id, shuffling: order.isShuffling)
        }
        refreshPreload()
    }

    func refreshPreload() {
        // A submitted decoder may already be in the engine's active ring buffer.
        guard decodedCurrent, pendingStart == nil, submitted == nil else { return }
        let next = order.next(repeatMode: repeatModeProvider(), automatic: true, failed: registry.snapshot())
        if let next, preload?.id == next.id { return }
        cancelPreload()
        guard let next, let track = stateManager.currentTracks.first(where: { $0.id == next.id }) else {
            if waitingForSuccessor { handleEndOfTrack() }
            return
        }

        preload = (next.id, Task { @MainActor [weak self, playerCore] in
            guard !Task.isCancelled else { return }
            let result = await playerCore.enqueueTrack(track)
            guard let self, !Task.isCancelled else { return }
            self.preload = nil
            switch result {
            case .enqueued(let id), .occupied(let id):
                self.submitted = id == next.id ? next : self.order.select(id)
                // Submission can still fail asynchronously. Wait for activation before clearing this intent.
                if self.waitingForSuccessor && self.wantsPlayback { playerCore.play() }
            case .failed:
                self.registry.mark(track.id)
                self.refreshPreload()
            }
        })
    }

    func handleDecodingFailure(for track: AudioTrack, isCurrent: Bool) {
        synchronizeOrder()
        guard !registry.isMarked(track.id), order.ids.contains(track.id) else { return }
        registry.mark(track.id)
        if isCurrent {
            let automatic = loadingAutomatic
            invalidate()
            if automatic && repeatModeProvider() == .one { onPause(); return }
            order.request(order.select(track.id))
            guard let next = order.next(repeatMode: repeatModeProvider(), automatic: false,
                                        failed: registry.snapshot()) else { onPause(); return }
            start(next, automatic: automatic, autoplay: wantsPlayback)
        } else {
            submitted = nil
            refreshPreload()
        }
    }

    func handleEndOfTrack() {
        guard !hasEnded, decodedCurrent else { return }
        if preload != nil { waitingForSuccessor = true; return }
        // A successor owns the transition; a late end notification must not advance it twice.
        guard submitted == nil else { return }
        synchronizeOrder()
        if let next = order.next(repeatMode: repeatModeProvider(), automatic: true, failed: registry.snapshot()) {
            start(next, automatic: true, autoplay: wantsPlayback)
        } else {
            waitingForSuccessor = false
            hasEnded = true
            hasLoadedTrack = false
            decodedCurrent = false
            onPause()
        }
    }

    func retryIfFailed(_ track: AudioTrack) { registry.clear(track.id) }
}
