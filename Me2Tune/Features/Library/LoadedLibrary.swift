import Foundation

nonisolated struct LoadedLibrary: Sendable {
    private let albums: [Album]
    private let playlist: [PlaylistEntry]

    @MainActor
    init?(collection: CollectionManager, playlist: PlaylistManager) {
        // Playback restoration can populate one album before the full collection is ready.
        guard collection.isLoaded, let entries = playlist.loadedEntries else { return nil }
        albums = collection.albums
        self.playlist = entries
    }

    func artistCount(matchingTracks totalTracks: Int, albums totalAlbums: Int) throws -> Int? {
        guard albums.count == totalAlbums else { return nil }
        var artistsByID: [UUID: String?] = [:]
        artistsByID.reserveCapacity(totalTracks)

        func include(_ track: AudioTrack) throws -> Bool {
            try Task.checkCancellation()
            // A missing artist still counts as a track. Shared copies must agree on the tag.
            if let previous = artistsByID.updateValue(track.artist, forKey: track.id) {
                return previous == track.artist
            }
            return true
        }

        for entry in playlist {
            guard try include(entry.track) else { return nil }
        }
        for album in albums {
            for track in album.tracks {
                guard try include(track) else { return nil }
            }
        }
        guard artistsByID.count == totalTracks else { return nil }
        return Set(artistsByID.values.lazy.compactMap { $0 }).count
    }
}
