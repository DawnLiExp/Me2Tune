//
//  PlaybackStateManager.swift
//  Me2Tune
//
//  播放状态管理 - 播放源切换 + 会话快照持久化 + 索引派生
//

import Foundation
import Observation
import OSLog

private let logger = Logger.viewModel

@MainActor
@Observable
final class PlaybackStateManager {
    // MARK: - Published States

    private(set) var currentTrackID: UUID?
    private(set) var playingSource: PlayingSource = .playlist

    // MARK: - Types

    enum PlayingSource: Equatable {
        case playlist
        case album(UUID)
    }

    typealias RepeatMode = Me2Tune.RepeatMode

    // MARK: - Private Properties

    private let sessionStore: PlaybackSessionStore
    private weak var playlistManager: PlaylistManager?
    private let collectionManager: CollectionManager?
    private var currentAlbumSnapshot: Album?
    private var metadataRevision = UUID()
    private var lastSavedSnapshot: PlaybackSessionSnapshot?

    /// 同步探测是否存在已保存的会话快照（转发 sessionStore）
    var hasSessionSnapshot: Bool {
        sessionStore.hasSnapshot
    }

    // MARK: - Computed Properties

    var currentTracks: [AudioTrack] {
        _ = metadataRevision
        switch playingSource {
        case .playlist:
            return playlistManager?.tracks ?? []
        case .album:
            return currentAlbumSnapshot?.tracks ?? []
        }
    }

    var currentTrackIndex: Int? {
        guard let id = currentTrackID else { return nil }
        _ = metadataRevision
        switch playingSource {
        case .playlist:
            return playlistManager?.index(ofID: id)
        case .album:
            return currentAlbumSnapshot?.tracks.firstIndex(where: { $0.id == id })
        }
    }

    var currentTrack: AudioTrack? {
        guard let index = currentTrackIndex else { return nil }
        switch playingSource {
        case .playlist:
            return playlistManager?.track(at: index)
        case .album:
            return currentAlbumSnapshot?.tracks[safe: index]
        }
    }

    var canGoPrevious: Bool {
        guard let index = currentTrackIndex else { return false }
        return index > 0
    }

    var canGoNext: Bool {
        guard let index = currentTrackIndex else { return false }
        return index < currentTracks.count - 1
    }

    // MARK: - Initialization

    init(
        playlistManager: PlaylistManager,
        collectionManager: CollectionManager?,
        sessionStore: PlaybackSessionStore = PlaybackSessionStore()
    ) {
        self.playlistManager = playlistManager
        self.collectionManager = collectionManager
        self.sessionStore = sessionStore

        logger.debug("✅ PlaybackStateManager initialized")
    }

    // MARK: - Playback Source Switching

    func refreshTrackMetadata(_ track: AudioTrack) {
        guard var album = currentAlbumSnapshot else { return }
        for index in album.tracks.indices where album.tracks[index].id == track.id {
            album.tracks[index] = track
        }
        currentAlbumSnapshot = album
        metadataRevision = UUID()
    }

    func switchToPlaylist(selecting index: Int? = nil) {
        playingSource = .playlist
        currentAlbumSnapshot = nil
        setCurrentIndex(index)

        logger.debug("Switched to playlist source")
    }

    func switchToAlbum(_ album: Album, selecting index: Int? = nil) {
        playingSource = .album(album.id)
        currentAlbumSnapshot = album
        setCurrentIndex(index)

        logger.info("💿 Switched to album: \(album.name) (\(album.tracks.count) tracks)")
    }

    // MARK: - Index Management

    func setCurrentTrack(id: UUID?) {
        currentTrackID = id
    }

    func setCurrentIndex(_ index: Int?) {
        guard let index else {
            currentTrackID = nil
            return
        }
        switch playingSource {
        case .playlist:
            currentTrackID = playlistManager?.track(at: index)?.id
        case .album:
            currentTrackID = currentAlbumSnapshot?.tracks[safe: index]?.id
        }
    }

    // MARK: - Playlist Updates Handling

    func handlePlaylistTrackRemoved(removedTrackID: UUID, wasPlaying _: Bool) {
        guard playingSource == .playlist else {
            return
        }

        if currentTrackID == removedTrackID {
            currentTrackID = nil
        }
    }

    func handlePlaylistCleared() {
        if playingSource == .playlist {
            currentTrackID = nil
        }
    }

    func handlePlaylistTrackMoved(from _: Int, to _: Int) {
        guard playingSource == .playlist else {
            return
        }
    }

    func handlePlaylistTracksAdded() {
        guard playingSource == .playlist else { return }
        if currentTrackID == nil, let first = playlistManager?.track(at: 0) {
            currentTrackID = first.id
        }
    }

    // MARK: - Persistence

    func saveState(volume: Double) {
        let snapshot = switch playingSource {
        case .playlist:
            PlaybackSessionSnapshot(
                sourceKind: .playlist,
                currentTrackID: currentTrackID,
                albumID: nil,
                volume: volume
            )
        case .album(let albumID):
            PlaybackSessionSnapshot(
                sourceKind: .album,
                currentTrackID: currentTrackID,
                albumID: albumID,
                volume: volume
            )
        }

        guard snapshot != lastSavedSnapshot else { return }
        lastSavedSnapshot = snapshot
        sessionStore.save(snapshot)
    }

    /// The saved volume still applies when the selection is empty or no longer in the library.
    func restoreState() async -> Double? {
        guard let snapshot = sessionStore.load() else {
            logger.notice("No saved playback state found")
            return nil
        }
        lastSavedSnapshot = snapshot
        switch snapshot.sourceKind {
        case .playlist:
            let index = snapshot.currentTrackID.flatMap { playlistManager?.index(ofID: $0) }
            switchToPlaylist(selecting: index)
        case .album:
            if let albumID = snapshot.albumID, let trackID = snapshot.currentTrackID,
               let album = await collectionManager?.loadSingleAlbum(id: albumID),
               let index = album.tracks.firstIndex(where: { $0.id == trackID }) {
                switchToAlbum(album, selecting: index)
                collectionManager?.populateWithSingleAlbum(album)
            } else {
                switchToPlaylist()
            }
        }
        return snapshot.volume
    }
}
