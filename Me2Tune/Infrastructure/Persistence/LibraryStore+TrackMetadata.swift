import Foundation

extension LibraryStore {
    /// Preserve the library's symbolic-link reference when the tag editor writes its target.
    func updateTrackMetadata(id: UUID, fileURL: URL, title: String, artist: String?, albumTitle: String?,
                             previous: AudioTrack?) throws -> AudioTrack? {
        let writer = dataService.makeLibraryWriter()
        let record = try writer.trackForUpdate(id: id)
        let existingURL = previous?.url ?? record.flatMap { URL(string: $0.urlString) }
        let referenceURL = existingURL.flatMap { $0.resolvingSymlinksInPath() == fileURL ? $0 : nil } ?? fileURL
        let displayTitle = title.isEmpty ? referenceURL.deletingPathExtension().lastPathComponent : title
        let bookmark = try referenceURL.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        if let record {
            record.title = displayTitle
            record.artist = artist
            record.albumTitle = albumTitle
            record.urlString = referenceURL.absoluteString
            record.bookmark = bookmark
            try writer.save()
            return record.toAudioTrack()
        }
        guard let previous else { return nil }
        return AudioTrack(id: id, url: referenceURL, title: displayTitle, artist: artist, albumTitle: albumTitle,
                          duration: previous.duration, format: previous.format, bookmark: bookmark)
    }
}
