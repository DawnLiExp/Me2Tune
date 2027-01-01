import Foundation

extension LibraryStore {
    func storedTrackURL(id: UUID) throws -> URL? {
        let writer = dataService.makeLibraryWriter()
        return try writer.trackForUpdate(id: id)?.toAudioTrack().url
    }

    /// Preserve the library's symbolic-link reference when the tag editor writes its target.
    func updateTrackMetadata(id: UUID, metadata: LibraryTrackMetadata, previous: AudioTrack?) throws -> AudioTrack {
        let writer = dataService.makeLibraryWriter()
        let record = try writer.trackForUpdate(id: id)
        // A pre-upgrade receipt can point to a moved file while its ID still belongs to the old path.
        guard let track = record?.toAudioTrack() ?? previous,
              track.url.resolvingSymlinksInPath() == metadata.url else {
            throw TagEditError.pathMismatch
        }
        let displayTitle = metadata.displayTitle(for: track.url)
        if let record {
            record.title = displayTitle
            record.artist = metadata.artist
            record.albumTitle = metadata.albumTitle
            try writer.save()
        }
        return AudioTrack(id: id, url: track.url, title: displayTitle, artist: metadata.artist, albumTitle: metadata.albumTitle,
                          duration: track.duration, format: track.format)
    }
}
