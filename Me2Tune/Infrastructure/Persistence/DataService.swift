//
//  DataService.swift
//  Me2Tune
//
//  SwiftData 数据服务 - ModelContainer 配置 + 通用 CRUD 操作
//

import Foundation
import OSLog
import SwiftData

private let logger = Logger.persistence

@MainActor
final class DataService: DataServiceProtocol {
    // MARK: - Singleton

    static let shared = DataService(storeURL: URL.applicationSupportDirectory.appending(path: "Me2Tune/Me2Tune.store"))

    // MARK: - Migration Telemetry

    private static let currentSchemaVersion = "2.0.0"
    private static let migrationFromSchemaVersion = "1.0.0"
    private static let migrationToSchemaVersion = "2.0.0"

    // MARK: - Properties

    let modelContainer: ModelContainer
    private let failedStoreURL: URL?
    var isMigrationFailed: Bool { failedStoreURL != nil }

    let modelContext: ModelContext

    // MARK: - Initialization

    /// 公开初始化器 - 用于测试时注入自定义 ModelContainer
    convenience init(modelContainer: ModelContainer) {
        self.init(context: modelContainer.mainContext)
    }

    init(context: ModelContext, failedStoreURL: URL? = nil) {
        self.modelContext = context
        self.modelContainer = context.container
        self.failedStoreURL = failedStoreURL
    }

    /// 便利初始化器 - 用于生产环境
    convenience init(storeURL: URL) {
        let schema = Schema(Me2TuneSchemaV2.models)
        let config = ModelConfiguration(schema: schema, url: storeURL)

        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // 优先按当前 Schema 直接打开，避免每次启动都触发迁移校验路径。
            // 仅在旧库无法直接打开时，回退到带 migration plan 的升级流程。
            let container: ModelContainer
            do {
                container = try ModelContainer(for: schema, configurations: [config])
                logger.info(
                    "DataService open path=direct schema=\(Self.currentSchemaVersion)"
                )
            } catch {
                logger.notice(
                    "DataService open path=direct_failed schema=\(Self.currentSchemaVersion) migrateFrom=\(Self.migrationFromSchemaVersion) migrateTo=\(Self.migrationToSchemaVersion) error=\(error)"
                )
                container = try ModelContainer(
                    for: schema,
                    migrationPlan: Me2TuneMigrationPlan.self,
                    configurations: [config]
                )
                logger.notice(
                    "DataService open path=migration schemaBefore=\(Self.migrationFromSchemaVersion) schemaAfter=\(Self.migrationToSchemaVersion)"
                )
            }
            container.mainContext.autosaveEnabled = true
            logger.info("✅ DataService initialized - store: \(storeURL.path)")
            self.init(modelContainer: container)
        } catch {
            logger.critical("❌ Migration failed, falling back to in-memory store: \(error)")
            let memConfig = ModelConfiguration(isStoredInMemoryOnly: true)
            // 内存容器初始化不应失败，force-try 可接受
            let fallback = try! ModelContainer(for: schema, configurations: [memConfig])
            self.init(context: fallback.mainContext, failedStoreURL: storeURL)
        }
    }

    func resetDatabase() throws {
        guard let store = failedStoreURL else {
            try modelContainer.erase()
            return
        }

        // The fallback container is in memory. Preserve the unopened SQLite files together.
        let manager = FileManager.default
        let directory = store.deletingLastPathComponent()
        let name = store.lastPathComponent
        let names = [name, name + "-wal", name + "-shm"]
        let backup = directory.appending(path: "Recovery-\(UUID())", directoryHint: .isDirectory)
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { names.contains($0.lastPathComponent) }
        guard !files.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        try manager.createDirectory(at: backup, withIntermediateDirectories: false)
        for file in files {
            try manager.copyItem(at: file, to: backup.appending(path: file.lastPathComponent))
        }
        for file in files { try manager.removeItem(at: file) }
        logger.notice("Archived unreadable database at \(backup.path)")
    }

    // MARK: - Generic CRUD

    func insert(_ model: some PersistentModel) {
        modelContext.insert(model)
    }

    func delete(_ model: some PersistentModel) {
        modelContext.delete(model)
    }

    func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws(AppError) -> [T] {
        do {
            return try modelContext.fetch(descriptor)
        } catch {
            throw AppError.swiftDataFailed(underlying: error)
        }
    }

    func fetchCount(_ descriptor: FetchDescriptor<some PersistentModel>) throws(AppError) -> Int {
        do {
            return try modelContext.fetchCount(descriptor)
        } catch {
            throw AppError.swiftDataFailed(underlying: error)
        }
    }

    func save() throws(AppError) {
        do {
            try modelContext.save()
        } catch {
            throw AppError.swiftDataFailed(underlying: error)
        }
    }

    func fetchLibraryOverview() async throws -> LibraryOverview {
        try await fetchLibraryOverview(using: nil)
    }

    func fetchLibraryOverview(using loaded: LoadedLibrary?) async throws -> LibraryOverview {
        try await LibrarySnapshotReader.overview(in: modelContainer, loaded: loaded)
    }

    // MARK: - Track Operations

    func findTrack(byURL urlString: String) -> SDTrack? {
        var descriptor = FetchDescriptor<SDTrack>(
            predicate: #Predicate { $0.urlString == urlString }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func findTrack(byStableId id: UUID) -> SDTrack? {
        var descriptor = FetchDescriptor<SDTrack>(
            predicate: #Predicate { $0.stableId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func fetchPlaylistTracks() throws(AppError) -> [SDTrack] {
        let descriptor = FetchDescriptor<SDTrack>(
            predicate: #Predicate { $0.isInPlaylist == true },
            sortBy: [SortDescriptor(\.playlistOrder), SortDescriptor(\.stableId)]
        )
        do {
            return try modelContext.fetch(descriptor)
        } catch {
            throw AppError.swiftDataFailed(underlying: error)
        }
    }

    func playlistTrackCount() throws(AppError) -> Int {
        let descriptor = FetchDescriptor<SDTrack>(
            predicate: #Predicate { $0.isInPlaylist == true }
        )
        do {
            return try modelContext.fetchCount(descriptor)
        } catch {
            throw AppError.swiftDataFailed(underlying: error)
        }
    }

    // MARK: - Album Operations

    func fetchAlbums() throws(AppError) -> [SDAlbum] {
        try fetch(LibrarySnapshotReader.orderedAlbums)
    }

    func findAlbum(byFolderURL urlString: String) -> SDAlbum? {
        var descriptor = FetchDescriptor<SDAlbum>(
            predicate: #Predicate { $0.folderURLString == urlString }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func findAlbum(byStableId id: UUID) -> SDAlbum? {
        var descriptor = FetchDescriptor<SDAlbum>(
            predicate: #Predicate { $0.stableId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func albumCount() throws(AppError) -> Int {
        let descriptor = FetchDescriptor<SDAlbum>(predicate: nil as Predicate<SDAlbum>?)
        do {
            return try modelContext.fetchCount(descriptor)
        } catch {
            throw AppError.swiftDataFailed(underlying: error)
        }
    }
}
