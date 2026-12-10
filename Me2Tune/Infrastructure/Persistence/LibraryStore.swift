import Foundation
import SwiftData

@MainActor
final class LibraryStore {
    let dataService: any DataServiceProtocol

    init(dataService: any DataServiceProtocol) {
        self.dataService = dataService
    }

    // MARK: - Playlist

    func playlistEntries() throws(AppError) -> (entries: [PlaylistEntry], needsOrderRepair: Bool) {
        var previousOrder: Int?
        var needsOrderRepair = false
        let entries = try dataService.fetchPlaylistTracks().map { record in
            let order = record.playlistOrder
            if order == nil || order == previousOrder { needsOrderRepair = true }
            previousOrder = order
            return PlaylistEntry(track: record.toAudioTrack(), urlString: record.urlString)
        }
        return (entries, needsOrderRepair)
    }

    func appendPlaylistTracks(_ tracks: [AudioTrack]) throws(AppError) -> [PlaylistEntry] {
        let writer = dataService.makeLibraryWriter()
        var byURL = try writer.findTracks(byURLs: tracks.map { $0.url.absoluteString })
        // Deletions leave gaps, so the visible count is not the next stored position.
        var last = FetchDescriptor<SDTrack>(
            predicate: #Predicate { $0.isInPlaylist == true },
            sortBy: [SortDescriptor(\.playlistOrder, order: .reverse)]
        )
        last.fetchLimit = 1
        let start = (try writer.fetch(last).first?.playlistOrder ?? -1) + 1
        var entries: [PlaylistEntry] = []
        for track in tracks {
            let record = trackRecord(for: track, byURL: &byURL, using: writer)
            record.isInPlaylist = true
            record.playlistOrder = start + entries.count
            entries.append(PlaylistEntry(track: record.toAudioTrack(), urlString: record.urlString))
        }
        try writer.save()
        return entries
    }

    func removePlaylistTrack(at index: Int, in entries: [PlaylistEntry]) throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        let record = try records(for: entries[index...index], using: writer)[0]
        removeFromPlaylist(record, using: writer)
        try writer.save()
    }

    func clearPlaylist(_ entries: [PlaylistEntry]) throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        for record in try records(for: entries[...], using: writer) {
            removeFromPlaylist(record, using: writer)
        }
        try writer.save()
    }

    private func removeFromPlaylist(_ record: SDTrack, using writer: any DataServiceProtocol) {
        record.isInPlaylist = false
        record.playlistOrder = nil
        if record.albumEntries.isEmpty { writer.delete(record) }
    }

    func reorderPlaylist(_ entries: [PlaylistEntry], repairOrder: Bool) throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        let moved = try records(for: entries[...], using: writer)
        // Reuse only the positions in this interval. Legacy ties require the full visible order.
        let positions = repairOrder ? Array(moved.indices) : moved.compactMap(\.playlistOrder).sorted()
        guard positions.count == moved.count else { throw .persistenceFailed("reorder playlist") }
        for (record, position) in zip(moved, positions) where record.playlistOrder != position {
            record.playlistOrder = position
        }
        try writer.save()
    }

    private func records(for entries: ArraySlice<PlaylistEntry>, using writer: any DataServiceProtocol) throws(AppError) -> [SDTrack] {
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

    // MARK: - Albums

    func albums() async throws -> [Album] {
        try await LibrarySnapshotReader.albums(in: dataService.modelContext.container)
    }

    func album(id: UUID) -> Album? {
        dataService.findAlbum(byStableId: id)?.toAlbum()
    }

    func createAlbum(name: String, folderURL: URL?, tracks: [AudioTrack]) throws(AppError) -> Album? {
        let writer = dataService.makeLibraryWriter()
        if let folderURL {
            let key = folderURL.absoluteString
            let descriptor = FetchDescriptor<SDAlbum>(predicate: #Predicate { $0.folderURLString == key })
            if try writer.fetchCount(descriptor) > 0 { return nil }
        }

        var byURL = try writer.findTracks(byURLs: tracks.map { $0.url.absoluteString })
        var lastAlbum = FetchDescriptor<SDAlbum>(sortBy: [SortDescriptor(\.displayOrder, order: .reverse)])
        lastAlbum.fetchLimit = 1
        let nextOrder = (try writer.fetch(lastAlbum).first?.displayOrder ?? -1) + 1
        let stored = SDAlbum(name: name, folderURLString: folderURL?.absoluteString, displayOrder: nextOrder)
        writer.insert(stored)
        for (index, track) in tracks.enumerated() {
            let record = trackRecord(for: track, byURL: &byURL, using: writer)
            writer.insert(SDAlbumTrackEntry(trackOrder: index, album: stored, track: record))
        }
        try writer.save()
        return stored.toAlbum()
    }

    func removeAlbum(id: UUID) throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        if let stored = try storedAlbum(id, using: writer) {
            try deleteAlbums([stored], using: writer)
        }
    }

    func renameAlbum(id: UUID, newName: String) throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        guard let stored = try storedAlbum(id, using: writer) else { throw .persistenceFailed("rename album") }
        stored.name = newName
        try writer.save()
    }

    func reorderAlbums(_ ids: [UUID]) throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        let storedByID = Dictionary(uniqueKeysWithValues: try writer.fetchAlbums().map { ($0.stableId, $0) })
        for (index, id) in ids.enumerated() {
            guard let stored = storedByID[id] else { throw .persistenceFailed("reorder albums") }
            if stored.displayOrder != index { stored.displayOrder = index }
        }
        try writer.save()
    }

    func clearAlbums() throws(AppError) {
        let writer = dataService.makeLibraryWriter()
        try deleteAlbums(writer.fetchAlbums(), using: writer)
    }

    private func storedAlbum(_ id: UUID, using writer: any DataServiceProtocol) throws(AppError) -> SDAlbum? {
        var descriptor = FetchDescriptor<SDAlbum>(predicate: #Predicate { $0.stableId == id })
        descriptor.fetchLimit = 1
        return try writer.fetch(descriptor).first
    }

    private func deleteAlbums(_ stored: [SDAlbum], using writer: any DataServiceProtocol) throws(AppError) {
        let removedIDs = Set(stored.map(\.stableId))
        var candidates: [UUID: SDTrack] = [:]
        for album in stored {
            for entry in album.trackEntries {
                if let track = entry.track, !track.isInPlaylist { candidates[track.stableId] = track }
            }
        }
        for track in candidates.values where track.albumEntries.allSatisfy({ entry in
            entry.album.map { removedIDs.contains($0.stableId) } ?? true
        }) {
            writer.delete(track)
        }
        for album in stored { writer.delete(album) }
        try writer.save()
    }

    // MARK: - Shared track identity

    private func trackRecord(for track: AudioTrack, byURL: inout [String: SDTrack], using writer: any DataServiceProtocol) -> SDTrack {
        let key = track.url.absoluteString
        if let existing = byURL[key] { return existing }

        let record = SDTrack(from: track)
        writer.insert(record)
        byURL[key] = record
        return record
    }
}
