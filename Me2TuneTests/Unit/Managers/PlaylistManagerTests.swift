//
//  PlaylistManagerTests.swift
//  Me2TuneTests
//
//  Unit tests for PlaylistManager
//

import Testing
import Foundation
import SwiftData
import Observation
@testable import Me2Tune

@MainActor
struct PlaylistManagerTests {
    
    // MARK: - Setup
    
    private func setup() async throws -> (PlaylistManager, DataService) {
        let dataService = try createTestDataService()
        let manager = await PlaylistManager(dataService: dataService)
        return (manager, dataService)
    }

    // MARK: - Basic Tests

    @Test("初始化")
    func testInit() async throws {
        let (manager, _) = try await setup()
        #expect(manager.tracks.isEmpty)
        #expect(manager.count == 0)
        #expect(manager.isEmpty)
        #expect(manager.track(at: 0) == nil)
        #expect(manager.index(ofID: UUID()) == nil)
    }

    // MARK: - Query Tests

    @Test("通过索引获取曲目")
    func testTrackAtIndex() async throws {
        let dataService = try createTestDataService()
        
        let track1 = SDTrack.makeSample(title: "Song 1", urlString: "file:///song1.mp3")
        track1.isInPlaylist = true
        track1.playlistOrder = 0
        dataService.insert(track1)
        try dataService.save()
        
        // Init manager AFTER data is in DB
        let manager = await PlaylistManager(dataService: dataService)
        
        #expect(manager.count == 1)
        let retrieved = manager.track(at: 0)
        #expect(retrieved?.title == "Song 1")
        #expect(manager.track(at: 1) == nil)
        #expect(manager.track(at: -1) == nil)
    }

    @Test("获取曲目索引")
    func testIndexOfTrack() async throws {
        let (_, dataService) = try await setup()
        
        let track1 = SDTrack.makeSample(title: "Song 1", urlString: "file:///song1.mp3")
        track1.isInPlaylist = true
        track1.playlistOrder = 0
        dataService.insert(track1)
        try dataService.save()
        
        let manager2 = await PlaylistManager(dataService: dataService)
        
        let dto = manager2.tracks[0]
        #expect(manager2.index(of: dto) == 0)
        #expect(manager2.index(ofID: dto.id) == 0)
        
        let unrelatedDTO = AudioTrack(
            id: UUID(),
            url: URL(string: "file:///other.mp3")!,
            title: "Other",
            artist: nil,
            albumTitle: nil,
            duration: 0,
            format: .unknown,
            bookmark: nil
        )
        #expect(manager2.index(of: unrelatedDTO) == nil)
        #expect(manager2.index(ofID: unrelatedDTO.id) == nil)
    }

    // MARK: - Remove Tests

    @Test("移除曲目")
    func testRemoveTrack() async throws {
        let (manager, dataService) = try await setup()
        
        // Create dummy files
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let file1 = tempDir.appendingPathComponent("song1.mp3")
        let file2 = tempDir.appendingPathComponent("song2.mp3")
        try "dummy".write(to: file1, atomically: true, encoding: .utf8)
        try "dummy".write(to: file2, atomically: true, encoding: .utf8)
        
        await manager.addTracks(urls: [file1, file2])
        #expect(manager.count == 2, "Manager should have 2 tracks initially")
        
        try manager.removeTrack(at: 0)
        
        #expect(manager.count == 1, "Manager count should be 1 after removal")
        #expect(manager.tracks[0].title == "song2", "Remaining track should be song2")
        
        // Verify DB state
        let dbTracks = try dataService.fetchPlaylistTracks()
        #expect(dbTracks.count == 1, "DB should have 1 playlist track, found \(dbTracks.count)")
        if !dbTracks.isEmpty {
            #expect(dbTracks[0].title == "song2", "DB track should be song2")
            #expect(dbTracks[0].playlistOrder == 1)
        }
        
        #expect(try dataService.findTracks(byURLs: [file1.absoluteString]).isEmpty)
    }

    @Test("删除后保留空位，追加使用末尾排序号，局部拖动与重开保持顺序")
    func sparsePlaylistOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeImportFiles(in: directory, names: ["a", "b", "c", "d", "e", "f", "g"])
        let store = directory.appendingPathComponent("test.store")
        let data = try createSQLiteTestDataService(at: store)
        _ = try seedPlaylist(Array(urls.prefix(5)), in: data)
        let manager = await PlaylistManager(dataService: data)

        try manager.removeTrack(at: 0)
        try manager.removeTrack(at: 1)
        let result = await manager.addTracks(urls: Array(urls.suffix(2)))
        #expect(result.firstNewTrackIndex == 3)
        try manager.moveTrack(from: 0, to: 2)

        let expected = [urls[3], urls[4], urls[1], urls[5], urls[6]]
        #expect(manager.tracks.map(\.url) == expected)
        let reopened = try createSQLiteTestDataService(at: store)
        let stored = try reopened.fetchPlaylistTracks()
        #expect(stored.map(\.playlistOrder) == [1, 3, 4, 5, 6])
        #expect(stored.map(\.stableId) == manager.tracks.map(\.id))
        try await PlaylistManager(dataService: reopened).clearAll()
        #expect(try createSQLiteTestDataService(at: store).fetchPlaylistTracks().isEmpty)
    }

    @Test("旧列表仅在首次拖动成功后整理重复或缺失的排序号", arguments: [false, true])
    func repairLegacyPlaylistOrder(missing: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("test.store")
        let data = try createSQLiteTestDataService(at: store)
        let orders: [Int?] = missing ? [nil, 7, 12, 14] : [2, 7, 7, 14]
        var ids: [UUID] = []
        for (index, order) in orders.enumerated() {
            let track = SDTrack.makeSample(urlString: "file:///legacy/\(index).mp3")
            track.isInPlaylist = true
            track.playlistOrder = order
            data.insert(track)
            ids.append(track.stableId)
        }
        try data.save()
        if !missing { ids[1...2].sort { $0.uuidString < $1.uuidString } }

        let source = ReopenablePlaylistService(base: try createSQLiteTestDataService(at: store, allowsSave: false))
        let manager = await PlaylistManager(dataService: source)
        #expect(manager.tracks.map(\.id) == ids)
        #expect(throws: AppError.self) { try manager.moveTrack(from: 2, to: 3) }
        #expect(manager.tracks.map(\.id) == ids)
        source.base = try createSQLiteTestDataService(at: store)
        #expect(try source.base.fetchPlaylistTracks().map(\.playlistOrder) == orders)
        try manager.moveTrack(from: 2, to: 3)
        ids.swapAt(2, 3)
        source.base = try createSQLiteTestDataService(at: store)
        let repaired = try source.base.fetchPlaylistTracks()
        #expect(repaired.map(\.stableId) == ids)
        #expect(repaired.map(\.playlistOrder) == [0, 1, 2, 3])

        try manager.removeTrack(at: 0)
        try manager.moveTrack(from: 1, to: 0)
        source.base = try createSQLiteTestDataService(at: store)
        let moved = try source.base.fetchPlaylistTracks()
        #expect(moved.map(\.playlistOrder) == [1, 2, 3])
        #expect(moved.map(\.stableId) == manager.tracks.map(\.id))
    }

    @Test("清空所有曲目")
    func testClearAll() async throws {
        let (_, dataService) = try await setup()
        
        let track1 = SDTrack.makeSample(title: "Song 1", urlString: "file:///song1.mp3")
        track1.isInPlaylist = true
        track1.playlistOrder = 0
        dataService.insert(track1)
        try dataService.save()
        
        let manager2 = await PlaylistManager(dataService: dataService)
        #expect(manager2.count == 1)
        
        try manager2.clearAll()
        
        #expect(manager2.isEmpty)
        #expect(try dataService.fetchPlaylistTracks().isEmpty)
    }

    // MARK: - Reorder Tests

    @Test("移动曲目顺序")
    func testMoveTrack() async throws {
        let (_, dataService) = try await setup()
        
        let track1 = SDTrack.makeSample(title: "Song 1", urlString: "file:///song1.mp3")
        track1.isInPlaylist = true
        track1.playlistOrder = 0
        dataService.insert(track1)
        
        let track2 = SDTrack.makeSample(title: "Song 2", urlString: "file:///song2.mp3")
        track2.isInPlaylist = true
        track2.playlistOrder = 1
        dataService.insert(track2)
        
        let track3 = SDTrack.makeSample(title: "Song 3", urlString: "file:///song3.mp3")
        track3.isInPlaylist = true
        track3.playlistOrder = 2
        dataService.insert(track3)
        
        try dataService.save()
        
        let manager2 = await PlaylistManager(dataService: dataService)
        
        // Move Song 1 to the end (index 2)
        try manager2.moveTrack(from: 0, to: 2)
        
        #expect(manager2.tracks[0].title == "Song 2")
        #expect(manager2.tracks[1].title == "Song 3")
        #expect(manager2.tracks[2].title == "Song 1")
        
        // Verify DB reindexing
        let dbTracks = try dataService.fetchPlaylistTracks()
        #expect(dbTracks.first(where: { $0.title == "Song 2" })?.playlistOrder == 0)
        #expect(dbTracks.first(where: { $0.title == "Song 3" })?.playlistOrder == 1)
        #expect(dbTracks.first(where: { $0.title == "Song 1" })?.playlistOrder == 2)
    }
}

extension PlaylistManagerTests {
    // MARK: - Add Tests

    @Test("批量元数据读取保持单曲字段、输入顺序及独立 ID")
    func testPlaylistMetadataBatchMatchesSingleTrack() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Tags/id3v3.mp3")
        let valid = tempDir.appendingPathComponent("valid.mp3")
        let broken = tempDir.appendingPathComponent("broken.flac")
        let missing = tempDir.appendingPathComponent("missing.mp3")
        try FileManager.default.copyItem(at: fixture, to: valid)
        try Data("audio data".utf8).write(to: broken)
        let urls = [valid, missing, broken, valid]
        var singles: [AudioTrack] = []
        for url in urls { singles.append(TrackImportReader.read(url)) }
        let batch = await TrackImportReader.readBatch(urls)

        #expect(batch.map(\.url) == urls)
        #expect(batch.count == singles.count)
        #expect(Set(batch.map(\.id)).count == urls.count)
        #expect(Set(batch.map(\.metadataRevision)).count == urls.count)
        #expect(singles[0].duration > 0)
        for (actual, expected) in zip(batch, singles) {
            #expect(actual.id != expected.id)
            #expect(actual.metadataRevision != expected.metadataRevision)
            #expect(actual.title == expected.title)
            #expect(actual.artist == expected.artist)
            #expect(actual.albumTitle == expected.albumTitle)
            #expect(actual.duration == expected.duration)
            #expect(actual.format.codec == expected.format.codec)
            #expect(actual.format.bitrate == expected.format.bitrate)
            #expect(actual.format.sampleRate == expected.format.sampleRate)
            #expect(actual.format.bitDepth == expected.format.bitDepth)
            #expect(actual.format.channels == expected.format.channels)
            #expect((actual.bookmark != nil) == (expected.bookmark != nil))
        }
        for fallback in batch[1...2] {
            #expect(fallback.title == fallback.url.deletingPathExtension().lastPathComponent)
            #expect(fallback.artist == nil && fallback.albumTitle == nil)
            #expect(fallback.duration == 0)
            #expect(fallback.format.codec == nil && fallback.format.bitrate == nil)
            #expect(fallback.format.sampleRate == nil && fallback.format.bitDepth == nil)
            #expect(fallback.format.channels == nil)
        }
        let empty = await TrackImportReader.readBatch([])
        #expect(empty.isEmpty)
    }

    @Test("复用已有 SDTrack 时保持 stableId 并支持重排持久化")
    func testReuseExistingTrackKeepsStableIDAndReorderPersists() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("test.store")
        let dataService = try createSQLiteTestDataService(at: storeURL)
        let existingFile = tempDir.appendingPathComponent("a_existing.mp3")
        let newFile = tempDir.appendingPathComponent("b_new.mp3")
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Tags/id3v3.mp3")
        try FileManager.default.copyItem(at: fixture, to: existingFile)
        try FileManager.default.copyItem(at: fixture, to: newFile)

        let existingTrack = SDTrack.makeSample(
            title: "Existing",
            urlString: existingFile.absoluteString
        )
        existingTrack.bookmark = Data([1, 2, 3])
        let album = SDAlbum.makeSample()
        dataService.insert(existingTrack)
        dataService.insert(album)
        dataService.insert(SDAlbumTrackEntry(trackOrder: 7, album: album, track: existingTrack))
        try dataService.save()

        let manager = await PlaylistManager(dataService: dataService)
        let result = await manager.addTracks(urls: [newFile, existingFile])

        #expect(result.newTracksCount == 2)
        #expect(result.firstNewTrackIndex == 0)
        #expect(result.existingTrackIndices.isEmpty)
        #expect(manager.tracks.map(\.url) == [existingFile, newFile])
        #expect(manager.tracks[0].title == "Existing")
        #expect(manager.tracks[0].artist == "Test Artist")
        #expect(manager.tracks[0].bookmark == Data([1, 2, 3]))
        #expect(manager.tracks[1].duration > 0)
        #expect(!manager.isLoading && manager.loadingCount == 0)
        #expect(existingTrack.albumEntries.first?.album === album)
        #expect(existingTrack.albumEntries.first?.trackOrder == 7)
        #expect(manager.count == 2)
        #expect(manager.tracks[0].id == existingTrack.stableId, "Reused SDTrack must project stableId to AudioTrack.id")

        try manager.moveTrack(from: 0, to: 1)

        let playlistTracks = try dataService.fetchPlaylistTracks()
        let persistedExisting = playlistTracks.first(where: { $0.stableId == existingTrack.stableId })
        #expect(persistedExisting?.playlistOrder == 1)
        let reopened = try createSQLiteTestDataService(at: storeURL)
        let persisted = try reopened.fetchPlaylistTracks()
        #expect(persisted.map(\.stableId) == manager.tracks.map(\.id))
        #expect(persisted.last?.albumEntries.first?.album?.stableId == album.stableId)
        #expect(try reopened.fetchCount(FetchDescriptor<SDTrack>()) == 2)

        let duplicate = await manager.addTracks(urls: [existingFile, newFile, existingFile])
        #expect(duplicate.newTracksCount == 0)
        #expect(duplicate.firstNewTrackIndex == nil)
        #expect(duplicate.existingTrackIndices == [existingFile: 1, newFile: 0])
        #expect(manager.count == 2)
        #expect(!manager.isLoading && manager.loadingCount == 0)
    }

    @Test("添加曲目")
    func testAddTracks() async throws {
        let (manager, dataService) = try await setup()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let file1 = tempDir.appendingPathComponent("test1.mp3")
        let file2 = tempDir.appendingPathComponent("test2.m4a")
        try "dummy content".write(to: file1, atomically: true, encoding: .utf8)
        try "dummy content".write(to: file2, atomically: true, encoding: .utf8)
        
        await manager.addTracks(urls: [file1, file2])
        
        #expect(manager.count == 2)
        #expect(manager.tracks[0].title == "test1")
        #expect(manager.tracks[1].title == "test2")
        
        // Verify DB
        let dbTracks = try dataService.fetchPlaylistTracks()
        #expect(dbTracks.count == 2)
        #expect(dbTracks.contains { $0.title == "test1" })
        #expect(dbTracks.contains { $0.title == "test2" })
    }

    @Test("从目录添加曲目")
    func testAddTracksFromDirectory() async throws {
        let (manager, _) = try await setup()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let subDir = tempDir.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let file1 = subDir.appendingPathComponent("inner.mp3")
        try "dummy".write(to: file1, atomically: true, encoding: .utf8)
        
        await manager.addTracks(urls: [tempDir])
        
        #expect(manager.count == 1)
        #expect(manager.tracks[0].title == "inner")
    }

    @Test("从真实 Ogg 文件读取曲目并保存编码", arguments: ["vorbis.ogg", "opus.oga", "opus.opus"])
    func testAddOggTrack(_ name: String) async throws {
        let (manager, dataService) = try await setup()

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let file = tempDir.appendingPathComponent(name)
        let vorbis = name == "vorbis.ogg"
        let source = TrackTagServiceTests.fixtures.appendingPathComponent(vorbis ? "vorbis.ogg" : "opus.opus")
        try FileManager.default.copyItem(at: source, to: file)

        await manager.addTracks(urls: [file])

        try #require(manager.count == 1)
        #expect(manager.tracks[0].title == "Original")
        #expect(manager.tracks[0].duration > 0)

        let dbTracks = try dataService.fetchPlaylistTracks()
        #expect(dbTracks.count == 1)
        #expect(dbTracks.first?.urlString.hasSuffix(name) == true)
        #expect(dbTracks.first?.codec == (vorbis ? "Ogg Vorbis" : "Ogg Opus"))
    }

    // MARK: - URL Processing Tests

    @Test("按目录排序URL")
    func testSortURLsByDirectory() async throws {
        let (manager, _) = try await setup()
        
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dirA = tempDir.appendingPathComponent("a", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let fileB1 = dirB.appendingPathComponent("song.mp3")
        let fileA1 = dirA.appendingPathComponent("song.mp3")
        let fileA2 = dirA.appendingPathComponent("another.mp3")
        
        try "dummy".write(to: fileB1, atomically: true, encoding: .utf8)
        try "dummy".write(to: fileA1, atomically: true, encoding: .utf8)
        try "dummy".write(to: fileA2, atomically: true, encoding: .utf8)
        
        // Add files in mixed order
        await manager.addTracks(urls: [fileB1, fileA1, fileA2])
        
        // Expected order: dirA/another, dirA/song, dirB/song
        #expect(manager.tracks[0].url.path.contains("a/another.mp3"))
        #expect(manager.tracks[1].url.path.contains("a/song.mp3"))
        #expect(manager.tracks[2].url.path.contains("b/song.mp3"))
    }

    @Test("初始化时已有数据")
    func testInitWithData() async throws {
        let dataService = try createTestDataService()
        let track1 = SDTrack.makeSample(title: "Existing", urlString: "file:///existing.mp3")
        track1.isInPlaylist = true
        track1.playlistOrder = 0
        dataService.insert(track1)
        try dataService.save()
        
        let manager = await PlaylistManager(dataService: dataService)
        #expect(manager.count == 1)
        #expect(manager.tracks.first?.title == "Existing")
    }
}

extension PlaylistManagerTests {
    @Test("同批重复 URL 只加入一次并复用已有模型", arguments: [false, true])
    func testRepeatedURLInBatch(alreadyStored: Bool) async throws {
        let (manager, service) = try await setup()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repeat.mp3")
        try Data().write(to: url)
        let existing = SDTrack.makeSample(title: "Stored title", urlString: url.absoluteString)
        if alreadyStored { service.insert(existing); try service.save() }
        let result = await manager.addTracks(urls: [url, url])
        #expect(result.newTracksCount == 1)
        #expect(result.firstNewTrackIndex == 0)
        #expect(result.existingTrackIndices.isEmpty)
        #expect(manager.tracks.map(\.url) == [url])
        if alreadyStored {
            #expect(manager.tracks[0].id == existing.stableId)
            #expect(manager.tracks[0].title == "Stored title")
        }
        let stored = try service.fetchPlaylistTracks()
        #expect(stored.count == 1)
        #expect(stored.first?.playlistOrder == 0)
        #expect(!manager.isLoading && manager.loadingCount == 0)
    }

    @Test("混合拖入文件夹和其中单曲时保持唯一顺序")
    func folderAndFileImportUsesOnePlaylistPosition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = directory.appendingPathComponent("music", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["A.mp3", "B.mp3", ".hidden.mp3"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        let a = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent == "A.mp3" })
        let store = directory.appendingPathComponent("test.store")
        let manager = try await PlaylistManager(dataService: createSQLiteTestDataService(at: store))
        let result = await manager.addTracks(urls: [folder, a, a])
        #expect(result.newTracksCount == 2)
        #expect(manager.tracks.map { $0.url.lastPathComponent } == ["A.mp3", "B.mp3"])
        let reopened = try await PlaylistManager(dataService: createSQLiteTestDataService(at: store))
        #expect(reopened.tracks.map(\.id) == manager.tracks.map(\.id))
        let again = await reopened.addTracks(urls: [a])
        #expect(again.existingTrackIndices[a] == 0 && again.newTracksCount == 0)
    }

    @Test("排序保留多目录、数字、中文及相等键的原比较规则")
    func testSortMatchesOriginalComparator() async throws {
        #expect(Locale.current.identifier == "en_US")
        let (manager, _) = try await setup()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let names = ["乙/曲目10.mp3", "a/曲目2.mp3", "a/曲目10.mp3", "a/曲目02.mp3",
                     "a/阿.mp3", "a/中.mp3", "a/曲目2.mp3", "b/1.mp3", "a/曲目2.mp3"]
        let urls = names.map { directory.appendingPathComponent($0) }
        for url in Set(urls) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        var seen: Set<URL> = []
        let expected = urls.filter { seen.insert($0).inserted }.sorted { lhs, rhs in
            let left = lhs.deletingLastPathComponent().path
            let right = rhs.deletingLastPathComponent().path
            if left != right { return left < right }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }
        let result = await manager.addTracks(urls: urls)
        #expect(manager.tracks.map(\.url) == expected)
        #expect(result.newTracksCount == expected.count)
    }

    @Test("启动导入与恢复复用一次读取，保留已有曲目和索引")
    func importDuringInitialRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeImportFiles(in: directory, names: ["a", "b"])
        let service = try createTestDataService()
        let ids = try seedPlaylist([urls[0]], in: service)
        let store = LibraryStore(dataService: service)
        let gate = SuspensionGate()
        var reads = 0
        let manager = PlaylistManager(libraryStore: store, readPlaylist: {
            reads += 1
            if reads == 1 { await gate.suspend() }
            return try await store.playlist()
        })
        let adding = Task { await manager.addTracks(urls: urls) }
        await gate.waitUntilStarted()
        manager.startLoading()
        #expect(!manager.isLoaded)
        #expect(try service.fetchPlaylistTracks().map(\.stableId) == ids)
        gate.finish()
        let result = await adding.value
        #expect(reads == 1)
        #expect(result.existingTrackIndices[urls[0]] == 0)
        #expect(result.firstNewTrackIndex == 1)
        #expect(manager.tracks.map(\.url) == urls)
        #expect(manager.tracks.first?.id == ids[0])
    }

    @Test("首次读取期间提交的标签不会被旧快照覆盖")
    func refreshDuringInitialRead() async throws {
        let service = try createTestDataService()
        let store = LibraryStore(dataService: service)
        _ = try seedPlaylist([URL(fileURLWithPath: "/song.mp3")], in: service)
        let gate = SuspensionGate()
        var reads = 0
        let manager = PlaylistManager(libraryStore: store, readPlaylist: {
            let snapshot = try await store.playlist()
            reads += 1
            if reads == 1 { await gate.suspend() }
            return snapshot
        })
        manager.startLoading()
        await gate.waitUntilStarted()
        defer { gate.finish() }
        let record = try #require(service.fetchPlaylistTracks().first)
        record.title = "Updated"
        try service.save()
        manager.refreshTrackMetadata(record.toAudioTrack())
        gate.finish()
        await manager.ensureLoaded()
        #expect(manager.tracks.first?.title == "Updated")
        #expect(reads == 2)
    }

    @Test("重叠导入按完成顺序提交并使用重排后的索引", arguments: [false, true], [false, true])
    func testConcurrentImports(overlapping: Bool, secondFinishesFirst: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeImportFiles(in: directory, names: ["a", "b", "c", "d"])
        let storeURL = directory.appendingPathComponent("test.store")
        let service = try createSQLiteTestDataService(at: storeURL)
        let initialIDs = try seedPlaylist(Array(urls.prefix(2)), in: service)
        let gate = PlaylistMetadataGate()
        let manager = PlaylistManager(libraryStore: LibraryStore(dataService: service), metadataLoader: gate.load)
        await manager.ensureLoaded()
        try #require(manager.isLoaded)
        let secondURL = overlapping ? urls[2] : urls[3]
        let first = Task { await manager.addTracks(urls: [urls[2], urls[0]]) }
        await gate.waitForBatch(0)
        #expect(manager.isLoading && manager.loadingCount == 1)
        try manager.moveTrack(from: 0, to: 1)
        let second = Task { await manager.addTracks(urls: [secondURL, urls[0]]) }
        await gate.waitForBatch(1)
        #expect(gate.requests == [[urls[2]], [secondURL]])
        #expect(manager.isLoading && manager.loadingCount == 2)

        let winner = secondFinishesFirst ? 1 : 0
        let winnerURL = secondFinishesFirst ? secondURL : urls[2]
        let loserURL = secondFinishesFirst ? urls[2] : secondURL
        gate.complete(winner)
        let winnerResult = await (secondFinishesFirst ? second : first).value
        #expect(winnerResult.newTracksCount == 1)
        #expect(winnerResult.firstNewTrackIndex == 2)
        #expect(winnerResult.existingTrackIndices == [urls[0]: 1])
        #expect(manager.tracks.map(\.url) == [urls[1], urls[0], winnerURL])
        #expect(manager.isLoading && manager.loadingCount == 1)
        let winnerID = manager.tracks[2].id

        gate.complete(1 - winner)
        let loserResult = await (secondFinishesFirst ? first : second).value
        #expect(loserResult.newTracksCount == (overlapping ? 0 : 1))
        #expect(loserResult.firstNewTrackIndex == (overlapping ? nil : 3))
        #expect(loserResult.existingTrackIndices == (overlapping ? [urls[0]: 1, urls[2]: 2] : [urls[0]: 1]))
        let expectedURLs = [urls[1], urls[0], winnerURL] + (overlapping ? [] : [loserURL])
        #expect(manager.tracks.map(\.url) == expectedURLs)
        #expect(manager.tracks.prefix(2).map(\.id) == initialIDs.reversed())
        #expect(manager.tracks[2].id == winnerID)
        #expect(Set(manager.tracks.map(\.id)).count == expectedURLs.count)
        #expect(!manager.isLoading && manager.loadingCount == 0)

        let reopened = try createSQLiteTestDataService(at: storeURL)
        let persisted = try reopened.fetchPlaylistTracks()
        #expect(persisted.map(\.urlString) == expectedURLs.map(\.absoluteString))
        #expect(persisted.map(\.stableId) == manager.tracks.map(\.id))
        #expect(persisted.map(\.playlistOrder) == Array(0..<expectedURLs.count).map { Optional($0) })
        #expect(try reopened.fetchCount(FetchDescriptor<SDTrack>()) == expectedURLs.count)
    }

    @Test("早返回保留挂起批次计数且加载变化可被观察")
    func testEarlyReturnsPreservePendingLoad() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeImportFiles(in: directory, names: ["a", "b", "c"])
        let service = try createTestDataService()
        _ = try seedPlaylist([urls[0]], in: service)
        let gate = PlaylistMetadataGate()
        let manager = PlaylistManager(libraryStore: LibraryStore(dataService: service), metadataLoader: gate.load)
        await manager.ensureLoaded()
        try #require(manager.isLoaded)
        await confirmation("isLoading invalidates when loading starts") { changed in
            withObservationTracking { _ = manager.isLoading } onChange: { changed() }
            let pending = Task { await manager.addTracks(urls: [urls[0], urls[1], urls[2]]) }
            await gate.waitForBatch(0)
            #expect(manager.isLoading && manager.loadingCount == 2)
            let invalid = await manager.addTracks(urls: [directory.appendingPathComponent("missing.mp3")])
            #expect(invalid.newTracksCount == 0 && invalid.firstNewTrackIndex == nil)
            #expect(invalid.existingTrackIndices.isEmpty)
            #expect(manager.isLoading && manager.loadingCount == 2)
            let existing = await manager.addTracks(urls: [urls[0], urls[0]])
            #expect(existing.newTracksCount == 0 && existing.firstNewTrackIndex == nil)
            #expect(existing.existingTrackIndices == [urls[0]: 0])
            #expect(manager.isLoading && manager.loadingCount == 2)
            #expect(gate.requests == [[urls[1], urls[2]]])
            await confirmation("isLoading invalidates when loading ends") { finished in
                withObservationTracking { _ = manager.isLoading } onChange: { finished() }
                gate.complete(0)
                let result = await pending.value
                #expect(result.newTracksCount == 2 && result.firstNewTrackIndex == 1)
                #expect(result.existingTrackIndices == [urls[0]: 0])
                #expect(manager.tracks.map(\.url) == urls)
                #expect(!manager.isLoading && manager.loadingCount == 0)
            }
        }
    }

    @Test("等待中删除或清空不返回旧索引且继续提交已读取的新文件", arguments: [false, true])
    func testRemovalDuringImport(clearAll: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeImportFiles(in: directory, names: ["a", "b", "c"])
        let service = try createTestDataService()
        _ = try seedPlaylist(Array(urls.prefix(2)), in: service)
        let gate = PlaylistMetadataGate()
        let manager = PlaylistManager(libraryStore: LibraryStore(dataService: service), metadataLoader: gate.load)
        await manager.ensureLoaded()
        try #require(manager.isLoaded)
        let pending = Task { await manager.addTracks(urls: urls) }
        await gate.waitForBatch(0)
        #expect(gate.requests == [[urls[2]]])
        if clearAll { try manager.clearAll() } else { try manager.removeTrack(at: 0) }
        #expect(manager.isLoading && manager.loadingCount == 1)
        gate.complete(0)
        let result = await pending.value
        #expect(result.newTracksCount == 1)
        #expect(result.firstNewTrackIndex == (clearAll ? 0 : 1))
        #expect(result.existingTrackIndices == (clearAll ? [:] : [urls[1]: 0]))
        #expect(manager.tracks.map(\.url) == (clearAll ? [urls[2]] : [urls[1], urls[2]]))
        #expect(!manager.isLoading && manager.loadingCount == 0)
        #expect(try service.findTracks(byURLs: [urls[0].absoluteString]).isEmpty)
        #expect(try service.fetchPlaylistTracks().map(\.stableId) == manager.tracks.map(\.id))
    }

    @Test("分块查询失败只归还本批计数且另一挂起批可完成")
    func testLookupFailurePreservesOtherPendingBatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeImportFiles(in: directory, names: (0..<259).map { String(format: "%03d", $0) })
        let service = try createTestDataService()
        let initialIDs = try seedPlaylist([urls[0]], in: service)
        let stored = SDTrack.makeSample(urlString: urls[1].absoluteString)
        service.insert(stored)
        try service.save()
        let failing = SecondFetchFailureService(base: service)
        let gate = PlaylistMetadataGate()
        let manager = PlaylistManager(libraryStore: LibraryStore(dataService: failing), metadataLoader: gate.load)
        await manager.ensureLoaded()
        try #require(manager.isLoaded)
        let pending = Task { await manager.addTracks(urls: [urls[258]]) }
        await gate.waitForBatch(0)
        let failed = Task { await manager.addTracks(urls: Array(urls.prefix(258))) }
        await gate.waitForBatch(1)
        #expect(manager.isLoading && manager.loadingCount == 258)
        gate.complete(1)
        let result = await failed.value
        #expect(failing.fetchCalls == 2)
        #expect(result.newTracksCount == 0 && result.firstNewTrackIndex == nil)
        #expect(result.existingTrackIndices == [urls[0]: 0])
        #expect(manager.tracks.map(\.id) == initialIDs)
        #expect(!stored.isInPlaylist && stored.playlistOrder == nil)
        #expect(!service.modelContext.hasChanges)
        #expect(try service.fetchCount(FetchDescriptor<SDTrack>()) == 2)
        #expect(manager.isLoading && manager.loadingCount == 1)
        gate.complete(0)
        let success = await pending.value
        #expect(success.newTracksCount == 1 && success.firstNewTrackIndex == 1)
        #expect(success.existingTrackIndices.isEmpty)
        #expect(manager.tracks.map(\.url) == [urls[0], urls[258]])
        #expect(!manager.isLoading && manager.loadingCount == 0)
        #expect(try service.fetchCount(FetchDescriptor<SDTrack>()) == 3)
    }

    private func makeImportFiles(in directory: URL, names: [String]) throws -> [URL] {
        let urls = names.map { directory.appendingPathComponent($0 + ".mp3") }
        for url in urls { try Data().write(to: url) }
        return urls
    }

    private func seedPlaylist(_ urls: [URL], in service: DataService) throws -> [UUID] {
        let tracks = urls.enumerated().map { index, url in
            let track = SDTrack.makeSample(urlString: url.absoluteString)
            track.isInPlaylist = true
            track.playlistOrder = index
            service.insert(track)
            return track
        }
        try service.save()
        return tracks.map(\.stableId)
    }

    @Test("第二批查询失败时不产生部分新增或标记并保留已有索引")
    func testBatchLookupFailureLeavesPlaylistUnchanged() async throws {
        let service = try createTestDataService()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = (0..<258).map { directory.appendingPathComponent(String(format: "%03d.mp3", $0)) }
        for url in urls { try Data().write(to: url) }
        let playlistTrack = SDTrack.makeSample(urlString: urls[0].absoluteString)
        playlistTrack.isInPlaylist = true
        playlistTrack.playlistOrder = 0
        let albumTrack = SDTrack.makeSample(urlString: urls[1].absoluteString)
        service.insert(playlistTrack)
        service.insert(albumTrack)
        try service.save()
        let failing = SecondFetchFailureService(base: service)
        let manager = await PlaylistManager(dataService: failing)
        let result = await manager.addTracks(urls: urls)
        #expect(failing.fetchCalls == 2)
        #expect(result.newTracksCount == 0)
        #expect(result.firstNewTrackIndex == nil)
        #expect(result.existingTrackIndices == [urls[0]: 0])
        #expect(manager.tracks.map(\.id) == [playlistTrack.stableId])
        #expect(!manager.isLoading && manager.loadingCount == 0)
        #expect(!albumTrack.isInPlaylist && albumTrack.playlistOrder == nil)
        #expect(playlistTrack.isInPlaylist && playlistTrack.playlistOrder == 0)
        #expect(!service.modelContext.hasChanges)
        #expect(try service.fetchCount(FetchDescriptor<SDTrack>()) == 2)
    }
}

@MainActor
private final class ReopenablePlaylistService: TestDataServiceProxy {
    var base: DataService
    init(base: DataService) { self.base = base }
}

@MainActor
private final class SecondFetchFailureService: TestDataServiceProxy {
    let base: DataService
    var fetchCalls = 0
    func makeLibraryWriter() -> any DataServiceProtocol { self }
    init(base: DataService) { self.base = base }
    func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws(AppError) -> [T] {
        fetchCalls += 1
        if fetchCalls == 2 {
            throw .swiftDataFailed(underlying: NSError(domain: "BatchLookupTest", code: 2))
        }
        return try base.fetch(descriptor)
    }
}

@MainActor
private final class PlaylistMetadataGate {
    private(set) var requests: [[URL]] = []
    private var pending: [Int: CheckedContinuation<[AudioTrack], Never>] = [:]
    private var arrivals: [Int: CheckedContinuation<Void, Never>] = [:]

    func load(_ urls: [URL]) async -> [AudioTrack] {
        let batch = requests.count
        requests.append(urls)
        return await withCheckedContinuation { continuation in
            pending[batch] = continuation
            arrivals.removeValue(forKey: batch)?.resume()
        }
    }

    func waitForBatch(_ batch: Int) async {
        if requests.indices.contains(batch) { return }
        await withCheckedContinuation { arrivals[batch] = $0 }
    }

    func complete(_ batch: Int) {
        let tracks = requests[batch].map { url in
            AudioTrack(id: UUID(), url: url, title: url.lastPathComponent, artist: nil,
                       albumTitle: nil, duration: 1, format: .unknown, bookmark: nil)
        }
        pending.removeValue(forKey: batch)!.resume(returning: tracks)
    }
}
