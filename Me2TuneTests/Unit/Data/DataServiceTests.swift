//
//  DataServiceTests.swift
//  Me2TuneTests
//
//  【Level 2】DataService 单元测试 - 验证数据访问层功能
//

import Foundation
import SwiftData
import Testing
@testable import Me2Tune

@MainActor
@Suite("DataService 单元测试")
struct DataServiceTests {
    @Test("重置正常曲库后重新打开，歌曲、专辑和统计均已清空")
    func resetPersistentStore() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Me2Tune.store")
        do {
            let service = DataService(storeURL: url)
            try #require(!service.isMigrationFailed)
            service.insert(SDTrack.makeSample())
            service.insert(SDAlbum.makeSample())
            service.insert(SDStatistics.makeSample(dateString: "2026-01-01"))
            try service.save()
            try service.resetDatabase()
        }
        let reopened = DataService(storeURL: url)
        try #require(!reopened.isMigrationFailed)
        #expect(try reopened.fetchCount(FetchDescriptor<SDTrack>()) == 0)
        #expect(try reopened.fetchCount(FetchDescriptor<SDAlbum>()) == 0)
        #expect(try reopened.fetchCount(FetchDescriptor<SDStatistics>()) == 0)
    }

    @Test("重置打不开的磁盘库时保留原件和附属文件，不移动标签回执")
    func resetFailedStore() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let url = directory.appending(path: "Me2Tune.store")
        let original = Data("Unreadable SQLite store".utf8)
        try original.write(to: url)
        let service = DataService(storeURL: url)
        try #require(service.isMigrationFailed)
        #expect(try Data(contentsOf: url) == original)
        let receipt = directory.appending(path: "TagEditing/pending.json")
        try manager.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: receipt)
        for suffix in ["-wal", "-shm"] {
            try Data(suffix.utf8).write(to: directory.appending(path: "Me2Tune.store" + suffix))
        }

        try service.resetDatabase()

        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let backup = try #require(files.first { $0.lastPathComponent.hasPrefix("Recovery-") })
        for suffix in ["", "-wal", "-shm"] {
            let name = "Me2Tune.store" + suffix
            #expect(!manager.fileExists(atPath: directory.appending(path: name).path))
            #expect(try Data(contentsOf: backup.appending(path: name)) == (suffix.isEmpty ? original : Data(suffix.utf8)))
        }
        #expect(try Data(contentsOf: receipt) == original)
        #expect(!DataService(storeURL: url).isMigrationFailed)
    }

    @Test("无法访问曲库目录时，重置必须向调用方报告失败")
    func resetFailure() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let service = DataService(storeURL: file.appending(path: "Me2Tune.store"))
        try #require(service.isMigrationFailed)
        #expect(throws: CocoaError.self) { try service.resetDatabase() }
    }

    @Test("概览合并专辑和播放列表，去重共享歌曲并保留无艺术家的曲目")
    func overviewUsesLoadedLibrary() async throws {
        let data = try createTestDataService()
        let first = SDAlbum.makeSample()
        let second = SDAlbum.makeSample(folderURLString: nil, displayOrder: 1)
        let shared = SDTrack.makeSample(artist: "A")
        let albumOnly = SDTrack.makeSample(artist: nil, urlString: "file:///album.mp3")
        let playlistOnly = SDTrack.makeSample(artist: "B", urlString: "file:///playlist.mp3")
        shared.isInPlaylist = true
        playlistOnly.isInPlaylist = true
        data.insert(first)
        data.insert(second)
        for track in [shared, albumOnly, playlistOnly] { data.insert(track) }
        data.insert(SDAlbumTrackEntry(trackOrder: 0, album: first, track: shared))
        data.insert(SDAlbumTrackEntry(trackOrder: 1, album: first, track: albumOnly))
        data.insert(SDAlbumTrackEntry(trackOrder: 0, album: second, track: shared))
        try data.save()

        let playlist = PlaylistManager(dataService: data)
        let collection = CollectionManager(dataService: data)
        collection.populateWithSingleAlbum(first.toAlbum())
        #expect(LoadedLibrary(collection: collection, playlist: playlist) == nil)
        await collection.ensureLoaded()

        let loaded = try #require(LoadedLibrary(collection: collection, playlist: playlist))
        #expect(try loaded.artistCount(matchingTracks: 3, albums: 2) == 2)
        let overview = try await data.fetchLibraryOverview(using: loaded)
        #expect(overview.totalTracks == 3)
        #expect(overview.totalAlbums == 2)
        #expect(overview.uniqueArtists == 2)

        shared.artist = "B"
        try data.save()
        playlist.refreshTrackMetadata(shared.toAudioTrack())
        let conflicting = try #require(LoadedLibrary(collection: collection, playlist: playlist))
        #expect(try conflicting.artistCount(matchingTracks: 3, albums: 2) == nil)
        #expect(try await data.fetchLibraryOverview(using: conflicting).uniqueArtists == 1)

        collection.refreshTrackMetadata(shared.toAudioTrack())
        let updated = try #require(LoadedLibrary(collection: collection, playlist: playlist))
        #expect(try updated.artistCount(matchingTracks: 3, albums: 2) == 1)
    }

    @Test("概览在播放列表读取失败或内存未覆盖全部记录时仍按数据库统计")
    func overviewFallsBackToStore() async throws {
        let data = try createTestDataService()
        let collection = CollectionManager(dataService: data)
        await collection.ensureLoaded()
        let failed = PlaylistManager(dataService: FailedPlaylistRead(base: data))
        #expect(LoadedLibrary(collection: collection, playlist: failed) == nil)

        let playlist = PlaylistManager(dataService: data)
        let loaded = try #require(LoadedLibrary(collection: collection, playlist: playlist))
        #expect(try loaded.artistCount(matchingTracks: 0, albums: 0) == 0)
        #expect(try loaded.artistCount(matchingTracks: 0, albums: 1) == nil)

        data.insert(SDTrack.makeSample(artist: "Unlisted"))
        try data.save()
        let overview = try await data.fetchLibraryOverview(using: loaded)
        #expect(overview.totalTracks == 1)
        #expect(overview.totalAlbums == 0)
        #expect(overview.uniqueArtists == 1)
    }

    private struct FailedPlaylistRead: TestDataServiceProxy {
        let base: DataService
        func fetchPlaylistTracks() throws(AppError) -> [SDTrack] {
            throw .persistenceFailed("read playlist")
        }
    }

    @Test("批量 URL 查询跨批次并包含已保存与未保存模型")
    func testFindTracksByURLsSQLite() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try createSQLiteTestDataService(at: directory.appendingPathComponent("test.store"))
        let saved = (0..<260).map { SDTrack.makeSample(urlString: "file:///batch/\($0).mp3") }
        for track in saved { service.insert(track) }
        try service.save()
        saved[0].title = "Unsaved edit"
        let pending = SDTrack.makeSample(urlString: "file:///batch/pending.mp3")
        service.insert(pending)

        #expect(try service.findTracks(byURLs: []).isEmpty)
        #expect(try service.findTracks(byURLs: ["file:///missing.mp3"]).isEmpty)
        let requested = saved.map(\.urlString) + [pending.urlString, saved[0].urlString, "file:///missing.mp3"]
        let found = try service.findTracks(byURLs: requested)
        #expect(found.count == 261)
        for track in saved { #expect(found[track.urlString] === track) }
        #expect(found[pending.urlString] === pending)
        #expect(found[saved[0].urlString]?.title == "Unsaved edit")
    }
    
    // MARK: - Track 操作测试
    
    @Test("插入和查询 Track")
    func testInsertAndFindTrack() throws {
        // Arrange
        let dataService = try createTestDataService()
        let track = SDTrack.makeSample(
            title: "Test Track",
            urlString: "file:///music/test.flac"
        )
        
        // Act
        dataService.insert(track)
        try dataService.save()
        
        // Assert
        let found = dataService.findTrack(byURL: "file:///music/test.flac")
        #expect(found != nil)
        #expect(found?.title == "Test Track")
    }
    
    @Test("通过 UUID 查找 Track")
    func testFindTrackByStableId() throws {
        // Arrange
        let dataService = try createTestDataService()
        let track = SDTrack.makeSample()
        dataService.insert(track)
        try dataService.save()
        
        // Act
        let found = dataService.findTrack(byStableId: track.stableId)
        
        // Assert
        #expect(found != nil)
        #expect(found?.stableId == track.stableId)
    }
    
    @Test("查询播放列表轨道")
    func testFetchPlaylistTracks() throws {
        // Arrange
        let dataService = try createTestDataService()
        
        let track1 = SDTrack.makeSample(title: "Track 1", urlString: "file:///1.mp3")
        track1.isInPlaylist = true
        track1.playlistOrder = 0
        
        let track2 = SDTrack.makeSample(title: "Track 2", urlString: "file:///2.mp3")
        track2.isInPlaylist = true
        track2.playlistOrder = 1
        
        let track3 = SDTrack.makeSample(title: "Track 3", urlString: "file:///3.mp3")
        track3.isInPlaylist = false
        
        dataService.insert(track1)
        dataService.insert(track2)
        dataService.insert(track3)
        try dataService.save()
        
        // Act
        let playlistTracks = try dataService.fetchPlaylistTracks()
        
        // Assert
        #expect(playlistTracks.count == 2)
        #expect(playlistTracks[0].title == "Track 1")
        #expect(playlistTracks[1].title == "Track 2")
    }
    
    @Test("重新读取超过两万首的播放列表，末首和总数与存储一致")
    func playlistBeyondTwentyThousand() throws {
        let data = try createTestDataService()
        let count = 20_001
        for index in 0..<count {
            let track = SDTrack.makeSample(urlString: "file:///large/\(index).flac")
            track.isInPlaylist = true
            track.playlistOrder = index
            data.insert(track)
        }
        try data.save()

        let reader = DataService(context: ModelContext(data.modelContainer))
        let tracks = try reader.fetchPlaylistTracks()
        #expect(tracks.count == count)
        #expect(tracks.last?.playlistOrder == count - 1)
    }

    @Test("统计播放列表歌曲数量")
    func testPlaylistTrackCount() throws {
        // Arrange
        let dataService = try createTestDataService()
        
        for i in 0..<5 {
            let track = SDTrack.makeSample(urlString: "file:///\(i).mp3")
            track.isInPlaylist = i < 3
            dataService.insert(track)
        }
        try dataService.save()
        
        // Act
        let count = try dataService.playlistTrackCount()
        
        // Assert
        #expect(count == 3)
    }
    
    // MARK: - Album 操作测试
    
    @Test("插入和查询 Album")
    func testInsertAndFindAlbum() throws {
        // Arrange
        let dataService = try createTestDataService()
        let album = SDAlbum.makeSample(
            name: "Test Album",
            folderURLString: "file:///music/album"
        )
        
        // Act
        dataService.insert(album)
        try dataService.save()
        
        // Assert
        let found = dataService.findAlbum(byFolderURL: "file:///music/album")
        #expect(found != nil)
        #expect(found?.name == "Test Album")
    }
    
    @Test("查询所有专辑")
    func testFetchAlbums() throws {
        // Arrange
        let dataService = try createTestDataService()
        
        let album1 = SDAlbum.makeSample(name: "Album A", displayOrder: 1)
        let album2 = SDAlbum.makeSample(name: "Album B", folderURLString: "file:///test/album2", displayOrder: 0)
        
        dataService.insert(album1)
        dataService.insert(album2)
        try dataService.save()
        
        // Act
        let albums = try dataService.fetchAlbums()
        
        // Assert
        #expect(albums.count == 2)
        // 验证按 displayOrder 排序
        #expect(albums[0].name == "Album B")
        #expect(albums[1].name == "Album A")
    }
    
    @Test("统计专辑数量")
    func testAlbumCount() throws {
        // Arrange
        let dataService = try createTestDataService()
        
        for i in 0..<3 {
            dataService.insert(SDAlbum.makeSample(
                name: "Album \(i)",
                folderURLString: "file:///test/album\(i)"
            ))
        }
        try dataService.save()
        
        // Act
        let count = try dataService.albumCount()
        
        // Assert
        #expect(count == 3)
    }

    @Test("V1 升级到 V2 后保留媒体库数据")
    func testMigrateV1ToV2KeepsLibraryData() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Me2TuneMigration-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directoryURL.appendingPathComponent("Me2Tune.store")

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        // Step 1: 建立 V1 store 并写入样本数据
        do {
            let v1Schema = Schema(Me2TuneSchemaV1.models)
            let v1Config = ModelConfiguration(schema: v1Schema, url: storeURL)
            let v1Container = try ModelContainer(for: v1Schema, configurations: [v1Config])
            let context = v1Container.mainContext

            let track = SDTrack.makeSample(title: "Legacy Track", urlString: "file:///legacy/track.mp3")
            track.isInPlaylist = true
            track.playlistOrder = 0
            context.insert(track)

            let album = SDAlbum.makeSample(name: "Legacy Album", folderURLString: "file:///legacy/album")
            context.insert(album)
            context.insert(SDAlbumTrackEntry(trackOrder: 0, album: album, track: track))

            let legacyState = SDPlaybackState()
            legacyState.playingSourceType = SDPlaybackState.sourcePlaylist
            legacyState.playlistCurrentIndex = 0
            context.insert(legacyState)

            try context.save()
        }

        // Step 2: 用 V2 + migration plan 打开同一 store，验证核心媒体数据仍可读取
        do {
            let v2Schema = Schema(Me2TuneSchemaV2.models)
            let v2Config = ModelConfiguration(schema: v2Schema, url: storeURL)
            let v2Container = try ModelContainer(
                for: v2Schema,
                migrationPlan: Me2TuneMigrationPlan.self,
                configurations: [v2Config]
            )
            let migratedService = DataService(modelContainer: v2Container)

            let tracks = try migratedService.fetchPlaylistTracks()
            #expect(tracks.count == 1)
            #expect(tracks.first?.title == "Legacy Track")

            let albums = try migratedService.fetchAlbums()
            #expect(albums.count == 1)
            #expect(albums.first?.name == "Legacy Album")
        }
    }
    
    // MARK: - Generic CRUD 测试
    
    @Test("删除模型")
    func testDeleteModel() throws {
        // Arrange
        let dataService = try createTestDataService()
        let track = SDTrack.makeSample()
        dataService.insert(track)
        try dataService.save()
        
        // Act
        dataService.delete(track)
        try dataService.save()
        
        // Assert
        let descriptor = FetchDescriptor<SDTrack>()
        let tracks = try dataService.fetch(descriptor)
        #expect(tracks.isEmpty)
    }
    
    @Test("查询计数")
    func testFetchCount() throws {
        // Arrange
        let dataService = try createTestDataService()
        
        for i in 0..<10 {
            dataService.insert(SDTrack.makeSample(urlString: "file:///\(i).mp3"))
        }
        try dataService.save()
        
        // Act
        let descriptor = FetchDescriptor<SDTrack>()
        let count = try dataService.fetchCount(descriptor)
        
        // Assert
        #expect(count == 10)
    }
}
