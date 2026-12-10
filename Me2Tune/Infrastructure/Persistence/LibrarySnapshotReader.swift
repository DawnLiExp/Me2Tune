import Foundation
import SwiftData

nonisolated enum LibrarySnapshotReader {
    static var orderedAlbums: FetchDescriptor<SDAlbum> {
        FetchDescriptor(sortBy: [SortDescriptor(\.displayOrder), SortDescriptor(\.stableId)])
    }

    @concurrent
    static func albums(in container: ModelContainer) async throws -> [Album] {
        let context = ModelContext(container)
        return try context.fetch(orderedAlbums).map { album in
            try Task.checkCancellation()
            return album.toAlbum()
        }
    }

    @concurrent
    static func overview(in container: ModelContainer) async throws -> LibraryOverview {
        let context = ModelContext(container)
        let totalTracks = try context.fetchCount(FetchDescriptor<SDTrack>())
        let totalAlbums = try context.fetchCount(FetchDescriptor<SDAlbum>())
        var artists = FetchDescriptor<SDTrack>(predicate: #Predicate { $0.artist != nil })
        artists.propertiesToFetch = [\.artist]
        var names = Set<String>()
        for track in try context.fetch(artists) {
            try Task.checkCancellation()
            if let artist = track.artist { names.insert(artist) }
        }
        return LibraryOverview(totalTracks: totalTracks, totalAlbums: totalAlbums, uniqueArtists: names.count)
    }
}
