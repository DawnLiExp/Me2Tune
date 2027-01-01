import Foundation

@MainActor
struct TagMetadataSynchronizer {
    let store: LibraryStore
    let collectionManager: CollectionManager
    let playback: PlaybackCoordinator
    let artworkProvider: any PlaybackArtworkProviding
    let lyricsCache: LyricsCacheService

    func synchronize(id: UUID, snapshot: LibraryTrackMetadata) async throws {
        let playlist = playback.playlistManager
        let previous = playlist.tracks.first { $0.id == id }
            ?? playback.playbackStateManager.currentTracks.first { $0.id == id }
            ?? collectionManager.albums.lazy.flatMap(\.tracks).first { $0.id == id }
        let track = try store.updateTrackMetadata(id: id, metadata: snapshot, previous: previous)
        for url in Set([snapshot.url, track.url]) {
            await FileMetadataReader.shared.invalidate(url: url)
            await artworkProvider.invalidate(url: url)
            await lyricsCache.invalidate(url: url)
        }

        playlist.refreshTrackMetadata(track)
        collectionManager.refreshTrackMetadata(track)
        await playback.applyTrackMetadata(track, artworkURL: snapshot.url)
    }
}
