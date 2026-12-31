import Foundation

extension LibraryStore {
    /// Preserve the library's symbolic-link reference when the tag editor writes its target.
    func updateTrackMetadata(id: UUID, metadata: LibraryTrackMetadata, previous: AudioTrack?) throws -> AudioTrack? {
        let writer = dataService.makeLibraryWriter()
        let record = try writer.trackForUpdate(id: id)
        let existingURL = previous?.url ?? record.flatMap { URL(string: $0.urlString) }
        let referenceURL = existingURL.flatMap { $0.resolvingSymlinksInPath() == metadata.url ? $0 : nil } ?? metadata.url
        let displayTitle = metadata.displayTitle(for: referenceURL)
        let bookmark = try referenceURL.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        if let record {
            record.title = displayTitle
            record.artist = metadata.artist
            record.albumTitle = metadata.albumTitle
            record.urlString = referenceURL.absoluteString
            record.bookmark = bookmark
            try writer.save()
            return record.toAudioTrack()
        }
        guard let previous else { return nil }
        return AudioTrack(id: id, url: referenceURL, title: displayTitle, artist: metadata.artist, albumTitle: metadata.albumTitle,
                          duration: previous.duration, format: previous.format, bookmark: bookmark)
    }
}
