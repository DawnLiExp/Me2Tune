//
//  PlaybackCoordinator.swift
//  Me2Tune
//
//  Coordinates playback flow, state transitions, and audio core delegate events.
//

import AppKit
import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class PlaybackCoordinator {
    @MainActor
    private final class VolumeProviderBox {
        var provider: @MainActor () -> Double = { 0.7 }
    }

    private(set) var isPlaying = false
    private(set) var isSavingTags = false
    private(set) var isPlaybackBlockedForTagSave = false
    @ObservationIgnored private var tagSaveRestartID: UUID?
    @ObservationIgnored private var pendingFileOpen: UUID?

    var hasPlaybackSession: Bool {
        isPlaying || loadController.hasLoadedTrack || loadController.hasPendingStart || loadController.submitted != nil
    }

    func tagSaveStopsPlayback(for url: URL) -> Bool {
        guard hasPlaybackSession else { return false }
        let target = url.resolvingSymlinksInPath()
        let ids = [playbackStateManager.currentTrackID, playbackOrder.requested?.id].compactMap { $0 }
        return playbackStateManager.currentTracks.contains {
            ids.contains($0.id) && $0.url.resolvingSymlinksInPath() == target
        }
    }

    @discardableResult
    func beginTagSave(for url: URL) -> Bool {
        guard !isSavingTags else { return false }
        isSavingTags = true
        isPlaybackBlockedForTagSave = tagSaveStopsPlayback(for: url)
        // Copy-and-replace never mutates an open decoder's file. Unrelated playback,
        // including a preloaded successor, can continue using its original file handle.
        guard isPlaybackBlockedForTagSave else { return true }
        tagSaveRestartID = playbackStateManager.currentTrackID
        stopLoading()
        isPlaying = false
        playbackProgressState.currentTime = 0
        timeSampler.updatePlaybackState(isPlaying: false)
        resetOrder()
        updateNowPlayingInfo()
        return true
    }

    func endTagSave() {
        isSavingTags = false
        isPlaybackBlockedForTagSave = false
    }

    func applyTrackMetadata(_ track: AudioTrack, artworkURL: URL) async {
        playbackStateManager.refreshTrackMetadata(track)
        guard playbackStateManager.currentTrackID == track.id else { return }
        let request = loadController.generation
        let artwork = await artworkProvider.artwork(for: artworkURL)
        guard loadController.generation == request, playbackStateManager.currentTrackID == track.id,
              playbackStateManager.currentTrack?.metadataRevision == track.metadataRevision else { return }
        publishArtwork(artwork, for: track)
        updateNowPlayingInfo()
    }

    private(set) var currentArtwork: NSImage?
    private(set) var duration: TimeInterval = 0

    var repeatMode: RepeatMode = .off {
        didSet {
            playerCore.repeatMode = repeatMode
            if !isPlaybackBlockedForTagSave { loadController.refreshPreload() }
        }
    }

    let playbackOrder: PlaybackOrderState
    @ObservationIgnored private let defaults: UserDefaults
    var isShuffling: Bool { playbackOrder.isShuffling }

    func toggleShuffle() {
        guard !isPlaybackBlockedForTagSave else { return }
        loadController.synchronizeOrder()
        playbackOrder.setShuffling(!isShuffling)
        defaults.set(isShuffling, forKey: "shuffleEnabled")
        loadController.refreshPreload()
    }

    private(set) var volume = 0.7
    @ObservationIgnored private var volumeBeforeMute = 0.7

    func setVolume(_ value: Double, immediately: Bool = false) {
        if volume > 0, value == 0 { volumeBeforeMute = volume }
        volume = value
        playerCore.setVolume(value, immediately: immediately)
    }

    func toggleMute() {
        setVolume(volume == 0 ? max(volumeBeforeMute, 0.1) : 0, immediately: true)
    }

    let playbackProgressState = PlaybackProgressState()
    let playlistManager: PlaylistManager
    private let collectionManager: CollectionManager
    let playbackStateManager: PlaybackStateManager

    /// 同步探测是否存在已保存的会话快照（转发 sessionStore）
    var hasSessionSnapshot: Bool {
        playbackStateManager.hasSessionSnapshot
    }

    var canGoPrevious: Bool {
        !isPlaybackBlockedForTagSave && playbackOrder.previous(repeatMode: repeatMode, failed: failedTrackRegistry.snapshot()) != nil
    }

    var canGoNext: Bool {
        !isPlaybackBlockedForTagSave && playbackOrder.next(repeatMode: repeatMode, automatic: false,
                           failed: failedTrackRegistry.snapshot()) != nil
    }

    @ObservationIgnored private let playerCore: any AudioPlayerCoreProtocol
    @ObservationIgnored private let failedTrackRegistry: FailedTrackRegistry
    @ObservationIgnored private let persistenceController: PlaybackPersistenceController
    @ObservationIgnored private let effectsController: any PlaybackEffects
    @ObservationIgnored private let artworkProvider: any PlaybackArtworkProviding
    @ObservationIgnored private let statisticsTracker: PlaybackStatisticsTracker
    @ObservationIgnored private var activationArtworkTask: Task<Void, Never>?
    @ObservationIgnored private var presentedArtworkRevision: UUID?
    @ObservationIgnored private lazy var loadController: PlaybackLoadController = PlaybackLoadController(
        playerCore: playerCore, stateManager: playbackStateManager, registry: failedTrackRegistry,
        onTrackPrepared: { [weak self] track in await self?.preparePresentation(for: track) },
        onTrackLoaded: { [weak self] track in self?.commitCurrentTrack(track) },
        repeatModeProvider: { [weak self] in self?.repeatMode ?? .off },
        onPause: { [weak self] in self?.pausePlayback() },
        onTrackRequested: { [weak self] track, resuming in
            self?.activationArtworkTask?.cancel()
            self?.statisticsTracker.prepareForRequestedTrack(track.id, resuming: resuming)
        },
        order: playbackOrder
    )
    @ObservationIgnored private var timeSampler: PlaybackTimeSampler!

    @ObservationIgnored private var windowStateMonitor: WindowStateMonitor?
    @ObservationIgnored private lazy var progressTimeProvider: () -> TimeInterval = { [weak self] in
        self?.playerCore.getCurrentPlaybackTime() ?? 0
    }

    private let logger = Logger.coordinator

    init(
        collectionManager: CollectionManager,
        playlistManager: PlaylistManager,
        statisticsManager: any StatisticsManagerProtocol,
        playerCore: (any AudioPlayerCoreProtocol)? = nil,
        defaults: UserDefaults = .standard,
        playbackOrder: PlaybackOrderState = PlaybackOrderState(),
        effects: any PlaybackEffects = PlaybackEffectsController(),
        artworkProvider: any PlaybackArtworkProviding = ArtworkCacheService.shared
    ) {
        self.playbackOrder = playbackOrder
        self.defaults = defaults
        self.collectionManager = collectionManager
        self.playlistManager = playlistManager
        self.playbackStateManager = PlaybackStateManager(
            playlistManager: self.playlistManager,
            collectionManager: collectionManager,
            sessionStore: PlaybackSessionStore(defaults: defaults)
        )

        let playerCore = playerCore ?? AudioPlayerCore()
        self.playerCore = playerCore
        self.failedTrackRegistry = FailedTrackRegistry()
        self.effectsController = effects
        self.artworkProvider = artworkProvider
        self.statisticsTracker = PlaybackStatisticsTracker(statisticsManager: statisticsManager)

        let playbackStateManager = self.playbackStateManager
        let volumeProviderBox = VolumeProviderBox()
        self.persistenceController = PlaybackPersistenceController(
            saveHandler: { [weak playbackStateManager, volumeProviderBox] in
                playbackStateManager?.saveState(volume: volumeProviderBox.provider())
            }
        )
        volumeProviderBox.provider = { [weak self] in
            self?.volume ?? 0.7
        }
        self.playbackOrder.setShuffling(defaults.bool(forKey: "shuffleEnabled"))
        playerCore.delegate = self
        self.timeSampler = PlaybackTimeSampler(
            timeProvider: { [weak self] in
                self?.playerCore.getCurrentPlaybackTime() ?? 0
            },
            uiHandler: { [weak self] time in
                guard let self else { return }
                self.playbackProgressState.currentTime = time
            },
            statisticsHandler: { [weak self] time in
                guard let self else { return }
                self.statisticsTracker.evaluate(currentTime: time, duration: self.duration)
            }
        )
        logger.debug("PlaybackCoordinator initialized")
    }

    deinit {
        activationArtworkTask?.cancel()
        persistenceController.cancelAllFromDeinit()
    }

    func play() {
        pendingFileOpen = nil
        resumePlayback()
    }

    private func resumePlayback() {
        guard !isPlaybackBlockedForTagSave else { return }
        if let id = tagSaveRestartID {
            tagSaveRestartID = nil
            if let track = playbackStateManager.currentTracks.first(where: { $0.id == id }) {
                resetOrder()
                loadController.retryIfFailed(track)
                loadController.start(playbackOrder.select(id))
                return
            }
        }
        loadController.setPlaybackIntent(true)
        // A paused decoder can activate before the explicit load finishes preparing its artwork.
        guard loadController.preparingID == nil else { return }
        if loadController.hasLoadedTrack, !loadController.hasEnded {
            playerCore.play()
            return
        }
        // A second play action only updates intent while the selected track is loading.
        guard !loadController.hasPendingStart else { return }
        if playbackStateManager.currentTrack == nil {
            guard playlistManager.isLoaded else { return }
            playbackStateManager.switchToPlaylist()
        }
        let ids = playbackStateManager.currentTracks.map(\.id)
        let previewID = loadController.hasEnded ? nil : playbackStateManager.currentTrack?.id
        // Keep the preview outside the shuffled remainder so a failed load cannot skip other tracks.
        playbackOrder.reset(ids: ids, currentID: previewID, shuffling: isShuffling)
        let failed = failedTrackRegistry.snapshot()
        let first: PlaybackOrderState.Selection?
        // Before the first load, play the track already shown in the player.
        if let previewID, !failed.contains(previewID) {
            first = playbackOrder.select(previewID)
        } else {
            first = playbackOrder.first(failed: failed)
        }
        guard let first else { return }
        loadController.start(first)
    }

    func pause() {
        pendingFileOpen = nil
        pausePlayback()
    }

    private func pausePlayback() {
        guard !isPlaybackBlockedForTagSave else { return }
        loadController.setPlaybackIntent(false)
        playerCore.pause()
    }

    var canSeek: Bool {
        !isPlaybackBlockedForTagSave && loadController.hasLoadedTrack
            && !loadController.hasEnded && playerCore.canSeek
    }

    func seek(to time: TimeInterval, trackID: UUID, metadataRevision: UUID) {
        guard canSeek, let track = playbackStateManager.currentTrack,
              track.id == trackID, track.metadataRevision == metadataRevision,
              time.isFinite, time >= 0, duration.isFinite, time < duration else { return }
        seek(to: time)
    }

    func seek(to time: TimeInterval) {
        guard !isPlaybackBlockedForTagSave else { return }
        playerCore.seek(to: time)
    }

    func toggleRepeatMode() {
        switch repeatMode {
        case .off:
            repeatMode = .all
        case .all:
            repeatMode = .one
        case .one:
            repeatMode = .off
        }
        logger.debug("Repeat mode: \(String(describing: self.repeatMode))")
    }

    func next() {
        pendingFileOpen = nil
        guard !isPlaybackBlockedForTagSave else { return }
        tagSaveRestartID = nil
        loadController.synchronizeOrder()
        guard let target = playbackOrder.next(repeatMode: repeatMode, automatic: false,
                                               failed: failedTrackRegistry.snapshot()) else { return }
        loadController.start(target)
    }

    func previous() {
        pendingFileOpen = nil
        guard !isPlaybackBlockedForTagSave else { return }
        tagSaveRestartID = nil
        loadController.synchronizeOrder()
        guard let target = playbackOrder.previous(repeatMode: repeatMode,
                                                   failed: failedTrackRegistry.snapshot()) else { return }
        loadController.start(target)
    }

    private func resetOrder() {
        playbackOrder.reset(ids: playbackStateManager.currentTracks.map(\.id),
                            currentID: playbackStateManager.currentTrackID, shuffling: isShuffling)
    }

    func playPlaylistTrack(at index: Int) {
        pendingFileOpen = nil
        guard !isPlaybackBlockedForTagSave else { return }
        tagSaveRestartID = nil
        guard let track = playlistManager.track(at: index) else { return }

        playbackStateManager.switchToPlaylist(selecting: index)
        persistenceController.scheduleSave()
        loadController.retryIfFailed(track)
        resetOrder()
        loadController.start(playbackOrder.select(track.id))
    }

    func playAlbum(_ album: Album, startAt index: Int = 0) {
        pendingFileOpen = nil
        guard !isPlaybackBlockedForTagSave else { return }
        tagSaveRestartID = nil
        guard !album.tracks.isEmpty else {
            logger.warning("Cannot play empty album: \(album.name)")
            return
        }
        guard album.tracks.indices.contains(index) else { return }

        playbackStateManager.switchToAlbum(album, selecting: index)
        persistenceController.scheduleSave()
        let track = album.tracks[index]
        loadController.retryIfFailed(track)
        resetOrder()
        loadController.start(playbackOrder.select(track.id))
    }

    /// UI and media commands supersede Finder autoplay without cancelling the import.
    func importForPlayback(_ urls: [URL]) async -> (AddTracksResult, Int?) {
        let request = UUID()
        pendingFileOpen = request
        let result = await addTracksToPlaylist(urls: urls)
        guard pendingFileOpen == request else { return (result, nil) }
        pendingFileOpen = nil
        guard result.failure == nil else { return (result, nil) }
        let index = urls.first.flatMap { result.existingTrackIndices[$0] } ?? result.firstNewTrackIndex
        return (result, index)
    }

    @discardableResult
    func addTracksToPlaylist(urls: [URL]) async -> AddTracksResult {
        let result = await playlistManager.addTracks(urls: urls)
        if result.newTracksCount > 0 {
            playbackStateManager.handlePlaylistTracksAdded()
            if playbackStateManager.playingSource == .playlist {
                loadController.synchronizeOrder()
                if !isPlaybackBlockedForTagSave { loadController.refreshPreload() }
            }
        }
        return result
    }

    func removeTrackFromPlaylist(at index: Int) throws(AppError) {
        guard !isPlaybackBlockedForTagSave else { return }
        guard let removedTrack = playlistManager.track(at: index) else { return }
        try playlistManager.removeTrack(at: index)
        guard playbackStateManager.playingSource == .playlist else { return }

        let wasCurrent = playbackStateManager.currentTrackID == removedTrack.id
        failedTrackRegistry.clear(removedTrack.id)
        playbackStateManager.handlePlaylistTrackRemoved(removedTrackID: removedTrack.id)
        if wasCurrent || playlistManager.isEmpty {
            stopAfterRemovingSelection(disableRemoteCommands: playlistManager.isEmpty)
            return
        }

        let removedPending = playbackOrder.requested?.id == removedTrack.id || loadController.submitted?.id == removedTrack.id
        loadController.synchronizeOrder()
        if removedPending {
            if let current = playbackStateManager.currentTrack {
                loadController.start(playbackOrder.select(current.id), autoplay: isPlaying,
                                     resumeTime: playerCore.getCurrentPlaybackTime())
            } else {
                stopLoading()
            }
        } else {
            loadController.refreshPreload()
        }
        persistenceController.scheduleSave()
    }

    func clearPlaylist() throws(AppError) {
        guard playlistManager.isLoaded, !isPlaybackBlockedForTagSave else { return }
        try playlistManager.clearAll()
        playbackStateManager.handlePlaylistCleared()
        failedTrackRegistry.pruneStale(keeping: Set(playbackStateManager.currentTracks.map(\.id)))
        if playbackStateManager.playingSource == .playlist {
            stopAfterRemovingSelection()
        }
    }

    func clearAllAlbums() throws(AppError) {
        try collectionManager.clearAllAlbums()
        guard case .album = playbackStateManager.playingSource else { return }
        playbackStateManager.switchToPlaylist()
        failedTrackRegistry.pruneStale(keeping: Set(playlistManager.tracks.map(\.id)))
        stopAfterRemovingSelection()
    }

    private func stopAfterRemovingSelection(disableRemoteCommands: Bool = true) {
        tagSaveRestartID = nil
        stopLoading()
        resetOrder()
        currentArtwork = nil
        presentedArtworkRevision = nil
        duration = 0
        playbackProgressState.currentTime = 0
        playbackProgressState.seekTarget = nil
        effectsController.updateDockIcon(nil)
        if disableRemoteCommands { effectsController.disableRemoteCommands() }
        effectsController.clearNowPlayingInfo()
        persistenceController.scheduleSave()
    }

    func moveTrackInPlaylist(from source: Int, to destination: Int) throws(AppError) {
        guard !isPlaybackBlockedForTagSave else { return }
        try playlistManager.moveTrack(from: source, to: destination)
        if playbackStateManager.playingSource == .playlist {
            loadController.synchronizeOrder()
            loadController.refreshPreload()
        }
    }

    func injectWindowStateMonitor(_ monitor: WindowStateMonitor) {
        windowStateMonitor = monitor
        handleWindowStateChanged(monitor.visibilityState)
        setupVisibilityObserver(monitor)
    }

    @discardableResult
    func restoreState() async -> Bool {
        guard !isPlaybackBlockedForTagSave else { return false }
        playlistManager.startLoading()
        if let savedVolume = await playbackStateManager.restoreState() {
            setVolume(savedVolume, immediately: true)
        }
        if playbackStateManager.playingSource == .playlist {
            return await loadPlaylist()
        }
        return await restoreCurrentTrack()
    }

    @discardableResult
    func loadPlaylist() async -> Bool {
        let request = loadController.generation
        await playlistManager.ensureLoaded()
        guard playlistManager.isLoaded, loadController.generation == request,
              playbackStateManager.playingSource == .playlist, !isPlaybackBlockedForTagSave else { return false }
        if playbackStateManager.currentTrack == nil {
            playbackStateManager.setCurrentTrack(id: nil)
            if loadController.wantsPlayback { resumePlayback() }
            return false
        }
        return await restoreCurrentTrack()
    }

    private func restoreCurrentTrack() async -> Bool {
        guard let track = playbackStateManager.currentTrack else { return false }
        resetOrder()
        activationArtworkTask?.cancel()
        return await loadController.restore(track)
    }

    func saveState() {
        playbackStateManager.saveState(volume: volume)
    }

    func isTrackFailed(_ id: UUID) -> Bool {
        failedTrackRegistry.isMarked(id)
    }

    func getCurrentPlaybackTime() -> TimeInterval {
        playerCore.getCurrentPlaybackTime()
    }

    private func makePlaybackCommandHandlers() -> PlaybackCommandHandlers {
        PlaybackCommandHandlers(
            play: { [weak self] in
                self?.play()
            },
            pause: { [weak self] in
                self?.pause()
            },
            togglePlayPause: { [weak self] in
                guard let self else { return }
                if self.isPlaying {
                    self.pause()
                } else {
                    self.play()
                }
            },
            next: { [weak self] in
                self?.next()
            },
            previous: { [weak self] in
                self?.previous()
            },
            seek: { [weak self] time in
                self?.seek(to: time)
            },
            canGoNext: { [weak self] in
                self?.canGoNext ?? false
            },
            canGoPrevious: { [weak self] in
                self?.canGoPrevious ?? false
            },
            isPlaying: { [weak self] in
                self?.isPlaying ?? false
            }
        )
    }

    private func setupVisibilityObserver(_ monitor: WindowStateMonitor) {
        withObservationTracking {
            let state = monitor.visibilityState
            handleWindowStateChanged(state)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.setupVisibilityObserver(monitor)
            }
        }
    }

    private func handleWindowStateChanged(_ state: WindowStateMonitor.WindowVisibilityState) {
        timeSampler.updateVisibilityState(state)
        logger.debug("Coordinator visibility: \(state.description)")
    }

    private func stopLoading() {
        activationArtworkTask?.cancel()
        loadController.stop()
    }

    private func commitCurrentTrack(_ track: AudioTrack) {
        if playbackStateManager.currentTrackID != track.id {
            playbackStateManager.setCurrentTrack(id: track.id)
        }
        persistenceController.scheduleSave()
    }

    private func publishArtwork(_ artwork: NSImage?, for track: AudioTrack) {
        currentArtwork = artwork
        presentedArtworkRevision = track.metadataRevision
        effectsController.updateDockIcon(artwork)
    }

    private func preparePresentation(for track: AudioTrack) async {
        let request = loadController.generation
        let artwork = await artworkProvider.artwork(for: track.url)
        guard loadController.generation == request, !isPlaybackBlockedForTagSave,
              let latest = playbackStateManager.currentTracks.first(where: { $0.id == track.id }) else { return }
        if latest.metadataRevision == track.metadataRevision {
            publishArtwork(artwork, for: track)
        }
        duration = latest.duration
        effectsController.ensureRemoteCommandsReady(handlers: makePlaybackCommandHandlers())
        if !loadController.hasPendingStart, playbackStateManager.currentTrackID == track.id {
            updateNowPlayingInfo()
        }
    }

    private func updateActivatedArtwork(for track: AudioTrack) {
        activationArtworkTask?.cancel()
        if presentedArtworkRevision == track.metadataRevision {
            updateNowPlayingInfo()
            return
        }
        guard loadController.preparingID != track.id else { return }
        let request = loadController.generation
        activationArtworkTask = Task { @MainActor [weak self, artworkProvider] in
            let artwork = await artworkProvider.artwork(for: track.url)
            guard !Task.isCancelled, let self, self.loadController.generation == request,
                  self.playbackStateManager.currentTrackID == track.id,
                  self.playbackStateManager.currentTrack?.metadataRevision == track.metadataRevision else { return }
            self.publishArtwork(artwork, for: track)
            self.updateNowPlayingInfo()
        }
    }

    private func updateNowPlayingInfo() {
        guard let track = playbackStateManager.currentTrack else { return }
        effectsController.updateNowPlayingInfo(
            track: track,
            artwork: currentArtwork,
            currentTime: playbackProgressState.currentTime,
            duration: duration,
            isPlaying: isPlaying
        )
    }
}

extension PlaybackCoordinator: AudioPlayerCoreDelegate {
    func playerCoreDidUpdatePlaybackState(_ isPlaying: Bool) {
        guard !isPlaybackBlockedForTagSave || !isPlaying else { return }
        self.isPlaying = isPlaying
        timeSampler.updatePlaybackState(isPlaying: isPlaying)

        effectsController.handlePlaybackStateChanged(
            isPlaying: isPlaying,
            currentTimeProvider: progressTimeProvider
        )
    }

    func playerCoreDidUpdateTime(currentTime: TimeInterval, duration: TimeInterval) {
        guard !isPlaybackBlockedForTagSave else { return }
        playbackProgressState.currentTime = currentTime
        let knownTrackDuration = playbackStateManager.currentTrack?.duration ?? 0
        let resolvedDuration = knownTrackDuration > 0 ? knownTrackDuration : duration
        if resolvedDuration > 0 {
            self.duration = resolvedDuration
        }
    }

    func playerCoreDidEncounterError(_ error: Error) {
        logger.logError(error, context: "PlayerCore")
    }

    func playerCoreNowPlayingChanged(to track: AudioTrack?) {
        guard !isPlaybackBlockedForTagSave else { return }
        guard let reportedTrack = track else {
            logger.debug("Now playing changed to nil")
            return
        }

        // Queued decoders retain the old DTO; use current library metadata on activation.
        guard let track = playbackStateManager.currentTracks.first(where: { $0.id == reportedTrack.id }) else {
            logger.warning("Track not found in current tracks: \(reportedTrack.title)")
            return
        }
        loadController.confirmStarted(track)
        statisticsTracker.didActivateTrack(track.id)
        if playbackStateManager.currentTrackID != track.id {
            commitCurrentTrack(track)
        }
        duration = track.duration
        updateActivatedArtwork(for: track)
    }

    func playerCoreDecodingComplete(for track: AudioTrack) {
        guard !isPlaybackBlockedForTagSave else { return }
        logger.debug("Decoding complete, enqueuing next track")
        loadController.enqueueNextTrack(after: track)
    }

    func playerCoreDidChangeSeekTarget(to time: TimeInterval?) {
        playbackProgressState.seekTarget = time
    }

    func playerCoreDidConfirmSeek(to time: TimeInterval) {
        guard !isPlaybackBlockedForTagSave, time.isFinite, time >= 0 else { return }
        playbackProgressState.confirmSeek(at: time)
        effectsController.handleSeek(to: time)
        statisticsTracker.handleSeek(to: time, duration: duration)
    }

    func playerCoreDecodingFailed(for track: AudioTrack, isCurrent: Bool) {
        guard !isPlaybackBlockedForTagSave else { return }
        loadController.handleDecodingFailure(for: track, isCurrent: isCurrent)
    }

    func playerCoreDidReachEnd() {
        guard !isPlaybackBlockedForTagSave else { return }
        loadController.handleEndOfTrack()
    }
}
