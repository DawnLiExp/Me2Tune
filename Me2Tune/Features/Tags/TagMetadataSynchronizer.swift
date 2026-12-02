import Foundation

@MainActor
struct TagMetadataSynchronizer {
    let store: LibraryStore
    let collectionManager: CollectionManager
    let playback: PlaybackCoordinator
    let artworkProvider: any PlaybackArtworkProviding

    func synchronize(id: UUID, snapshot: TagSnapshot) async throws {
        let playlist = playback.playlistManager
        let previous = playlist.tracks.first { $0.id == id }
            ?? playback.playbackStateManager.currentTracks.first { $0.id == id }
            ?? collectionManager.albums.lazy.flatMap(\.tracks).first { $0.id == id }
        for url in Set([snapshot.url, previous?.url].compactMap { $0 }) {
            await FileMetadataReader.shared.invalidate(url: url)
            await artworkProvider.invalidate(url: url)
            await LyricsCacheService.shared.invalidate(url: url)
        }

        let title = snapshot.text(.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = snapshot.values(.artist).joined(separator: "; ")
        let album = snapshot.values(.album).joined(separator: "; ")
        guard let track = try store.updateTrackMetadata(
            id: id, fileURL: snapshot.url, title: title, artist: artist.isEmpty ? nil : artist,
            albumTitle: album.isEmpty ? nil : album, previous: previous
        ) else { return }

        playlist.refreshTrackMetadata(track)
        collectionManager.refreshTrackMetadata(track)
        await playback.applyTrackMetadata(track, artworkURL: snapshot.url)
    }
}
