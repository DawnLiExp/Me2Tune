import Foundation
import SwiftData

nonisolated struct PlaylistSnapshot: Sendable {
    let tracks: [AudioTrack]
    let needsOrderRepair: Bool
}

nonisolated enum LibrarySnapshotReader {
    static var orderedPlaylist: FetchDescriptor<SDTrack> {
        FetchDescriptor(
            predicate: #Predicate { $0.isInPlaylist == true },
            sortBy: [SortDescriptor(\.playlistOrder), SortDescriptor(\.stableId)]
        )
    }

    @concurrent
    static func playlist(in container: ModelContainer) async throws -> PlaylistSnapshot {
        // Decode in two independent contexts. Only value types cross the boundary.
        let split = try ModelContext(container).fetchCount(orderedPlaylist) / 2
        async let first = playlistPage(in: container, offset: 0, limit: split)
        let last = try await playlistPage(in: container, offset: split, limit: nil)
        let head = try await first
        let tied = head.lastOrder != nil && head.lastOrder == last.firstOrder
        return PlaylistSnapshot(tracks: head.tracks + last.tracks,
                                needsOrderRepair: head.needsRepair || last.needsRepair || tied)
    }

    @concurrent
    private static func playlistPage(in container: ModelContainer, offset: Int, limit: Int?) async throws
        -> (tracks: [AudioTrack], firstOrder: Int?, lastOrder: Int?, needsRepair: Bool) {
        guard limit != 0 else { return ([], nil, nil, false) }
        var query = orderedPlaylist
        query.fetchOffset = offset
        query.fetchLimit = limit
        let context = ModelContext(container)
        let records = try context.fetch(query)
        var previousOrder: Int?
        var needsOrderRepair = false
        let tracks = try records.map { record in
            try Task.checkCancellation()
            let order = record.playlistOrder
            if order == nil || order == previousOrder { needsOrderRepair = true }
            previousOrder = order
            return record.toAudioTrack()
        }
        return (tracks, records.first?.playlistOrder, previousOrder, needsOrderRepair)
    }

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
