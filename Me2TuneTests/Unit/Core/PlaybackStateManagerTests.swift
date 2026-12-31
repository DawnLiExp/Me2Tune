//
//  PlaybackStateManagerTests.swift
//  Me2TuneTests
//
//  PlaybackStateManager 单元测试 - 验证播放状态管理功能
//

import Foundation
import Observation
import SwiftData
import Testing
@testable import Me2Tune

@MainActor
@Suite("PlaybackStateManager 单元测试")
struct PlaybackStateManagerTests {
    
    // MARK: - Setup Helpers
    
    private func setup() async throws -> (PlaybackStateManager, PlaylistManager, CollectionManager, DataService) {
        let dataService = try createTestDataService()
        let playlistManager = await PlaylistManager(dataService: dataService)
        let collectionManager = CollectionManager(dataService: dataService)
        let manager = PlaybackStateManager(
            playlistManager: playlistManager,
            collectionManager: collectionManager
        )
        return (manager, playlistManager, collectionManager, dataService)
    }
    
    private func setupWithPlaylistTracks(count: Int) async throws -> (PlaybackStateManager, PlaylistManager, DataService, [SDTrack]) {
        let dataService = try createTestDataService()
        var tracks: [SDTrack] = []
        
        for i in 0..<count {
            let track = SDTrack.makeSample(
                title: "Track \(i)",
                urlString: "file:///test/track\(i).mp3"
            )
            track.isInPlaylist = true
            track.playlistOrder = i
            dataService.insert(track)
            tracks.append(track)
        }
        try dataService.save()
        
        let playlistManager = await PlaylistManager(dataService: dataService)
        let collectionManager = CollectionManager(dataService: dataService)
        let manager = PlaybackStateManager(
            playlistManager: playlistManager,
            collectionManager: collectionManager
        )
        
        return (manager, playlistManager, dataService, tracks)
    }
    
    private func createTestAlbum(name: String, trackCount: Int, dataService: DataService) -> (Album, SDAlbum) {
        let sdAlbum = SDAlbum.makeSample(
            name: name,
            folderURLString: "file:///test/\(name)"
        )
        dataService.insert(sdAlbum)
        
        var audioTracks: [AudioTrack] = []
        for i in 0..<trackCount {
            let sdTrack = SDTrack.makeSample(
                title: "\(name) Track \(i)",
                urlString: "file:///test/\(name)/track\(i).mp3"
            )
            dataService.insert(sdTrack)
            
            let entry = SDAlbumTrackEntry(trackOrder: i, album: sdAlbum, track: sdTrack)
            dataService.insert(entry)
            
            audioTracks.append(sdTrack.toAudioTrack())
        }
        
        try? dataService.save()
        
        let album = Album(
            id: sdAlbum.stableId,
            name: name,
            folderURL: URL(string: "file:///test/\(name)"),
            tracks: audioTracks
        )
        
        return (album, sdAlbum)
    }

    private func makeSessionStore() -> PlaybackSessionStore {
        let suiteName = "PlaybackStateManagerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return PlaybackSessionStore(defaults: defaults)
    }
    
    // MARK: - 初始化测试
    
    @Test("初始化")
    func testInit() async throws {
        let (manager, _, _, _) = try await setup()
        
        #expect(manager.currentTracks.isEmpty)
        #expect(manager.currentTrackID == nil)
        #expect(manager.currentTrackIndex == nil)
        #expect(manager.playingSource == PlaybackStateManager.PlayingSource.playlist)
        #expect(manager.currentTrack == nil)
    }
    
    // MARK: - 播放源切换测试
    
    @Test("切换到播放列表")
    func testSwitchToPlaylist() async throws {
        let (manager, playlistManager, _, _) = try await setupWithPlaylistTracks(count: 3)
        _ = playlistManager
        
        manager.switchToPlaylist()
        
        #expect(manager.playingSource == PlaybackStateManager.PlayingSource.playlist)
        #expect(manager.currentTracks.count == 3)
        #expect(manager.currentTracks[0].title == "Track 0")
    }
    
    @Test("切换到专辑")
    func testSwitchToAlbum() async throws {
        let (manager, _, _, dataService) = try await setup()
        
        let (album, _) = createTestAlbum(name: "Test Album", trackCount: 5, dataService: dataService)
        
        manager.switchToAlbum(album)
        
        #expect(manager.playingSource == PlaybackStateManager.PlayingSource.album(album.id))
        #expect(manager.currentTracks.count == 5)
        #expect(manager.currentTracks[0].title == "Test Album Track 0")
    }

    @Test("跨来源切换到专辑时立即暴露目标曲目")
    func testSwitchToAlbumSelectingTrackImmediatelyResolvesCurrentTrack() async throws {
        let (manager, _, dataService, _) = try await setupWithPlaylistTracks(count: 3)
        let (album, _) = createTestAlbum(name: "Target Album", trackCount: 4, dataService: dataService)

        manager.switchToPlaylist(selecting: 0)
        manager.switchToAlbum(album, selecting: 2)

        #expect(manager.playingSource == .album(album.id))
        #expect(manager.currentTrackIndex == 2)
        #expect(manager.currentTrack?.id == album.tracks[2].id)
    }

    @Test("跨来源切换回播放列表时立即暴露目标曲目")
    func testSwitchToPlaylistSelectingTrackImmediatelyResolvesCurrentTrack() async throws {
        let (manager, playlistManager, dataService, _) = try await setupWithPlaylistTracks(count: 3)
        let (album, _) = createTestAlbum(name: "Source Album", trackCount: 2, dataService: dataService)

        manager.switchToAlbum(album, selecting: 1)
        manager.switchToPlaylist(selecting: 2)

        #expect(manager.playingSource == .playlist)
        #expect(manager.currentTrackIndex == 2)
        #expect(manager.currentTrack?.id == playlistManager.tracks[2].id)
    }
    
    // MARK: - 计算属性测试

    @Test("移动选中曲目或其他曲目后，当前索引按 ID 跟随列表", arguments: [(1, 3, 3), (0, 2, 0), (3, 1, 2)])
    func currentTrackFollowsPlaylistMove(from source: Int, to destination: Int, expectedIndex: Int) async throws {
        let (manager, playlist, _, _) = try await setupWithPlaylistTracks(count: 4)
        manager.switchToPlaylist(selecting: 1)
        let current = try #require(manager.currentTrack)

        try playlist.moveTrack(from: source, to: destination)

        #expect(manager.currentTrackID == current.id)
        #expect(manager.currentTrackIndex == expectedIndex)
        #expect(manager.currentTrack?.title == current.title)
        #expect(playlist.index(ofID: current.id) == expectedIndex)
    }

    @Test("同 ID 元数据更新仍通知当前曲目的观察者", arguments: [false, true])
    func testCurrentTrackMetadataObservation(albumSource: Bool) async throws {
        let (_, playlist, dataService, _) = try await setupWithPlaylistTracks(count: 2)
        let collection = CollectionManager(dataService: dataService)
        defer { withExtendedLifetime((playlist, collection)) {} }
        let manager = PlaybackStateManager(playlistManager: playlist, collectionManager: collection, sessionStore: makeSessionStore())
        let original = try #require(playlist.track(at: 1))
        if albumSource {
            let album = Album(id: UUID(), name: "Shared tracks", folderURL: nil, tracks: playlist.tracks)
            manager.switchToAlbum(album, selecting: 1)
        } else {
            manager.switchToPlaylist(selecting: 1)
        }
        let updated = AudioTrack(id: original.id, url: original.url, title: "Updated title",
                                 artist: original.artist, albumTitle: original.albumTitle,
                                 duration: original.duration, format: original.format, bookmark: original.bookmark)
        await confirmation("Current track invalidated") { changed in
            withObservationTracking {
                _ = manager.currentTrack?.title
            } onChange: {
                changed()
            }
            if albumSource {
                manager.refreshTrackMetadata(updated)
            } else {
                playlist.refreshTrackMetadata(updated)
            }
        }
        #expect(manager.currentTrack?.title == updated.title)
        #expect(manager.currentTrack?.metadataRevision == updated.metadataRevision)
        #expect(manager.currentTrack?.metadataRevision != original.metadataRevision)
        #expect(manager.currentTrackIndex == 1)
        #expect(manager.currentTrackID == original.id)
        if albumSource {
            #expect(playlist.track(at: 1)?.title == original.title)
            manager.switchToPlaylist(selecting: 1)
            #expect(manager.currentTrack?.title == original.title)
        }
    }

    @Test("当前曲目查询的无效 ID、索引和来源隔离", arguments: [false, true])
    func testCurrentTrackLookupBoundaries(albumSource: Bool) async throws {
        let (manager, playlist, dataService, _) = try await setupWithPlaylistTracks(count: 2)
        defer { withExtendedLifetime(playlist) {} }
        let (album, _) = createTestAlbum(name: "Isolated", trackCount: 2, dataService: dataService)
        if albumSource { manager.switchToAlbum(album, selecting: 1) }
        else { manager.switchToPlaylist(selecting: 1) }
        for index: Int? in [nil, -1, 2] {
            manager.setCurrentIndex(index)
            #expect(manager.currentTrackID == nil)
            #expect(manager.currentTrackIndex == nil)
            #expect(manager.currentTrack == nil)
        }
        let otherSourceID = albumSource ? playlist.track(at: 0)!.id : album.tracks[0].id
        manager.setCurrentTrack(id: otherSourceID)
        #expect(manager.currentTrackIndex == nil)
        #expect(manager.currentTrack == nil)
        manager.setCurrentTrack(id: UUID())
        #expect(manager.currentTrackIndex == nil)
        #expect(manager.currentTrack == nil)
        manager.setCurrentTrack(id: nil)
        manager.handlePlaylistTracksAdded()
        #expect(manager.currentTrackID == (albumSource ? nil : playlist.track(at: 0)?.id))
        manager.setCurrentIndex(1)
        let selectedID = manager.currentTrackID
        manager.handlePlaylistTracksAdded()
        #expect(manager.currentTrackID == selectedID)
    }
    
    @Test("currentTrack - 有效索引")
    func testCurrentTrackValid() async throws {
        let (manager, playlistManager, _, _) = try await setupWithPlaylistTracks(count: 3)
        _ = playlistManager
        
        manager.switchToPlaylist()
        manager.setCurrentIndex(1)
        
        #expect(manager.currentTrack != nil)
        #expect(manager.currentTrack?.title == "Track 1")
    }
    
    @Test("currentTrack - 无效索引")
    func testCurrentTrackInvalid() async throws {
        let (manager, playlistManager, _, _) = try await setupWithPlaylistTracks(count: 3)
        _ = playlistManager
        
        manager.switchToPlaylist()
        manager.setCurrentIndex(10)
        
        #expect(manager.currentTrack == nil)
    }
    
    @Test("currentTrack - 未设置索引")
    func testCurrentTrackNil() async throws {
        let (manager, playlistManager, _, _) = try await setupWithPlaylistTracks(count: 3)
        _ = playlistManager
        
        manager.switchToPlaylist()
        
        #expect(manager.currentTrack == nil)
    }
    
    // MARK: - 索引管理测试
    
    @Test("设置当前索引")
    func testSetCurrentIndex() async throws {
        let (manager, _, _, _) = try await setup()
        
        #expect(manager.currentTrackIndex == nil)
        
        manager.setCurrentIndex(5)
        #expect(manager.currentTrackIndex == nil)
        
        manager.setCurrentIndex(nil)
        #expect(manager.currentTrackIndex == nil)
    }
    
    // MARK: - 播放列表事件处理测试
    
    @Test("处理播放列表添加曲目")
    func testHandlePlaylistTracksAdded() async throws {
        let (manager, playlistManager, dataService, _) = try await setupWithPlaylistTracks(count: 2)
        _ = playlistManager
        
        manager.switchToPlaylist()
        #expect(manager.currentTracks.count == 2)
        #expect(manager.currentTrackIndex == nil)
        
        // 添加新曲目
        let newTrack = SDTrack.makeSample(title: "New Track", urlString: "file:///new.mp3")
        newTrack.isInPlaylist = true
        newTrack.playlistOrder = 2
        dataService.insert(newTrack)
        try dataService.save()
        
        // 重新加载 playlistManager
        let newPlaylistManager = await PlaylistManager(dataService: dataService)
        let newManager = PlaybackStateManager(
            playlistManager: newPlaylistManager,
            collectionManager: nil
        )
        newManager.switchToPlaylist()
        
        newManager.handlePlaylistTracksAdded()
        
        #expect(newManager.currentTracks.count == 3)
        #expect(newManager.currentTrackIndex == 0)
    }
    
    @Test("移除选中曲目会清空选择，移除前后曲目只更新索引", arguments: [0, 1, 2])
    func currentTrackFollowsPlaylistRemoval(at index: Int) async throws {
        let (manager, playlist, _, _) = try await setupWithPlaylistTracks(count: 3)
        defer { withExtendedLifetime(playlist) {} }
        manager.switchToPlaylist(selecting: 1)
        let current = try #require(manager.currentTrack)
        let removed = try #require(playlist.track(at: index))

        try playlist.removeTrack(at: index)
        manager.handlePlaylistTrackRemoved(removedTrackID: removed.id)

        #expect(playlist.index(ofID: removed.id) == nil)
        if index == 1 {
            #expect(manager.currentTrackID == nil)
            #expect(manager.currentTrackIndex == nil)
            #expect(manager.currentTrack == nil)
        } else {
            #expect(manager.currentTrackID == current.id)
            #expect(manager.currentTrackIndex == (index == 0 ? 0 : 1))
            #expect(manager.currentTrack?.metadataRevision == current.metadataRevision)
        }
    }

    @Test("移动和移除播放列表中的共享曲目不影响专辑选曲")
    func playlistChangesPreserveAlbumSelection() async throws {
        let (manager, playlist, _, _) = try await setupWithPlaylistTracks(count: 3)
        let album = Album(id: UUID(), name: "Shared tracks", folderURL: nil, tracks: playlist.tracks)
        manager.switchToAlbum(album, selecting: 1)

        try playlist.moveTrack(from: 1, to: 2)
        #expect(manager.currentTrackIndex == 1)
        try playlist.removeTrack(at: 2)
        manager.handlePlaylistTrackRemoved(removedTrackID: album.tracks[1].id)

        #expect(manager.currentTrackIndex == 1)
        #expect(manager.currentTrack?.id == album.tracks[1].id)
    }

    @Test("处理播放列表清空")
    func testHandlePlaylistCleared() async throws {
        let (manager, playlistManager, _, _) = try await setupWithPlaylistTracks(count: 3)
        _ = playlistManager
        
        manager.switchToPlaylist()
        manager.setCurrentIndex(1)
        
        manager.handlePlaylistCleared()
        
        #expect(manager.currentTrackIndex == nil)
        #expect(manager.currentTracks.count == 3)
    }
    
    @Test("处理播放列表清空 - 非播放列表源")
    func testHandlePlaylistClearedWrongSource() async throws {
        let (manager, _, dataService, _) = try await setupWithPlaylistTracks(count: 3)
        
        let (album, _) = createTestAlbum(name: "Album", trackCount: 2, dataService: dataService)
        manager.switchToAlbum(album)
        manager.setCurrentIndex(1)
        
        manager.handlePlaylistCleared()
        
        // 应该不受影响
        #expect(manager.currentTrackIndex == 1)
        #expect(manager.currentTracks.count == 2)
    }
    
    // MARK: - 状态持久化测试

    @Test("播放列表恢复缺失或空 ID 时清空旧选择", arguments: [false, true])
    func testRestorePlaylistMissingTrack(hasID: Bool) async throws {
        let (_, playlist, dataService, _) = try await setupWithPlaylistTracks(count: 2)
        let collection = CollectionManager(dataService: dataService)
        defer { withExtendedLifetime((playlist, collection)) {} }
        let store = makeSessionStore()
        store.save(PlaybackSessionSnapshot(sourceKind: .playlist,
                                           currentTrackID: hasID ? UUID() : nil,
                                           albumID: nil, volume: 0.4))
        let manager = PlaybackStateManager(playlistManager: playlist, collectionManager: collection, sessionStore: store)
        let (album, _) = createTestAlbum(name: "Previous", trackCount: 1, dataService: dataService)
        manager.switchToAlbum(album, selecting: 0)
        #expect(await manager.restoreState() == 0.4)
        #expect(manager.playingSource == .playlist)
        #expect(manager.currentTrackID == nil)
        #expect(manager.currentTrackIndex == nil)
        #expect(manager.currentTrack == nil)
    }
    
    @Test("保存状态 - 播放列表源")
    func testSaveStatePlaylist() async throws {
        let dataService = try createTestDataService()
        let sessionStore = makeSessionStore()

        let track = SDTrack.makeSample(title: "Track", urlString: "file:///track.mp3")
        track.isInPlaylist = true
        track.playlistOrder = 0
        dataService.insert(track)
        try dataService.save()

        let reloadedPlaylist = await PlaylistManager(dataService: dataService)
        let reloadedManager = PlaybackStateManager(
            playlistManager: reloadedPlaylist,
            collectionManager: nil,
            sessionStore: sessionStore
        )
        reloadedManager.switchToPlaylist()
        reloadedManager.setCurrentIndex(0)
        reloadedManager.saveState(volume: 0.75)

        let snapshot = sessionStore.load()
        #expect(snapshot?.sourceKind == .playlist)
        #expect(snapshot?.currentTrackID == reloadedPlaylist.tracks[0].id)
        #expect(snapshot?.albumID == nil)
        #expect(snapshot?.volume == 0.75)
    }

    @Test("保存状态 - 专辑源")
    func testSaveStateAlbum() async throws {
        let dataService = try createTestDataService()
        let playlistManager = await PlaylistManager(dataService: dataService)
        let collectionManager = CollectionManager(dataService: dataService)
        let sessionStore = makeSessionStore()
        let manager = PlaybackStateManager(
            playlistManager: playlistManager,
            collectionManager: collectionManager,
            sessionStore: sessionStore
        )

        let (album, _) = createTestAlbum(name: "Test Album", trackCount: 3, dataService: dataService)
        manager.switchToAlbum(album)
        manager.setCurrentIndex(1)
        manager.saveState(volume: 0.5)

        let snapshot = sessionStore.load()
        #expect(snapshot?.sourceKind == .album)
        #expect(snapshot?.albumID == album.id)
        #expect(snapshot?.currentTrackID == album.tracks[1].id)
        #expect(snapshot?.volume == 0.5)
    }

    @Test("恢复状态 - 优先从 SessionStore")
    func testRestoreStateFromSessionStore() async throws {
        let dataService = try createTestDataService()

        for i in 0..<3 {
            let track = SDTrack.makeSample(title: "Track \(i)", urlString: "file:///test/\(i).mp3")
            track.isInPlaylist = true
            track.playlistOrder = i
            dataService.insert(track)
        }
        try dataService.save()

        let playlistManager = await PlaylistManager(dataService: dataService)
        defer { withExtendedLifetime(playlistManager) {} }
        let sessionStore = makeSessionStore()
        let targetTrackID = playlistManager.tracks[2].id
        sessionStore.save(
            PlaybackSessionSnapshot(
                sourceKind: .playlist,
                currentTrackID: targetTrackID,
                albumID: nil,
                volume: 0.8
            )
        )

        let manager = PlaybackStateManager(
            playlistManager: playlistManager,
            collectionManager: nil,
            sessionStore: sessionStore
        )

        #expect(await manager.restoreState() == 0.8)
        #expect(manager.playingSource == .playlist)
        #expect(manager.currentTrack?.id == targetTrackID)
        #expect(manager.currentTrackIndex == 2)
    }

    @Test("恢复状态 - SessionStore 无快照")
    func testRestoreStateNoSnapshot() async throws {
        let dataService = try createTestDataService()
        let playlistManager = await PlaylistManager(dataService: dataService)
        let collectionManager = CollectionManager(dataService: dataService)
        let sessionStore = makeSessionStore()
        let manager = PlaybackStateManager(
            playlistManager: playlistManager,
            collectionManager: collectionManager,
            sessionStore: sessionStore
        )

        #expect(await manager.restoreState() == nil)
        #expect(manager.playingSource == .playlist)
        #expect(manager.currentTrackIndex == nil)
    }

    @Test("恢复状态 - 专辑不存在时回退播放列表")
    func testRestoreStateAlbumNotFoundFallback() async throws {
        let dataService = try createTestDataService()
        let playlistManager = await PlaylistManager(dataService: dataService)
        let collectionManager = CollectionManager(dataService: dataService)
        let sessionStore = makeSessionStore()
        sessionStore.save(
            PlaybackSessionSnapshot(
                sourceKind: .album,
                currentTrackID: UUID(),
                albumID: UUID(),
                volume: 0.6
            )
        )

        let manager = PlaybackStateManager(
            playlistManager: playlistManager,
            collectionManager: collectionManager,
            sessionStore: sessionStore
        )

        let (previous, _) = createTestAlbum(name: "Previous", trackCount: 1, dataService: dataService)
        manager.switchToAlbum(previous, selecting: 0)
        #expect(await manager.restoreState() == 0.6)
        #expect(manager.playingSource == .playlist)
        #expect(manager.currentTrack == nil)
        #expect(manager.currentTrackID == nil)
    }

}
