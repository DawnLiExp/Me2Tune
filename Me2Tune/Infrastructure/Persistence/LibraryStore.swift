import Foundation

@MainActor
final class LibraryStore {
    let dataService: any DataServiceProtocol

    init(dataService: any DataServiceProtocol) {
        self.dataService = dataService
    }

    func reorderPlaylist(_ entries: [PlaylistEntry], startingAt start: Int) throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        for (offset, record) in try records(for: entries[...], using: writer).enumerated() {
            record.playlistOrder = start + offset
        }
        try writer.save()
    }

    func records(for entries: ArraySlice<PlaylistEntry>, using writer: any DataServiceProtocol) throws(AppError) -> [SDTrack] {
        let byURL = try writer.findTracks(byURLs: entries.map(\.urlString))
        var result: [SDTrack] = []
        for entry in entries {
            guard let record = byURL[entry.urlString], record.stableId == entry.track.id else {
                throw .persistenceFailed("update playlist")
            }
            result.append(record)
        }
        return result
    }
}
