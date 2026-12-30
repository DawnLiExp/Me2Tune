//
//  PlaylistManager.swift
//  Me2Tune
//
//  播放列表状态、导入与排序
//

import Foundation
import Observation
import OSLog

private let logger = Logger.viewModel

// MARK: - Playlist Entry

struct PlaylistEntry: Sendable {
    var track: AudioTrack
    let urlString: String
}

// MARK: - Add Tracks Result

struct AddTracksResult {
    /// 实际新增的曲目数量
    let newTracksCount: Int
    /// 第一首新增曲目在 entries 中的索引（nil 表示无新增）
    let firstNewTrackIndex: Int?
    /// 已有曲目的 URL 到 entries 索引的映射
    let existingTrackIndices: [URL: Int]
    private(set) var failure: AppError? = nil
}

@MainActor
@Observable
final class PlaylistManager {
    // MARK: - Published States

    private var entries: [PlaylistEntry] = []
    private var didLoadPlaylist = false
    private var needsOrderRepair = false
    var isLoading: Bool { loadingCount > 0 }
    private(set) var loadingCount = 0

    // MARK: - Private Properties

    private let libraryStore: LibraryStore
    private let metadataLoader: @Sendable ([URL]) async -> [AudioTrack]

    // MARK: - Computed Properties

    var tracks: [AudioTrack] {
        entries.map(\.track)
    }

    var loadedEntries: [PlaylistEntry]? {
        didLoadPlaylist ? entries : nil
    }

    var isEmpty: Bool {
        entries.isEmpty
    }

    var count: Int {
        entries.count
    }

    // MARK: - Initialization

    init(
        libraryStore: LibraryStore,
        metadataLoader: @escaping @Sendable ([URL]) async -> [AudioTrack] = { urls in
            await TrackImportReader.readBatch(urls)
        }
    ) {
        self.libraryStore = libraryStore
        self.metadataLoader = metadataLoader
        loadPlaylistContent()
        logger.debug("✅ PlaylistManager initialized")
    }

    // MARK: - Public Methods - Query

    func track(at index: Int) -> AudioTrack? {
        entries.indices.contains(index) ? entries[index].track : nil
    }

    func index(of track: AudioTrack) -> Int? {
        index(ofID: track.id)
    }

    func index(ofID id: UUID) -> Int? {
        entries.firstIndex(where: { $0.track.id == id })
    }

    func refreshTrackMetadata(_ track: AudioTrack) {
        for index in entries.indices where entries[index].track.id == track.id {
            entries[index] = PlaylistEntry(track: track, urlString: track.url.absoluteString)
        }
    }

    // MARK: - Public Methods - Add

    @discardableResult
    func addTracks(urls: [URL]) async -> AddTracksResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        let sortedURLs = await Self.sortedAudioURLs(from: urls)

        guard !sortedURLs.isEmpty else {
            logger.warning("No valid audio files found")
            return AddTracksResult(newTracksCount: 0, firstNewTrackIndex: nil, existingTrackIndices: [:])
        }

        // Build URL lookup for deduplication against current entries
        let existingURLMap: [String: Int] = Dictionary(
            entries.enumerated().map { ($1.urlString, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // Separate new URLs from existing ones
        var existingTrackIndices: [URL: Int] = [:]
        var newURLs: [URL] = []

        for url in sortedURLs {
            if let existingIndex = existingURLMap[url.absoluteString] {
                existingTrackIndices[url] = existingIndex
            } else {
                newURLs.append(url)
            }
        }

        // Only load metadata for truly new URLs

        guard !newURLs.isEmpty else {
            // All files already exist in playlist
            logger.info("All \(sortedURLs.count) tracks already in playlist")
            return AddTracksResult(newTracksCount: 0, firstNewTrackIndex: nil, existingTrackIndices: existingTrackIndices)
        }

        logger.info("Adding \(newURLs.count) new tracks (\(existingTrackIndices.count) already in playlist)")

        let pendingCount = newURLs.count
        loadingCount += pendingCount
        defer { loadingCount -= pendingCount }

        let loadedTracks = await metadataLoader(newURLs)
        let currentURLMap: [String: Int] = Dictionary(
            entries.enumerated().map { ($1.urlString, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        existingTrackIndices = [:]
        for url in sortedURLs {
            if let index = currentURLMap[url.absoluteString] {
                existingTrackIndices[url] = index
            }
        }
        let newDTOTracks = loadedTracks.filter { currentURLMap[$0.url.absoluteString] == nil }
        guard !newDTOTracks.isEmpty else {
            return AddTracksResult(newTracksCount: 0, firstNewTrackIndex: nil, existingTrackIndices: existingTrackIndices)
        }
        let firstNewIndex = entries.count
        let newEntries: [PlaylistEntry]
        do {
            newEntries = try libraryStore.appendPlaylistTracks(newDTOTracks)
        } catch {
            logger.logError(error, context: "addTracks")
            return AddTracksResult(newTracksCount: 0, firstNewTrackIndex: nil,
                                   existingTrackIndices: existingTrackIndices, failure: error)
        }

        entries.append(contentsOf: newEntries)
        logger.logPerformance("Add \(newEntries.count) tracks", duration: CFAbsoluteTimeGetCurrent() - startTime)
        return AddTracksResult(newTracksCount: newEntries.count, firstNewTrackIndex: firstNewIndex,
                               existingTrackIndices: existingTrackIndices)
    }

    // MARK: - Public Methods - Remove

    func removeTrack(at index: Int) throws(AppError) {
        guard entries.indices.contains(index) else { return }
        try libraryStore.removePlaylistTrack(at: index, in: entries)
        entries.remove(at: index)
    }

    func clearAll() throws(AppError) {
        guard !entries.isEmpty else { return }
        try libraryStore.clearPlaylist(entries)
        entries.removeAll()
        needsOrderRepair = false
    }

    func moveTrack(from source: Int, to destination: Int) throws(AppError) {
        guard entries.indices.contains(source), entries.indices.contains(destination), source != destination else { return }
        let range = needsOrderRepair ? entries.indices : min(source, destination)..<(max(source, destination) + 1)
        let start = range.lowerBound
        var reordered = Array(entries[range])
        let moved = reordered.remove(at: source - start)
        reordered.insert(moved, at: destination - start)

        try libraryStore.reorderPlaylist(reordered, repairOrder: needsOrderRepair)
        entries.replaceSubrange(range, with: reordered)
        needsOrderRepair = false
    }

    // MARK: - Private Methods - Persistence

    private func loadPlaylistContent() {
        do {
            (entries, needsOrderRepair) = try libraryStore.playlistEntries()
            didLoadPlaylist = true
            logger.info("📋 Loaded \(self.entries.count) playlist tracks")
        } catch {
            logger.notice("No saved playlist content found")
        }
    }

    // MARK: - Private Methods - URL Processing

    @concurrent
    private static func sortedAudioURLs(from urls: [URL]) async -> [URL] {
        let fileManager = FileManager.default
        var allAudioURLs: [URL] = []

        for url in urls {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    if let enumerator = fileManager.enumerator(
                        at: url,
                        includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles]
                    ) {
                        while let fileURL = enumerator.nextObject() as? URL {
                            if AudioFileSupport.isSupportedAudioFile(fileURL) {
                                allAudioURLs.append(fileURL)
                            }
                        }
                    }
                } else if AudioFileSupport.isSupportedAudioFile(url) {
                    allAudioURLs.append(url)
                }
            }
        }

        var seen: Set<String> = []
        let keys = allAudioURLs.filter { seen.insert($0.absoluteString).inserted }.map { url in
            (url: url, directory: url.deletingLastPathComponent().path, filename: url.lastPathComponent)
        }
        return keys.sorted { lhs, rhs in
            if lhs.directory != rhs.directory {
                return lhs.directory < rhs.directory
            }
            return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
        }.map(\.url)
    }
}
