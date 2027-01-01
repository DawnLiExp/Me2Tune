import Foundation

@MainActor
struct TagMetadataSynchronizer {
    let store: LibraryStore
    let collectionManager: CollectionManager
    let playback: PlaybackCoordinator
    let artworkProvider: any PlaybackArtworkProviding
    let lyricsCache: LyricsCacheService

    func synchronize(_ receipt: TagSaveReceipt, using service: TrackTagService) async throws {
        let snapshot: LibraryTrackMetadata
        do {
            snapshot = try await service.readLibraryMetadata(url: receipt.url)
        } catch {
            // An old receipt may name a file that has since moved back to the library path.
            if let reference = try store.storedTrackURL(id: receipt.trackID),
               FileManager.default.fileExists(atPath: reference.path),
               reference.resolvingSymlinksInPath() != receipt.url {
                throw TagEditError.pathMismatch
            }
            throw error
        }
        try await synchronize(id: receipt.trackID, snapshot: snapshot)
    }

    func synchronize(id: UUID, snapshot: LibraryTrackMetadata) async throws {
        let playlist = playback.playlistManager
        let previous = playlist.tracks.first { $0.id == id }
            ?? playback.playbackStateManager.currentTracks.first { $0.id == id }
            ?? collectionManager.albums.lazy.flatMap(\.tracks).first { $0.id == id }
        // File replacement is independent of the library commit.
        let update = Result { try store.updateTrackMetadata(id: id, metadata: snapshot, previous: previous) }
        var urls: Set<URL> = [snapshot.url]
        switch update {
        case .success(let track):
            urls.insert(track.url)
        case .failure:
            if let reference = previous?.url, reference.resolvingSymlinksInPath() == snapshot.url {
                urls.insert(reference)
            }
        }
        for url in urls {
            await FileMetadataReader.shared.invalidate(url: url)
            await artworkProvider.invalidate(url: url)
            await lyricsCache.invalidate(url: url)
        }

        let track = try update.get()
        playlist.refreshTrackMetadata(track)
        collectionManager.refreshTrackMetadata(track)
        await playback.applyTrackMetadata(track, artworkURL: snapshot.url)
    }
}
