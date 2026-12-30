import Foundation
import SwiftData

nonisolated enum LibrarySnapshotReader {
    static var orderedAlbums: FetchDescriptor<SDAlbum> {
        FetchDescriptor(sortBy: [SortDescriptor(\.displayOrder), SortDescriptor(\.stableId)])
    }

    @concurrent
    static func albums(in container: ModelContainer) async throws -> [Album] {
        let context = ModelContext(container)
        // Keep related models in this context so conversion can reuse them instead of faulting each row.
        try Task.checkCancellation()
        let tracks = try context.fetch(FetchDescriptor<SDTrack>(predicate: #Predicate { !$0.albumEntries.isEmpty }))
        try Task.checkCancellation()
        let entries = try context.fetch(FetchDescriptor<SDAlbumTrackEntry>())
        return try withExtendedLifetime((tracks, entries)) {
            try context.fetch(orderedAlbums).map { album in
                try Task.checkCancellation()
                return album.toAlbum()
            }
        }
    }

    @concurrent
    static func overview(in container: ModelContainer, loaded: LoadedLibrary?) async throws -> LibraryOverview {
        try Task.checkCancellation()
        let context = ModelContext(container)
        let totalTracks = try context.fetchCount(FetchDescriptor<SDTrack>())
        let totalAlbums = try context.fetchCount(FetchDescriptor<SDAlbum>())
        if let count = try loaded?.artistCount(matchingTracks: totalTracks, albums: totalAlbums) {
            return LibraryOverview(totalTracks: totalTracks, totalAlbums: totalAlbums, uniqueArtists: count)
        }
        try Task.checkCancellation()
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
