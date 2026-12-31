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

// MARK: - Add Tracks Result

struct AddTracksResult {
    /// 实际新增的曲目数量
    let newTracksCount: Int
    /// 第一首新增曲目在 tracks 中的索引（nil 表示无新增）
    let firstNewTrackIndex: Int?
    /// 已有曲目的 URL 到 tracks 索引的映射
    let existingTrackIndices: [URL: Int]
    private(set) var failure: AppError? = nil
}

@MainActor
@Observable
final class PlaylistManager {
    // MARK: - Published States

    private(set) var tracks: [AudioTrack] = []
    private(set) var isLoaded = false
    private(set) var loadError: AppError?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var needsReload = false
    private var needsOrderRepair = false
    var isLoading: Bool { loadingCount > 0 }
    private(set) var loadingCount = 0

    // MARK: - Private Properties

    private let libraryStore: LibraryStore
    private let readPlaylist: @MainActor () async throws -> PlaylistSnapshot
    private let metadataLoader: @Sendable ([URL]) async -> [AudioTrack]

    // MARK: - Computed Properties

    var isEmpty: Bool {
        tracks.isEmpty
    }

    var count: Int {
        tracks.count
    }

    // MARK: - Initialization

    init(
        libraryStore: LibraryStore,
        readPlaylist: (@MainActor () async throws -> PlaylistSnapshot)? = nil,
        metadataLoader: @escaping @Sendable ([URL]) async -> [AudioTrack] = { urls in
            await TrackImportReader.readBatch(urls)
        }
    ) {
        self.libraryStore = libraryStore
        self.readPlaylist = readPlaylist ?? libraryStore.playlist
        self.metadataLoader = metadataLoader
        logger.debug("✅ PlaylistManager initialized")
    }

    // MARK: - Public Methods - Query

    func track(at index: Int) -> AudioTrack? {
        tracks.indices.contains(index) ? tracks[index] : nil
    }

    func index(of track: AudioTrack) -> Int? {
        index(ofID: track.id)
    }

    func index(ofID id: UUID) -> Int? {
        tracks.firstIndex(where: { $0.id == id })
    }

    func refreshTrackMetadata(_ track: AudioTrack) {
        needsReload = loadTask != nil
        if let index = index(ofID: track.id) { tracks[index] = track }
    }

    private var trackIndicesByURL: [String: Int] {
        Dictionary(tracks.enumerated().lazy.map { ($1.url.absoluteString, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Public Methods - Add

    @discardableResult
    func addTracks(urls: [URL]) async -> AddTracksResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        if !isLoaded, loadError == nil { await ensureLoaded() }
        if let loadError {
            return AddTracksResult(newTracksCount: 0, firstNewTrackIndex: nil, existingTrackIndices: [:], failure: loadError)
        }
        let sortedURLs = await Self.sortedAudioURLs(from: urls)

        guard !sortedURLs.isEmpty else {
            logger.warning("No valid audio files found")
            return AddTracksResult(newTracksCount: 0, firstNewTrackIndex: nil, existingTrackIndices: [:])
        }

        // Build URL lookup for deduplication against current tracks
        let existingURLMap = trackIndicesByURL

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
        let currentURLMap = trackIndicesByURL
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
        let firstNewIndex = tracks.count
        let added: [AudioTrack]
        do {
            added = try libraryStore.appendPlaylistTracks(newDTOTracks)
        } catch {
            logger.logError(error, context: "addTracks")
            return AddTracksResult(newTracksCount: 0, firstNewTrackIndex: nil,
                                   existingTrackIndices: existingTrackIndices, failure: error)
        }

        tracks.append(contentsOf: added)
        logger.logPerformance("Add \(added.count) tracks", duration: CFAbsoluteTimeGetCurrent() - startTime)
        return AddTracksResult(newTracksCount: added.count, firstNewTrackIndex: firstNewIndex,
                               existingTrackIndices: existingTrackIndices)
    }

    // MARK: - Public Methods - Remove

    func removeTrack(at index: Int) throws(AppError) {
        guard tracks.indices.contains(index) else { return }
        try libraryStore.removePlaylistTrack(at: index, in: tracks)
        tracks.remove(at: index)
    }

    func clearAll() throws(AppError) {
        guard !tracks.isEmpty else { return }
        try libraryStore.clearPlaylist(tracks)
        tracks.removeAll()
        needsOrderRepair = false
    }

    func moveTrack(from source: Int, to destination: Int) throws(AppError) {
        guard tracks.indices.contains(source), tracks.indices.contains(destination), source != destination else { return }
        let range = needsOrderRepair ? tracks.indices : min(source, destination)..<(max(source, destination) + 1)
        let start = range.lowerBound
        var reordered = Array(tracks[range])
        let moved = reordered.remove(at: source - start)
        reordered.insert(moved, at: destination - start)

        try libraryStore.reorderPlaylist(reordered, repairOrder: needsOrderRepair)
        tracks.replaceSubrange(range, with: reordered)
        needsOrderRepair = false
    }

    // MARK: - Initial Load

    func startLoading() {
        guard !isLoaded, loadTask == nil else { return }
        loadError = nil
        loadTask = Task { await loadPlaylist() }
    }

    func ensureLoaded() async {
        startLoading()
        await loadTask?.value
    }

    private func loadPlaylist() async {
        defer { loadTask = nil }
        // Tag synchronization may commit while the background context still has old values.
        repeat {
            needsReload = false
            do {
                let snapshot = try await readPlaylist()
                guard !needsReload else { continue }
                tracks = snapshot.tracks
                needsOrderRepair = snapshot.needsOrderRepair
                isLoaded = true
            } catch {
                guard !needsReload else { continue }
                loadError = .swiftDataFailed(underlying: error)
                logger.logError(error, context: "loadPlaylist")
            }
        } while needsReload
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
