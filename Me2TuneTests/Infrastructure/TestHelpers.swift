//
//  TestHelpers.swift
//  Me2TuneTests
//
//  测试辅助工具 - 提供内存数据库和测试服务工厂函数
//

import AppKit
import Foundation
import SwiftData
import Testing
@testable import Me2Tune

// MARK: - Test ModelContainer Factory

/// 为每个测试创建独立的内存数据库，测试结束后自动销毁
@MainActor
func createTestModelContainer() throws -> ModelContainer {
    let schema = Schema(Me2TuneSchemaV2.models)   // 统一引用，不再硬编码列表
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, configurations: [config])
}

// MARK: - Test Service Factories

/// 创建测试用的 DataService 实例（使用独立内存数据库）
@MainActor
func createTestDataService() throws -> DataService {
    let container = try createTestModelContainer()
    return DataService(modelContainer: container)
}

/// The caller owns the temporary directory and removes it after the service is released.
@MainActor
func createSQLiteTestDataService(at storeURL: URL, allowsSave: Bool = true) throws -> DataService {
    let schema = Schema(Me2TuneSchemaV2.models)
    let config = ModelConfiguration(schema: schema, url: storeURL, allowsSave: allowsSave, cloudKitDatabase: .none)
    let container = try ModelContainer(for: schema, configurations: [config])
    container.mainContext.autosaveEnabled = false
    return DataService(modelContainer: container)
}

/// 创建测试用的 StatisticsManager 实例
@MainActor
func createTestStatisticsManager() throws -> StatisticsManager {
    let dataService = try createTestDataService()
    return StatisticsManager(dataService: dataService)
}

extension PlaylistManager {
    convenience init(dataService: any DataServiceProtocol) async {
        self.init(libraryStore: LibraryStore(dataService: dataService))
        await ensureLoaded()
        #expect(isLoaded)
        #expect(loadError == nil)
    }
}

extension DataService {
    func fetchPlaylistTracks() throws(AppError) -> [SDTrack] {
        try fetch(LibrarySnapshotReader.orderedPlaylist)
    }
}

extension CollectionManager {
    convenience init(dataService: any DataServiceProtocol) {
        self.init(libraryStore: LibraryStore(dataService: dataService))
    }
}

/// 创建测试用的 PlaylistManager 实例
@MainActor
func createTestPlaylistManager() async throws -> PlaylistManager {
    let dataService = try createTestDataService()
    return await PlaylistManager(dataService: dataService)
}

/// 创建测试用的 CollectionManager 实例
@MainActor
func createTestCollectionManager() throws -> CollectionManager {
    let dataService = try createTestDataService()
    return CollectionManager(dataService: dataService)
}

@MainActor
protocol TestDataServiceProxy: DataServiceProtocol {
    var base: DataService { get }
}

extension TestDataServiceProxy {
    var modelContext: ModelContext { base.modelContext }
    func insert(_ model: some PersistentModel) { base.insert(model) }
    func delete(_ model: some PersistentModel) { base.delete(model) }
    func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws(AppError) -> [T] { try base.fetch(descriptor) }
    func fetchCount(_ descriptor: FetchDescriptor<some PersistentModel>) throws(AppError) -> Int { try base.fetchCount(descriptor) }
    func save() throws(AppError) { try base.save() }
    func fetchAlbums() throws(AppError) -> [SDAlbum] { try base.fetchAlbums() }
    func findAlbum(byStableId id: UUID) -> SDAlbum? { base.findAlbum(byStableId: id) }
}

@MainActor
func makeTestPlaybackCoordinator(
    collectionManager: CollectionManager, dataService: any DataServiceProtocol,
    statisticsManager: (any StatisticsManagerProtocol)? = nil, playerCore: (any AudioPlayerCoreProtocol)? = nil,
    defaults: UserDefaults? = nil, playbackOrder: PlaybackOrderState? = nil,
    effects: (any PlaybackEffects)? = nil, artworkProvider: any PlaybackArtworkProviding = TestPlaybackArtwork()
) async -> PlaybackCoordinator {
    let playlist = await PlaylistManager(dataService: dataService)
    return PlaybackCoordinator(
        collectionManager: collectionManager, playlistManager: playlist,
        statisticsManager: statisticsManager ?? StatisticsManager(dataService: dataService),
        playerCore: playerCore, defaults: defaults ?? UserDefaults(suiteName: "PlaybackTest.\(UUID())")!,
        playbackOrder: playbackOrder ?? PlaybackOrderState(), effects: effects ?? RecordingPlaybackEffects(),
        artworkProvider: artworkProvider
    )
}

struct TestPlaybackArtwork: PlaybackArtworkProviding {
    func artwork(for url: URL) async -> NSImage? { nil }
    func invalidate(url: URL) async {}
}

@MainActor
func requireEventually(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition(), "Timed out waiting for the test operation", sourceLocation: sourceLocation)
}

@MainActor
final class SuspensionGate {
    private var completion: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { completion != nil }

    func suspend() async {
        await withCheckedContinuation { completion = $0 }
    }

    func finish() {
        completion?.resume()
        completion = nil
    }
}

@MainActor
final class HeldPlaybackArtwork: PlaybackArtworkProviding {
    private var nextURL: URL?
    private var continuation: CheckedContinuation<NSImage?, Never>?
    var isWaiting: Bool { continuation != nil }

    init(holdingNext url: URL) { nextURL = url }

    @MainActor func artwork(for url: URL) async -> NSImage? {
        guard nextURL == url else { return nil }
        nextURL = nil
        return await withCheckedContinuation { continuation = $0 }
    }

    func invalidate(url: URL) async {}

    func release(with image: NSImage? = nil) {
        continuation?.resume(returning: image)
        continuation = nil
    }
}

@MainActor
final class RecordingPlaybackEffects: PlaybackEffects {
    enum Event: Equatable {
        case seek(TimeInterval), playing(Bool), commandsReady, commandsDisabled, nowPlaying(UUID), cleared, dock(Bool)
    }
    private(set) var events: [Event] = []
    func handleSeek(to time: TimeInterval) { events.append(.seek(time)) }
    func handlePlaybackStateChanged(isPlaying: Bool, currentTimeProvider: @escaping () -> TimeInterval) { events.append(.playing(isPlaying)) }
    private(set) var handlers: PlaybackCommandHandlers?
    func ensureRemoteCommandsReady(handlers: PlaybackCommandHandlers) {
        self.handlers = handlers
        events.append(.commandsReady)
    }
    func disableRemoteCommands() { events.append(.commandsDisabled) }
    func updateNowPlayingInfo(track: AudioTrack, artwork: NSImage?, currentTime: TimeInterval, duration: TimeInterval, isPlaying: Bool) {
        events.append(.nowPlaying(track.id))
    }
    func clearNowPlayingInfo() { events.append(.cleared) }
    func updateDockIcon(_ artwork: NSImage?) { events.append(.dock(artwork != nil)) }
}

// MARK: - Sample Data Builders

extension SDTrack {
    /// 快速创建测试用的歌曲
    static func makeSample(
        title: String = "Test Song",
        artist: String? = "Test Artist",
        albumTitle: String? = nil,
        urlString: String = "file:///test.mp3",
        duration: TimeInterval = 180.0
    ) -> SDTrack {
        SDTrack(
            title: title,
            artist: artist,
            albumTitle: albumTitle,
            duration: duration,
            urlString: urlString,
            codec: "FLAC",
            bitrate: 1411,
            sampleRate: 44100,
            bitDepth: 16,
            channels: 2
        )
    }
}

extension SDStatistics {
    /// 快速创建测试统计数据
    static func makeSample(
        dateString: String,
        playCount: Int = 1
    ) -> SDStatistics {
        SDStatistics(
            dateString: dateString,
            playCount: playCount
        )
    }
}

extension SDAlbum {
    /// 快速创建测试专辑
    static func makeSample(
        name: String = "Test Album",
        folderURLString: String? = "file:///test/album",
        displayOrder: Int = 0
    ) -> SDAlbum {
        SDAlbum(
            name: name,
            folderURLString: folderURLString,
            displayOrder: displayOrder
        )
    }
}
