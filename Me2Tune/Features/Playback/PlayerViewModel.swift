//
//  PlayerViewModel.swift
//  Me2Tune
//
//  播放器视图模型 - 薄壳转发到 PlaybackCoordinator
//

import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class PlayerViewModel {

    // MARK: - Restoration Phase

    /// 冷启动恢复阶段：区分"无快照的真实空态"、"有快照正在恢复"和"恢复已结束"
    enum RestorationPhase: Equatable, Sendable {
        /// 无快照，真实空态 — UI 应立即显示 no_track
        case idle
        /// 有快照，恢复进行中 — UI 应保持静默/空白，不渲染 no_track
        case restoring
        /// 恢复已结束（成功或失败）— UI 按实际状态渲染
        case completed
    }

    private(set) var restorationPhase: RestorationPhase

    /// 是否处于恢复阶段（UI 辅助计算属性）
    var isRestoring: Bool {
        restorationPhase == .restoring
    }

    var isPlaylistLoaded: Bool {
        playlistManager.isLoaded && !isRestoring
    }

    private let coordinator: PlaybackCoordinator
    @ObservationIgnored private var pendingFileOpen: UUID?

    // ⚠️ 双向绑定：ScrollView 会将顶部可见 item 的 ID 写回此字段。
    // 移动歌曲后如不清除，SwiftUI 会自动滚回锚点曲目，导致新第 1 首不可见。
    var lastScrollTrackId: UUID?

    @ObservationIgnored
    let playbackProgressState: PlaybackProgressState

    let playlistManager: PlaylistManager
    let playbackStateManager: PlaybackStateManager

    typealias PlayingSource = PlaybackStateManager.PlayingSource
    typealias RepeatMode = Me2Tune.RepeatMode

    var isSavingTags: Bool { coordinator.isSavingTags }
    func tagSaveStopsPlayback(for url: URL) -> Bool { coordinator.tagSaveStopsPlayback(for: url) }
    func beginTagSave(for url: URL) -> Bool { coordinator.beginTagSave(for: url) }
    func endTagSave() { coordinator.endTagSave() }

    var isPlaying: Bool {
        coordinator.isPlaying
    }

    var duration: TimeInterval {
        coordinator.duration
    }

    var currentArtwork: NSImage? {
        coordinator.currentArtwork
    }

    var isShuffling: Bool { coordinator.isShuffling }
    var canStartPlayback: Bool { !coordinator.isPlaybackBlockedForTagSave && (currentTrack != nil || !playlistManager.isEmpty) }

    func toggleShuffle() { coordinator.toggleShuffle() }

    var repeatMode: RepeatMode {
        get { coordinator.repeatMode }
        set { coordinator.repeatMode = newValue }
    }

    var volume: Double {
        get { coordinator.volume }
        set { coordinator.setVolume(newValue) }
    }

    func toggleMute() { coordinator.toggleMute() }

    var currentFormat: AudioFormat {
        currentTrack?.format ?? .unknown
    }

    var currentTrack: AudioTrack? {
        playbackStateManager.currentTrack
    }

    var currentTrackIndex: Int? {
        playbackStateManager.currentTrackIndex
    }

    var currentTracks: [AudioTrack] {
        playbackStateManager.currentTracks
    }

    var playingSource: PlaybackStateManager.PlayingSource {
        playbackStateManager.playingSource
    }

    var canGoPrevious: Bool {
        coordinator.canGoPrevious
    }

    var canGoNext: Bool {
        coordinator.canGoNext
    }

    var isLoadingTracks: Bool {
        playlistManager.isLoading
    }

    var loadingTracksCount: Int {
        playlistManager.loadingCount
    }

    init(
        coordinator: PlaybackCoordinator,
        windowStateMonitor: WindowStateMonitor? = nil
    ) {
        self.coordinator = coordinator
        self.playbackProgressState = coordinator.playbackProgressState
        self.playlistManager = coordinator.playlistManager
        self.playbackStateManager = coordinator.playbackStateManager

        // 同步探测快照：决定初始恢复阶段
        self.restorationPhase = coordinator.hasSessionSnapshot ? .restoring : .idle

        if let monitor = windowStateMonitor {
            injectWindowStateMonitor(monitor)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.coordinator.restoreState()
            self.restorationPhase = .completed
        }
    }

    func injectWindowStateMonitor(_ monitor: WindowStateMonitor) {
        coordinator.injectWindowStateMonitor(monitor)
    }

    func play() {
        pendingFileOpen = nil
        coordinator.play()
    }

    func pause() {
        pendingFileOpen = nil
        coordinator.pause()
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func previous() {
        pendingFileOpen = nil
        coordinator.previous()
    }

    func next() {
        pendingFileOpen = nil
        coordinator.next()
    }

    var canSeek: Bool { coordinator.canSeek }

    func seek(to time: TimeInterval, trackID: UUID, metadataRevision: UUID) {
        coordinator.seek(to: time, trackID: trackID, metadataRevision: metadataRevision)
    }

    func seek(to time: TimeInterval) {
        coordinator.seek(to: time)
    }

    func toggleRepeatMode() {
        coordinator.toggleRepeatMode()
    }

    @discardableResult
    func addTracksToPlaylist(urls: [URL]) async -> AddTracksResult {
        await coordinator.addTracksToPlaylist(urls: urls)
    }

    /// A newer selection supersedes Finder autoplay, while the files still finish importing.
    func openFiles(_ urls: [URL]) async -> AddTracksResult {
        let request = UUID()
        pendingFileOpen = request
        let result = await addTracksToPlaylist(urls: urls)
        guard pendingFileOpen == request else { return result }
        pendingFileOpen = nil
        if result.failure == nil,
           let index = urls.first.flatMap({ result.existingTrackIndices[$0] }) ?? result.firstNewTrackIndex {
            playPlaylistTrack(at: index)
        }
        return result
    }

    func retryPlaylistLoad() async {
        guard playlistManager.loadError != nil else { return }
        await coordinator.loadPlaylist()
    }

    func removeTrackFromPlaylist(at index: Int) throws(AppError) {
        try coordinator.removeTrackFromPlaylist(at: index)
    }

    func clearPlaylist() throws(AppError) {
        try coordinator.clearPlaylist()
    }

    func clearAllAlbums() throws(AppError) {
        try coordinator.clearAllAlbums()
    }

    func moveTrackInPlaylist(from source: Int, to destination: Int) throws(AppError) {
        try coordinator.moveTrackInPlaylist(from: source, to: destination)
    }

    func playPlaylistTrack(at index: Int) {
        pendingFileOpen = nil
        coordinator.playPlaylistTrack(at: index)
        if currentTrack != nil { restorationPhase = .completed }
    }

    func playAlbum(_ album: Album, startAt index: Int = 0) {
        pendingFileOpen = nil
        coordinator.playAlbum(album, startAt: index)
        if currentTrack != nil { restorationPhase = .completed }
    }

    func isTrackFailed(_ trackID: UUID) -> Bool {
        coordinator.isTrackFailed(trackID)
    }

    func getCurrentPlaybackTime() -> TimeInterval {
        coordinator.getCurrentPlaybackTime()
    }

    func saveState() {
        coordinator.saveState()
    }
}
