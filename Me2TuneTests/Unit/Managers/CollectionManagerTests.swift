//
//  CollectionManagerTests.swift
//  Me2TuneTests
//
//  CollectionManager 单元测试 - 验证专辑收藏管理功能
//

import Foundation
import SwiftData
import Testing
@testable import Me2Tune

@MainActor
@Suite("CollectionManager 单元测试")
struct CollectionManagerTests {
    
    // MARK: - Setup Helpers
    
    private func setup() throws -> (CollectionManager, DataService) {
        let dataService = try createTestDataService()
        let manager = CollectionManager(dataService: dataService)
        return (manager, dataService)
    }
    
    private func setupWithAlbums(count: Int) throws -> (CollectionManager, DataService, [SDAlbum]) {
        let dataService = try createTestDataService()
        var albums: [SDAlbum] = []
        
        for i in 0..<count {
            let album = SDAlbum.makeSample(
                name: "Album \(i)",
                folderURLString: "file:///test/album\(i)",
                displayOrder: i
            )
            dataService.insert(album)
            albums.append(album)
        }
        try dataService.save()
        
        let manager = CollectionManager(dataService: dataService)
        return (manager, dataService, albums)
    }
    
    // MARK: - 基础测试
    
    @Test("初始化")
    func testInit() throws {
        let (manager, _) = try setup()
        #expect(manager.albums.isEmpty)
        #expect(manager.albumCount == 0)
        #expect(!manager.isLoaded)
        #expect(!manager.isLoading)
    }
    
    @Test("计算属性 - albumCount")
    func testAlbumCount() async throws {
        let (manager, dataService) = try setup()
        
        // 初始为空
        #expect(manager.albumCount == 0)
        
        // 手动添加到数据库并加载
        let album1 = SDAlbum.makeSample(name: "Album 1", displayOrder: 0)
        let album2 = SDAlbum.makeSample(name: "Album 2", folderURLString: "file:///test/album2", displayOrder: 1)
        dataService.insert(album1)
        dataService.insert(album2)
        try dataService.save()
        
        // 重新创建 manager 以加载数据
        let manager2 = CollectionManager(dataService: dataService)
        await manager2.ensureLoaded()
        #expect(manager2.albumCount == 2)
    }
    
    // MARK: - 延迟加载测试
    
    @Test("延迟加载 - scheduleDelayedLoad")
    func testScheduleDelayedLoad() async throws {
        let (manager, dataService) = try setup()
        
        // 创建测试数据
        let album = SDAlbum.makeSample(name: "Test Album")
        dataService.insert(album)
        try dataService.save()
        
        // 调度延迟加载
        manager.scheduleDelayedLoad(delay: 0.1)
        #expect(!manager.isLoaded)
        
        // 使用轮询等待加载完成（最多等待 1 秒）
        var attempts = 0
        while !manager.isLoaded && attempts < 20 {
            try await Task.sleep(for: .milliseconds(50))
            attempts += 1
        }
        
        #expect(manager.isLoaded, "Manager should be loaded after delay")
        #expect(manager.albumCount == 1, "Should have loaded 1 album")
    }
    
    @Test("延迟加载 - 避免重复调度")
    func testScheduleDelayedLoadIdempotent() async throws {
        let (manager, _) = try setup()
        
        // 第一次调度
        manager.scheduleDelayedLoad(delay: 0.5)
        
        // 第二次调度应该被忽略
        manager.scheduleDelayedLoad(delay: 0.5)
        
        // 等待一段时间后取消
        try await Task.sleep(for: .seconds(0.1))
        
        // ensureLoaded 应该能取消延迟任务
        await manager.ensureLoaded()
        #expect(manager.isLoaded)
    }
    
    @Test("立即加载 - ensureLoaded")
    func testEnsureLoaded() async throws {
        let (manager, dataService) = try setup()
        
        let album1 = SDAlbum.makeSample(name: "Album 1", displayOrder: 0)
        let album2 = SDAlbum.makeSample(name: "Album 2", folderURLString: "file:///test/album2", displayOrder: 1)
        dataService.insert(album1)
        dataService.insert(album2)
        try dataService.save()
        
        #expect(!manager.isLoaded)
        
        await manager.ensureLoaded()
        
        #expect(manager.isLoaded)
        #expect(!manager.isLoading)
        #expect(manager.albumCount == 2)
    }
    
    @Test("批量读取保留空专辑及共享曲目在各专辑中的顺序")
    func sharedTracksInAlbumSnapshot() async throws {
        let (manager, data, albums) = try setupWithAlbums(count: 3)
        let first = SDTrack.makeSample(title: "First", urlString: "file:///first.flac")
        let second = SDTrack.makeSample(title: "Second", urlString: "file:///second.flac")
        first.isInPlaylist = true
        first.playlistOrder = 0
        first.bookmark = Data([1, 2, 3])
        data.insert(first)
        data.insert(second)
        for (album, tracks) in [(albums[0], [first, second]), (albums[2], [second, first])] {
            for (index, track) in tracks.enumerated() {
                data.insert(SDAlbumTrackEntry(trackOrder: index, album: album, track: track))
            }
        }
        try data.save()

        await manager.ensureLoaded()
        #expect(manager.albums.map(\.id) == albums.map(\.stableId))
        #expect(manager.albums.map { $0.tracks.map(\.id) } == [
            [first.stableId, second.stableId], [], [second.stableId, first.stableId]
        ])
        let restored = try #require(manager.albums.last?.tracks.last)
        #expect(restored.title == first.title)
        #expect(restored.bookmark == first.bookmark)
        #expect(restored.format.codec == first.codec)
    }

    @Test("立即加载 - 幂等性")
    func testEnsureLoadedIdempotent() async throws {
        let (manager, _) = try setup()
        
        await manager.ensureLoaded()
        #expect(manager.isLoaded)
        
        // 第二次调用应该立即返回
        await manager.ensureLoaded()
        #expect(manager.isLoaded)
    }
    
    @Test("导入与启动预读共用一次读取，保留已有专辑和新增专辑")
    func importDuringLoad() async throws {
        let (_, data, _) = try setupWithAlbums(count: 1)
        let store = LibraryStore(dataService: data)
        let gate = SuspensionGate()
        var reads = 0
        let manager = CollectionManager(libraryStore: store) {
            reads += 1
            let snapshot = try await store.albums()
            if reads == 1 { await gate.suspend() }
            return snapshot
        }
        manager.scheduleDelayedLoad(delay: 0)
        await gate.waitUntilStarted()
        #expect(manager.isLoading)
        Task { gate.finish() }
        _ = try await manager.addAlbumFromPlaylist(name: "Added", tracks: [SDTrack.makeSample().toAudioTrack()])
        #expect(reads == 1)
        #expect(manager.albums.map(\.name) == ["Album 0", "Added"])
        #expect(manager.isLoaded && !manager.isLoading)
    }

    enum ChangeDuringLoad: CaseIterable { case rename, remove, clear, editTags }

    @Test("读取期间修改收藏或标签，搜索可见已提交的最新内容", arguments: ChangeDuringLoad.allCases)
    func writeDuringLoad(change: ChangeDuringLoad) async throws {
        let (_, data, albums) = try setupWithAlbums(count: 2)
        let track = SDTrack.makeSample()
        data.insert(track)
        data.insert(SDAlbumTrackEntry(trackOrder: 0, album: albums[1], track: track))
        try data.save()
        let store = LibraryStore(dataService: data)
        let gate = SuspensionGate()
        var first = true
        let manager = CollectionManager(libraryStore: store) {
            let snapshot = try await store.albums()
            if first {
                first = false
                await gate.suspend()
            }
            return snapshot
        }
        manager.populateWithSingleAlbum(albums[0].toAlbum())
        let load = Task { await manager.ensureLoaded() }
        await gate.waitUntilStarted()
        switch change {
        case .rename:
            try manager.renameAlbum(id: albums[0].stableId, newName: "Renamed")
        case .remove:
            try manager.removeAlbum(id: albums[0].stableId)
        case .clear:
            try manager.clearAllAlbums()
        case .editTags:
            track.title = "Updated"
            try data.save()
            manager.refreshTrackMetadata(track.toAudioTrack())
        }
        gate.finish()
        await load.value
        #expect(manager.isLoaded)
        let saved = try await store.albums()
        #expect(manager.albums.map(\.name) == saved.map(\.name))
        if change == .editTags {
            let search = SearchEngine(searchData: .init(playlist: [], albums: manager.albums))
            let results = try await search.search(query: "updated")
            #expect(results.map(\.title) == ["Updated"])
        }
    }

    @Test("读取失败保留恢复播放的专辑，下次打开可以重试")
    func retryAfterLoadFailure() async throws {
        let (_, data, albums) = try setupWithAlbums(count: 2)
        let store = LibraryStore(dataService: data)
        var fail = true
        let manager = CollectionManager(libraryStore: store) {
            if fail {
                fail = false
                throw AppError.persistenceFailed("read")
            }
            return try await store.albums()
        }
        manager.populateWithSingleAlbum(albums[1].toAlbum())
        await manager.ensureLoaded()
        #expect(!manager.isLoaded && manager.loadError != nil)
        #expect(manager.albums.map(\.id) == [albums[1].stableId])
        await manager.ensureLoaded()
        #expect(manager.isLoaded && manager.loadError == nil)
        #expect(manager.albums.map(\.id) == albums.map(\.stableId))
    }

    @Test("单专辑预填充 - populateWithSingleAlbum")
    func testPopulateWithSingleAlbum() throws {
        let (manager, _) = try setup()
        
        let track = AudioTrack(
            id: UUID(),
            url: URL(string: "file:///test.mp3")!,
            title: "Test Track",
            artist: nil,
            albumTitle: nil,
            duration: 180,
            format: .unknown,
            bookmark: nil
        )
        let album = Album(
            id: UUID(),
            name: "Single Album",
            folderURL: nil,
            tracks: [track]
        )
        
        manager.populateWithSingleAlbum(album)
        
        #expect(manager.albumCount == 1)
        #expect(manager.albums.first?.name == "Single Album")
        
        // 重复添加应该被忽略
        manager.populateWithSingleAlbum(album)
        #expect(manager.albumCount == 1)
    }
    
    @Test("单专辑预填充 - 已加载后忽略")
    func testPopulateWithSingleAlbumAfterLoaded() async throws {
        let (manager, _) = try setup()
        
        await manager.ensureLoaded()
        
        let track = AudioTrack(
            id: UUID(),
            url: URL(string: "file:///test.mp3")!,
            title: "Test Track",
            artist: nil,
            albumTitle: nil,
            duration: 180,
            format: .unknown,
            bookmark: nil
        )
        let album = Album(
            id: UUID(),
            name: "Should Be Ignored",
            folderURL: nil,
            tracks: [track]
        )
        
        manager.populateWithSingleAlbum(album)
        
        // 已加载后应该忽略
        #expect(manager.albumCount == 0)
    }
    
    // MARK: - 单专辑加载测试
    
    @Test("加载单专辑 - 缓存命中")
    func testLoadSingleAlbumFromCache() async throws {
        let (manager, dataService) = try setup()
        
        let album = SDAlbum.makeSample(name: "Cached Album")
        dataService.insert(album)
        try dataService.save()
        
        await manager.ensureLoaded()
        
        let loaded = await manager.loadSingleAlbum(id: album.stableId)
        #expect(loaded != nil)
        #expect(loaded?.name == "Cached Album")
    }
    
    @Test("加载单专辑 - 索引命中")
    func testLoadSingleAlbumFromIndex() async throws {
        let dataService = try createTestDataService()
        
        let album = SDAlbum.makeSample(name: "Indexed Album")
        dataService.insert(album)
        try dataService.save()
        
        // 先加载一次建立索引
        let manager1 = CollectionManager(dataService: dataService)
        await manager1.ensureLoaded()
        
        // 用新的 manager 实例（内存为空但索引已建立）
        let manager2 = CollectionManager(dataService: dataService)
        await manager2.ensureLoaded()
        
        let loaded = await manager2.loadSingleAlbum(id: album.stableId)
        #expect(loaded != nil)
        #expect(loaded?.name == "Indexed Album")
    }
    
    @Test("加载单专辑 - 数据库查询")
    func testLoadSingleAlbumFromDatabase() async throws {
        let (manager, dataService) = try setup()
        
        let album = SDAlbum.makeSample(name: "DB Album")
        dataService.insert(album)
        try dataService.save()
        
        // 不加载，直接查询
        let loaded = await manager.loadSingleAlbum(id: album.stableId)
        #expect(loaded != nil)
        #expect(loaded?.name == "DB Album")
    }
    
    @Test("加载单专辑 - 不存在")
    func testLoadSingleAlbumNotFound() async throws {
        let (manager, _) = try setup()
        
        let randomId = UUID()
        let loaded = await manager.loadSingleAlbum(id: randomId)
        #expect(loaded == nil)
    }
    
    // MARK: - 专辑添加测试
    
    @Test("从播放列表创建专辑")
    func testAddAlbumFromPlaylist() async throws {
        let (manager, dataService) = try setup()
        
        // 创建临时文件
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let file1 = tempDir.appendingPathComponent("song1.mp3")
        let file2 = tempDir.appendingPathComponent("song2.mp3")
        try "dummy".write(to: file1, atomically: true, encoding: .utf8)
        try "dummy".write(to: file2, atomically: true, encoding: .utf8)
        
        let track1 = TrackImportReader.read(file1)
        let track2 = TrackImportReader.read(file2)
        
        let albumId = try await manager.addAlbumFromPlaylist(name: "Playlist Album", tracks: [track1, track2])
        
        #expect(albumId != nil)
        #expect(manager.albumCount == 1)
        #expect(manager.albums.first?.name == "Playlist Album")
        #expect(manager.albums.first?.tracks.count == 2)
        
        // 验证数据库
        let dbAlbums = try dataService.fetchAlbums()
        #expect(dbAlbums.count == 1)
        #expect(dbAlbums.first?.trackEntries.count == 2)
    }
    
    @Test("从播放列表创建专辑 - 空列表")
    func testAddAlbumFromPlaylistEmpty() async throws {
        let (manager, _) = try setup()
        
        let albumId = try await manager.addAlbumFromPlaylist(name: "Empty Album", tracks: [])
        
        #expect(albumId == nil)
        #expect(manager.albumCount == 0)
    }
    
    @Test("从文件夹添加专辑")
    func testAddAlbumFromDirectory() async throws {
        let (manager, _) = try setup()
        
        // 创建测试文件夹
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let file1 = tempDir.appendingPathComponent("track1.mp3")
        let file2 = tempDir.appendingPathComponent("track2.flac")
        try "audio data".write(to: file1, atomically: true, encoding: .utf8)
        try "audio data".write(to: file2, atomically: true, encoding: .utf8)
        
        await manager.addAlbum(from: tempDir)
        
        #expect(manager.albumCount == 1)
        #expect(manager.albums.first?.folderURL?.path == tempDir.path)
    }
    
    @Test("共享文件的专辑曲目沿用曲库 ID，重开库可恢复")
    func sharedTrackRestoresFromFolderAlbum() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("music", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: folder.appendingPathComponent("shared.mp3"))
        let file = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let url = root.appendingPathComponent("library.store")
        let data = try createSQLiteTestDataService(at: url)
        let playlist = PlaylistManager(dataService: data)
        _ = await playlist.addTracks(urls: [file])
        let track = try #require(playlist.track(at: 0))
        let collection = CollectionManager(dataService: data)
        await collection.addAlbum(from: folder)
        let album = try #require(collection.albums.first)
        #expect(album.tracks.first?.id == track.id)
        let suite = "AlbumSession.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaybackSessionStore(defaults: defaults)
        let state = PlaybackStateManager(playlistManager: playlist, collectionManager: collection, sessionStore: store)
        state.switchToAlbum(album, selecting: 0)
        state.saveState(volume: 0.5)
        let reopened = try createSQLiteTestDataService(at: url)
        let freshPlaylist = PlaylistManager(dataService: reopened)
        let freshCollection = CollectionManager(dataService: reopened)
        let restored = PlaybackStateManager(playlistManager: freshPlaylist, collectionManager: freshCollection, sessionStore: store)
        #expect(await restored.restoreState()?.track.id == track.id)
    }

    @Test("批量专辑逐张提交，只读失败保留待改数据并可单独重试")
    func folderImportCommitsEachAlbumIndependently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = root.appendingPathComponent("music", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [library, library.appendingPathComponent("one"), library.appendingPathComponent("two")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("song.mp3"))
        }
        let store = root.appendingPathComponent("test.store")
        let data = try createSQLiteTestDataService(at: store)
        let unrelated = SDAlbum.makeSample(name: "Original")
        data.insert(unrelated)
        try data.save()
        unrelated.name = "Pending"
        let mixed = MixedAlbumStore(base: data, readOnly: try createSQLiteTestDataService(at: store, allowsSave: false))
        let collection = CollectionManager(dataService: mixed)
        let failures = await collection.addAlbum(from: library)
        #expect(failures.count == 1)
        #expect(collection.albumCount == 3)
        #expect(!collection.albums.contains { $0.folderURL == failures.first?.folder })
        #expect(unrelated.name == "Pending" && data.modelContext.hasChanges)
        let fresh = try createSQLiteTestDataService(at: store)
        #expect(try fresh.albumCount() == 3)
        #expect(fresh.findAlbum(byStableId: unrelated.stableId)?.name == "Original")
        let retry = await collection.addAlbum(from: library)
        #expect(retry.isEmpty)
        #expect(try fresh.albumCount() == 4)
        #expect(Set(collection.albums.map(\.id)).count == 4)
    }

    @Test("从音频文件添加专辑")
    func testAddAlbumFromAudioFile() async throws {
        let (manager, _) = try setup()
        
        // 创建单个音频文件
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let audioFile = tempDir.appendingPathComponent("song.mp3")
        try "audio data".write(to: audioFile, atomically: true, encoding: .utf8)
        
        await manager.addAlbum(from: audioFile)
        
        #expect(manager.albumCount == 1)
        #expect(manager.albums.first?.folderURL?.path == tempDir.path)
    }
    
    @Test("递归扫描文件夹")
    func testScanAndAddAlbumsRecursive() async throws {
        let (manager, _) = try setup()
        
        // 创建嵌套文件夹结构
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let subDir1 = tempDir.appendingPathComponent("SubAlbum1", isDirectory: true)
        let subDir2 = tempDir.appendingPathComponent("SubAlbum2", isDirectory: true)
        
        try FileManager.default.createDirectory(at: subDir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subDir2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        // 根目录文件
        let rootFile = tempDir.appendingPathComponent("root.mp3")
        try "audio".write(to: rootFile, atomically: true, encoding: .utf8)
        
        // 子目录文件
        let sub1File = subDir1.appendingPathComponent("sub1.mp3")
        let sub2File = subDir2.appendingPathComponent("sub2.flac")
        try "audio".write(to: sub1File, atomically: true, encoding: .utf8)
        try "audio".write(to: sub2File, atomically: true, encoding: .utf8)
        
        await manager.addAlbum(from: rootFile)
        #expect(manager.albums.map { $0.folderURL?.path } == [tempDir.path])
        #expect(manager.albums.first?.tracks.map { $0.url.lastPathComponent } == [rootFile.lastPathComponent])

        await manager.addAlbum(from: tempDir)

        // 应该创建 3 个专辑（根目录 + 2个子目录）
        #expect(manager.albumCount == 3)
    }
    
    // MARK: - 专辑操作测试
    
    @Test("删除专辑")
    func testRemoveAlbum() async throws {
        let (manager, dataService, albums) = try setupWithAlbums(count: 3)
        
        await manager.ensureLoaded()
        #expect(manager.albumCount == 3)
        
        let albumIdToRemove = albums[1].stableId
        try manager.removeAlbum(id: albumIdToRemove)
        
        #expect(manager.albumCount == 2)
        #expect(!manager.albums.contains { $0.id == albumIdToRemove })
        
        // 验证数据库
        let dbAlbums = try dataService.fetchAlbums()
        #expect(dbAlbums.count == 2)
    }
    
    @Test("删除专辑 - 不存在")
    func testRemoveAlbumNotFound() async throws {
        let (manager, _) = try setup()
        
        await manager.ensureLoaded()
        
        let randomId = UUID()
        try manager.removeAlbum(id: randomId)
        
        #expect(manager.albumCount == 0)
    }
    
    @Test("重命名专辑")
    func testRenameAlbum() async throws {
        let (manager, dataService, albums) = try setupWithAlbums(count: 2)
        
        await manager.ensureLoaded()
        
        let albumId = albums[0].stableId
        try manager.renameAlbum(id: albumId, newName: "Renamed Album")
        
        #expect(manager.albums.first?.name == "Renamed Album")
        
        // 验证数据库
        let dbAlbum = dataService.findAlbum(byStableId: albumId)
        #expect(dbAlbum?.name == "Renamed Album")
    }
    
    @Test("重命名专辑 - 不存在")
    func testRenameAlbumNotFound() async throws {
        let (manager, _) = try setup()
        
        await manager.ensureLoaded()
        
        let randomId = UUID()
        try manager.renameAlbum(id: randomId, newName: "Should Not Crash")
        
        #expect(manager.albumCount == 0)
    }
    
    @Test("移动专辑顺序")
    func testMoveAlbum() async throws {
        let (manager, dataService, _) = try setupWithAlbums(count: 4)
        
        await manager.ensureLoaded()
        
        // 移动第 0 个到第 2 个位置
        try manager.moveAlbum(from: 0, to: 2)
        
        #expect(manager.albums[0].name == "Album 1")
        #expect(manager.albums[1].name == "Album 2")
        #expect(manager.albums[2].name == "Album 0")
        #expect(manager.albums[3].name == "Album 3")
        
        // 验证数据库 displayOrder
        let dbAlbums = try dataService.fetchAlbums()
        #expect(dbAlbums[0].displayOrder == 0)
        #expect(dbAlbums[1].displayOrder == 1)
        #expect(dbAlbums[2].displayOrder == 2)
    }
    
    @Test("旧专辑序号并列和断档时，追加和拖动后的顺序可重开恢复")
    func albumOrderSurvivesLegacyGapsAndTies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("library.store")
        func persistedOrder() throws -> [(id: UUID, order: Int)] {
            let reader = try createSQLiteTestDataService(at: store)
            return try withExtendedLifetime(reader) {
                try reader.fetchAlbums().map { ($0.stableId, $0.displayOrder) }
            }
        }

        let data = try createSQLiteTestDataService(at: store)
        let first = SDAlbum.makeSample(name: "A", displayOrder: 0)
        let tied = ["B", "C"].map { SDAlbum.makeSample(name: $0, displayOrder: 3) }
            .sorted { $0.stableId < $1.stableId }
        let last = SDAlbum.makeSample(name: "D", displayOrder: 7)
        for album in [first, tied[1], tied[0], last] { data.insert(album) }
        try data.save()

        let collection = CollectionManager(dataService: data)
        await collection.ensureLoaded()
        let initialIDs = [first.stableId, tied[0].stableId, tied[1].stableId, last.stableId]
        #expect(collection.albums.map(\.id) == initialIDs)
        #expect(try persistedOrder().map(\.id) == initialIDs)

        try collection.removeAlbum(id: tied[0].stableId)
        let song = SDTrack.makeSample().toAudioTrack()
        let newID = try #require(try await collection.addAlbumFromPlaylist(name: "E", tracks: [song]))
        let appendedIDs = [first.stableId, tied[1].stableId, last.stableId, newID]
        #expect(collection.albums.map(\.id) == appendedIDs)

        let readOnly = try createSQLiteTestDataService(at: store, allowsSave: false)
        let stored = try readOnly.fetchAlbums()
        #expect(stored.map(\.stableId) == appendedIDs)
        #expect(stored.map(\.displayOrder) == [0, 3, 7, 8])
        let readOnlyCollection = CollectionManager(dataService: readOnly)
        await readOnlyCollection.ensureLoaded()
        #expect(throws: AppError.self) { try readOnlyCollection.moveAlbum(from: 3, to: 2) }
        #expect(readOnlyCollection.albums.map(\.id) == appendedIDs)
        #expect(try persistedOrder().map(\.order) == [0, 3, 7, 8])

        try collection.moveAlbum(from: 3, to: 2)
        let movedIDs = [first.stableId, tied[1].stableId, newID, last.stableId]
        #expect(collection.albums.map(\.id) == movedIDs)
        let reopened = try persistedOrder()
        #expect(reopened.map(\.id) == movedIDs)
        #expect(reopened.map(\.order) == [0, 1, 2, 3])
    }

    @Test("移动专辑 - 相同位置")
    func testMoveAlbumSamePosition() async throws {
        let (manager, _, _) = try setupWithAlbums(count: 3)
        
        await manager.ensureLoaded()
        
        let originalOrder = manager.albums.map { $0.name }
        
        try manager.moveAlbum(from: 1, to: 1)
        
        let newOrder = manager.albums.map { $0.name }
        #expect(originalOrder == newOrder)
    }
    
    @Test("移动专辑 - 无效索引")
    func testMoveAlbumInvalidIndex() async throws {
        let (manager, _, _) = try setupWithAlbums(count: 2)
        
        await manager.ensureLoaded()
        
        let originalOrder = manager.albums.map { $0.name }
        
        try manager.moveAlbum(from: 0, to: 10)
        
        let newOrder = manager.albums.map { $0.name }
        #expect(originalOrder == newOrder)
    }
    
    @Test("清空所有专辑")
    func testClearAllAlbums() async throws {
        let (manager, dataService, _) = try setupWithAlbums(count: 5)
        
        await manager.ensureLoaded()
        #expect(manager.albumCount == 5)
        
        try manager.clearAllAlbums()
        
        #expect(manager.albumCount == 0)
        #expect(manager.albums.isEmpty)
        
        // 验证数据库
        let dbAlbums = try dataService.fetchAlbums()
        #expect(dbAlbums.isEmpty)
    }
    
    // MARK: - 文件扫描测试
    
    @Test("扫描文件夹 - 过滤音频文件")
    func testScanFolderOnlyAudioFiles() async throws {
        let (manager, _) = try setup()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        // 创建混合文件
        let mp3File = tempDir.appendingPathComponent("audio.mp3")
        let flacFile = tempDir.appendingPathComponent("song.flac")
        let txtFile = tempDir.appendingPathComponent("readme.txt")
        let jpgFile = tempDir.appendingPathComponent("cover.jpg")
        
        try "audio".write(to: mp3File, atomically: true, encoding: .utf8)
        try "audio".write(to: flacFile, atomically: true, encoding: .utf8)
        try "text".write(to: txtFile, atomically: true, encoding: .utf8)
        try "image".write(to: jpgFile, atomically: true, encoding: .utf8)
        
        await manager.addAlbum(from: tempDir)
        
        #expect(manager.albumCount == 1)
        
        // 只应该包含 2 个音频文件
        let album = manager.albums.first
        #expect(album?.tracks.count == 2)
    }
    
    @Test("扫描文件夹 - 支持的音频格式")
    func testSupportedAudioFormats() async throws {
        let (manager, _) = try setup()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        // 测试多种格式
        let formats = ["mp3", "m4a", "aac", "wav", "flac", "ape", "wv", "ogg", "oga", "opus"]
        for format in formats {
            let file = tempDir.appendingPathComponent("track.\(format)")
            try "audio".write(to: file, atomically: true, encoding: .utf8)
        }
        
        await manager.addAlbum(from: tempDir)
        
        #expect(manager.albumCount == 1)
        #expect(manager.albums.first?.tracks.count == formats.count)
    }
    
    // MARK: - 边界条件和错误测试
    
    @Test("处理重复专辑")
    func testAddDuplicateAlbum() async throws {
        let (manager, _) = try setup()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let file = tempDir.appendingPathComponent("track.mp3")
        try "audio".write(to: file, atomically: true, encoding: .utf8)
        
        // 第一次添加
        await manager.addAlbum(from: tempDir)
        #expect(manager.albumCount == 1)
        
        // 第二次添加应该被忽略
        await manager.addAlbum(from: tempDir)
        #expect(manager.albumCount == 1)
    }
    
    @Test("并发加载轨道")
    func testConcurrentTrackLoading() async throws {
        let (manager, _) = try setup()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        // 创建多个音频文件
        for i in 0..<10 {
            let file = tempDir.appendingPathComponent("track\(i).mp3")
            try "audio".write(to: file, atomically: true, encoding: .utf8)
        }
        
        await manager.addAlbum(from: tempDir)
        
        #expect(manager.albumCount == 1)
        #expect(manager.albums.first?.tracks.count == 10)
    }
    
    @Test("lastScrollAlbumId 状态管理")
    func testLastScrollAlbumIdState() async throws {
        let (manager, _) = try setup()
        
        #expect(manager.lastScrollAlbumId == nil)
        
        let testId = UUID()
        manager.lastScrollAlbumId = testId
        
        #expect(manager.lastScrollAlbumId == testId)
    }
}

@MainActor
private final class MixedAlbumStore: TestDataServiceProxy {
    let base: DataService
    let readOnly: DataService
    private var attempts = 0

    init(base: DataService, readOnly: DataService) {
        self.base = base
        self.readOnly = readOnly
    }

    func makeLibraryWriter() -> any DataServiceProtocol {
        attempts += 1
        return (attempts == 2 ? readOnly : base).makeLibraryWriter()
    }
}
