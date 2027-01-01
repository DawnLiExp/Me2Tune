//
//  PlaybackCoordinatorTests.swift
//  Me2TuneTests
//
//  Unit tests for playback coordinator flow and edge cases.
//

import AppKit
import Foundation
import SwiftData
import Testing
@testable import Me2Tune

@MainActor
@Suite("PlaybackCoordinator 单元测试")
struct PlaybackCoordinatorTests {
    @Test("failed track 自动跳过到下一首")
    func testFailedTrackAutoSkip() async throws {
        let dataService = try createTestDataService()
        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        let tracks = makeTracks(count: 3)
        playerCore.loadResults[tracks[0].id] = false
        playerCore.loadResults[tracks[1].id] = true

        coordinator.playAlbum(makeAlbum(with: tracks), startAt: 0)

        let didSkip = await waitUntil {
            coordinator.playbackStateManager.currentTrackIndex == 1 && playerCore.loadTrackCallIDs.count >= 2
        }

        #expect(didSkip)
        #expect(playerCore.loadTrackCallIDs.prefix(2) == [tracks[0].id, tracks[1].id])
        #expect(coordinator.isTrackFailed(tracks[0].id))
    }

    @Test("repeat one 下加载失败会停止")
    func testRepeatOneFailureStops() async throws {
        let dataService = try createTestDataService()
        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        let tracks = makeTracks(count: 1)
        playerCore.loadResults[tracks[0].id] = false

        coordinator.repeatMode = .one
        coordinator.playAlbum(makeAlbum(with: tracks), startAt: 0)

        let didPause = await waitUntil {
            playerCore.pauseCallCount > 0
        }

        #expect(didPause)
        #expect(playerCore.loadTrackCallIDs == [tracks[0].id])
    }

    @Test("repeat all 下 canGoPrevious/canGoNext 均为 true")
    func testCanGoPreviousAndNextInRepeatAll() async throws {
        let dataService = try createTestDataService()
        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        let tracks = makeTracks(count: 2)
        coordinator.playAlbum(makeAlbum(with: tracks), startAt: 0)

        let loaded = await waitUntil {
            coordinator.playbackStateManager.currentTrackIndex == 0
        }
        #expect(loaded)

        coordinator.repeatMode = .all
        #expect(coordinator.canGoPrevious)
        #expect(coordinator.canGoNext)
    }

    @Test("gapless 已切换时 end 事件不重复跳转")
    func testGaplessEndDoesNotDoubleAdvance() async throws {
        let dataService = try createTestDataService()
        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        let tracks = makeTracks(count: 3)
        coordinator.playAlbum(makeAlbum(with: tracks), startAt: 0)

        let loadedFirst = await waitUntil {
            coordinator.playbackStateManager.currentTrackIndex == 0 && playerCore.loadTrackCallIDs.count == 1
        }
        #expect(loadedFirst)

        coordinator.playerCoreDecodingComplete(for: tracks[0])
        let enqueued = await waitUntil {
            playerCore.enqueueTrackCallIDs == [tracks[1].id]
        }
        #expect(enqueued)

        coordinator.playerCoreNowPlayingChanged(to: tracks[1])
        #expect(coordinator.playbackStateManager.currentTrackIndex == 1)

        coordinator.playerCoreDidReachEnd()
        try? await Task.sleep(for: .milliseconds(80))

        #expect(playerCore.loadTrackCallIDs.count == 1)
    }

    @Test("自动切歌后过期时长回调不会覆盖当前曲目时长")
    func testStaleDurationUpdateDoesNotOverrideCurrentTrackDuration() async throws {
        let dataService = try createTestDataService()
        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        let trackA = AudioTrack(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/test_track_a.mp3"),
            title: "Track A",
            artist: nil,
            albumTitle: nil,
            duration: 277,
            format: .unknown
        )
        let trackB = AudioTrack(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/test_track_b.mp3"),
            title: "Track B",
            artist: nil,
            albumTitle: nil,
            duration: 385,
            format: .unknown
        )

        coordinator.playAlbum(makeAlbum(with: [trackA, trackB]), startAt: 1)

        let loadedSecond = await waitUntil {
            playerCore.playCallCount > 0
        }
        #expect(loadedSecond)

        #expect(coordinator.duration == 385)

        coordinator.playerCoreDidUpdateTime(currentTime: 10, duration: 277)
        #expect(coordinator.duration == 385)
    }

    @Test("跨来源切换到专辑时加载完成前不出现空曲目")
    func testPlayAlbumKeepsTargetTrackVisibleBeforeLoadCompletes() async throws {
        let dataService = try createTestDataService()
        for i in 0..<2 {
            let track = SDTrack.makeSample(title: "Playlist \(i)", urlString: "file:///tmp/playlist-\(i).mp3")
            track.isInPlaylist = true
            track.playlistOrder = i
            dataService.insert(track)
        }
        try dataService.save()

        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        playerCore.loadDelay = .milliseconds(200)
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        coordinator.playPlaylistTrack(at: 0)
        let playlistLoaded = await waitUntil {
            coordinator.playbackStateManager.currentTrackIndex == 0 && playerCore.playCallCount == 1
        }
        #expect(playlistLoaded)

        let albumTracks = makeTracks(count: 3)
        let album = makeAlbum(with: albumTracks)

        coordinator.playAlbum(album, startAt: 1)
        try? await Task.sleep(for: .milliseconds(20))

        #expect(coordinator.playbackStateManager.playingSource == .album(album.id))
        #expect(coordinator.playbackStateManager.currentTrack?.id == albumTracks[1].id)
        #expect(coordinator.playbackStateManager.currentTrackIndex == 1)

        let albumLoaded = await waitUntil {
            playerCore.loadTrackCallIDs.suffix(1).first == albumTracks[1].id && playerCore.playCallCount == 2
        }
        #expect(albumLoaded)
    }

    @Test("seek 到 80% 会触发一次播放统计")
    func testSeekBeyondThresholdIncrementsStatistics() async throws {
        let dataService = try createTestDataService()
        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        let track = AudioTrack(
            id: UUID(),
            url: URL(fileURLWithPath: "/tmp/test_seek_track.mp3"),
            title: "Seek Track",
            artist: nil,
            albumTitle: nil,
            duration: 100,
            format: .unknown
        )

        coordinator.playAlbum(makeAlbum(with: [track]), startAt: 0)

        let loaded = await waitUntil {
            playerCore.playCallCount > 0
        }
        #expect(loaded)

        coordinator.seek(to: 80)

        let didCount = await waitUntil {
            statistics.incrementCount == 1
        }
        #expect(didCount)
    }

    @Test("协调器使用注入的媒体效果并向同一曲库写入播放次数")
    func isolatedPlaybackEffectsAndStatistics() async throws {
        let data = try createTestDataService()
        let core = MockAudioPlayerCore()
        let effects = RecordingPlaybackEffects()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, playerCore: core, effects: effects)
        let track = makeTracks(count: 1)[0]
        coordinator.playAlbum(makeAlbum(with: [track]))
        try #require(await waitUntil { effects.events.contains(.nowPlaying(track.id)) })
        coordinator.seek(to: track.duration)
        try #require(await waitUntil { (try? data.fetch(FetchDescriptor<SDStatistics>()).first?.playCount) == 1 })
        #expect(effects.events.contains(.commandsReady))
        #expect(effects.events.contains(.dock(false)))
        #expect(effects.events.contains(.seek(track.duration)))
    }

    @Test("自动切歌先保存快照，过期封面不覆盖新曲或新标签", arguments: [false, true])
    func activationSavesWhileArtworkIsSuspended(editTags: Bool) async throws {
        let (url, tags) = try TrackTagServiceTests().setup("id3v3.mp3")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let successor = TrackImportReader.read(url)
        let other = makeTracks(count: 2)
        let album = makeAlbum(with: [other[0], successor, other[1]])
        let data = try createTestDataService()
        let suite = "ActivationCover.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let snapshots = PlaybackSessionStore(defaults: defaults)
        let core = MockAudioPlayerCore()
        let cover = HeldPlaybackArtwork(holdingNext: url)
        let effects = RecordingPlaybackEffects()
        let collection = CollectionManager(dataService: data)
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: collection,
            dataService: data, playerCore: core, defaults: defaults, effects: effects, artworkProvider: cover)
        defer { cover.release() }
        coordinator.playAlbum(album)
        try #require(await waitUntil { snapshots.load()?.currentTrackID == other[0].id })
        coordinator.playerCoreDecodingComplete(for: other[0])
        try #require(await waitUntil { core.enqueueTrackCallIDs.contains(successor.id) })
        coordinator.playerCoreNowPlayingChanged(to: successor)
        try #require(await waitUntil { cover.isWaiting && snapshots.load()?.currentTrackID == successor.id })
        #expect(coordinator.duration == successor.duration)
        let expectedID: UUID
        if editTags {
            expectedID = successor.id
            let lyrics = LyricsCacheService(cacheDirectory: url.deletingLastPathComponent().appending(path: "lyrics"))
            let revision = await lyrics.revision(for: url)
            let synchronizer = TagMetadataSynchronizer(store: LibraryStore(dataService: data), collectionManager: collection,
                                                     playback: coordinator, artworkProvider: cover, lyricsCache: lyrics)
            try await synchronizer.synchronize(id: successor.id, snapshot: tags.readLibraryMetadata(url: url))
            #expect(await lyrics.revision(for: url) != revision)
            #expect(coordinator.playbackStateManager.currentTrack?.metadataRevision != successor.metadataRevision)
        } else {
            expectedID = other[1].id
            coordinator.playAlbum(album, startAt: 2)
            try #require(await waitUntil { effects.events.contains(.nowPlaying(expectedID)) })
        }
        cover.release(with: NSImage(size: NSSize(width: 8, height: 8)))
        // Allow the suspended activation to deliver its late result.
        try await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.playbackStateManager.currentTrackID == expectedID)
        #expect(coordinator.currentArtwork == nil)
        #expect(!effects.events.contains(.dock(true)))
    }

    @Test("自动切歌到新曲后可再次计数")
    func testAutoSwitchedTrackCanCountAgain() async throws {
        let dataService = try createTestDataService()
        let collectionManager = CollectionManager(dataService: dataService)
        let playerCore = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(
            collectionManager: collectionManager,
            dataService: dataService,
            statisticsManager: statistics,
            playerCore: playerCore
        )

        let tracks = [
            AudioTrack(
                id: UUID(),
                url: URL(fileURLWithPath: "/tmp/test_track_a.mp3"),
                title: "Track A",
                artist: nil,
                albumTitle: nil,
                duration: 100,
                format: .unknown
            ),
            AudioTrack(
                id: UUID(),
                url: URL(fileURLWithPath: "/tmp/test_track_b.mp3"),
                title: "Track B",
                artist: nil,
                albumTitle: nil,
                duration: 100,
                format: .unknown
            )
        ]

        coordinator.playAlbum(makeAlbum(with: tracks), startAt: 0)

        let loadedFirst = await waitUntil {
            playerCore.playCallCount > 0
        }
        #expect(loadedFirst)

        coordinator.seek(to: 80)

        let firstCounted = await waitUntil {
            statistics.incrementCount == 1
        }
        #expect(firstCounted)

        coordinator.playerCoreNowPlayingChanged(to: tracks[1])
        coordinator.seek(to: 80)

        let secondCounted = await waitUntil {
            statistics.incrementCount == 2
        }
        #expect(secondCounted)
    }

    @Test("跳转请求不提前计数；仅实际确认位置触发统计")
    func seekStatisticsWaitForConfirmation() async throws {
        let dataService = try createTestDataService()
        let collection = CollectionManager(dataService: dataService)
        let core = MockAudioPlayerCore()
        core.automaticallyConfirmsSeek = false
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: collection, dataService: dataService,
                                               statisticsManager: statistics, playerCore: core)
        let track = AudioTrack(id: UUID(), url: URL(fileURLWithPath: "/tmp/confirmed.wav"), title: "Track",
                               artist: nil, albumTitle: nil, duration: 100, format: .unknown)
        coordinator.playAlbum(makeAlbum(with: [track]), startAt: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        coordinator.seek(to: 95)
        try await Task.sleep(for: .milliseconds(30))
        #expect(statistics.incrementCount == 0)
        core.confirmSeek(to: 70)
        try await Task.sleep(for: .milliseconds(30))
        #expect(statistics.incrementCount == 0)
        coordinator.seek(to: 95)
        core.confirmSeek(to: 85)
        #expect(await waitUntil { statistics.incrementCount == 1 })
    }

    @Test("随机只使用实际来源，切换来源保留开关并清除历史")
    func shuffleSourceIsolation() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 4)
        coordinator.toggleShuffle()
        coordinator.playPlaylistTrack(at: 1)
        #expect(await waitUntil { core.playCallCount == 1 })
        let playlistIDs = Set(coordinator.playlistManager.tracks.map(\.id))
        #expect(Set(coordinator.playbackOrder.ids) == playlistIDs)
        let album = makeAlbum(with: makeTracks(count: 3))
        coordinator.playAlbum(album, startAt: 2)
        #expect(await waitUntil { core.playCallCount == 2 })
        #expect(coordinator.isShuffling)
        #expect(coordinator.playbackOrder.history == [album.tracks[2].id])
        #expect(Set(coordinator.playbackOrder.ids) == Set(album.tracks.map(\.id)))
        try coordinator.clearPlaylist()
        #expect(Set(coordinator.playbackOrder.ids) == Set(album.tracks.map(\.id)))
        #expect(coordinator.isPlaying)
    }

    @Test("连续切换随机和循环保留同一已提交后继，手动切歌立即执行新模式")
    func submittedSuccessorSurvivesModes() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 4)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        coordinator.playerCoreDecodingComplete(for: tracks[0])
        #expect(await waitUntil { core.enqueueTrackCallIDs.count == 1 })
        coordinator.toggleShuffle()
        coordinator.repeatMode = .one
        coordinator.toggleShuffle()
        coordinator.toggleShuffle()
        #expect(core.enqueueTrackCallIDs == [tracks[1].id])
        #expect(core.loadTrackCallIDs == [tracks[0].id])
        coordinator.playerCoreNowPlayingChanged(to: tracks[1])
        #expect(coordinator.playbackOrder.currentID == tracks[1].id)
        coordinator.next()
        #expect(await waitUntil { core.playCallCount == 2 })
        #expect(core.loadTrackCallIDs.last != tracks[1].id)
        #expect(coordinator.playbackStateManager.playingSource == .playlist)
    }

    @Test("删除已提交后继恢复进度，删除当前曲目与清空使旧播放失效")
    func deletionStopsQueuedPlayback() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 3)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        coordinator.playerCoreDecodingComplete(for: tracks[0])
        #expect(await waitUntil { core.enqueueTrackCallIDs.count == 1 })
        core.confirmSeek(to: 30)
        coordinator.pause()
        try coordinator.removeTrackFromPlaylist(at: 1)
        #expect(await waitUntil { core.loadTrackCallIDs.count == 2 })
        #expect(core.loadTrackCallIDs == [tracks[0].id, tracks[0].id])
        #expect(core.getCurrentPlaybackTime() == 30)
        #expect(!core.isPlaying)
        #expect(!coordinator.playbackOrder.ids.contains(tracks[1].id))
        try coordinator.removeTrackFromPlaylist(at: 0)
        #expect(coordinator.playbackStateManager.currentTrackID == nil)
        #expect(coordinator.playbackStateManager.currentTrackIndex == nil)
        #expect(coordinator.playbackStateManager.currentTrack == nil)
        #expect(coordinator.playlistManager.index(ofID: tracks[0].id) == nil)
        #expect(!core.isPlaying)
        try coordinator.clearPlaylist()
        #expect(coordinator.playbackOrder.ids.isEmpty)
    }

    @Test("等待预载时仅在后继变化后重读", arguments: ["remove", "move", "repeat", "unrelated"])
    func revisePendingEnqueue(_ action: String) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 5)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 0)
        try #require(await waitUntil { core.playCallCount == 1 })
        let gate = SuspensionGate()
        core.enqueueGate = gate
        coordinator.playerCoreDecodingComplete(for: tracks[0])
        try await requireEventually { gate.isWaiting }
        defer { gate.finish() }
        switch action {
        case "remove": try coordinator.removeTrackFromPlaylist(at: 1)
        case "move": try coordinator.moveTrackInPlaylist(from: 1, to: 2)
        case "unrelated": try coordinator.moveTrackInPlaylist(from: 3, to: 4)
        default: coordinator.repeatMode = .one
        }
        gate.finish()
        let unchanged = action == "unrelated"
        try #require(await waitUntil { !core.submittedEnqueues.isEmpty && (unchanged || !core.cancelledEnqueues.isEmpty) })
        if unchanged {
            #expect(core.cancelledEnqueues.isEmpty)
            #expect(core.enqueueTrackCallIDs == [tracks[1].id])
            #expect(core.submittedEnqueues == [tracks[1].id])
        } else {
            let next = tracks[action == "repeat" ? 0 : 2].id
            #expect(core.cancelledEnqueues == [tracks[1].id])
            #expect(core.enqueueTrackCallIDs == [tracks[1].id, next])
            #expect(core.submittedEnqueues == [next])
        }
        #expect(!coordinator.isTrackFailed(tracks[1].id))
        #expect(core.loadTrackCallIDs == [tracks[0].id])
    }

    @Test("移除预载后继不重复计数，手动重播同曲仍可计数")
    func removingPreloadPreservesPlayCount() async throws {
        let data = try createTestDataService()
        let tracks = makeTracks(count: 2)
        _ = try LibraryStore(dataService: data).appendPlaylistTracks(tracks)
        let core = MockAudioPlayerCore()
        let statistics = MockStatisticsManager()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, statisticsManager: statistics, playerCore: core)
        coordinator.playPlaylistTrack(at: 0)
        try #require(await waitUntil { core.playCallCount == 1 })
        core.confirmSeek(to: 100)
        coordinator.playerCoreDecodingComplete(for: tracks[0])
        try #require(await waitUntil { statistics.incrementCount == 1 && core.enqueueTrackCallIDs == [tracks[1].id] })

        try coordinator.removeTrackFromPlaylist(at: 1)
        try #require(await waitUntil { core.playCallCount == 2 })
        #expect(core.getCurrentPlaybackTime() == 100)
        core.confirmSeek(to: 105)

        coordinator.playPlaylistTrack(at: 0)
        try #require(await waitUntil { core.playCallCount == 3 })
        #expect(statistics.incrementCount == 1)
        core.confirmSeek(to: 100)
        try #require(await waitUntil { statistics.incrementCount >= 2 })
        #expect(statistics.incrementCount == 2)
    }

    @Test("移除列表中的当前曲仅在列表播放时清除展示状态", arguments: [true, false])
    func removingCurrentTrackClearsPresentation(playingAlbum: Bool) async throws {
        let data = try createTestDataService()
        let tracks = makeTracks(count: 2)
        _ = try LibraryStore(dataService: data).appendPlaylistTracks(tracks)
        let core = MockAudioPlayerCore()
        let effects = RecordingPlaybackEffects()
        let cover = HeldPlaybackArtwork(holdingNext: tracks[0].url)
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, playerCore: core, effects: effects, artworkProvider: cover)
        defer { cover.release() }
        if playingAlbum { coordinator.playAlbum(makeAlbum(with: tracks)) }
        else { coordinator.playPlaylistTrack(at: 0) }
        try #require(await waitUntil { cover.isWaiting })
        cover.release(with: NSImage(size: NSSize(width: 8, height: 8)))
        try #require(await waitUntil { coordinator.isPlaying && coordinator.currentArtwork != nil })
        core.confirmSeek(to: 15)
        coordinator.playerCoreDidChangeSeekTarget(to: 30)
        let start = effects.events.count

        try coordinator.removeTrackFromPlaylist(at: 0)

        #expect(coordinator.isPlaying == playingAlbum)
        #expect((coordinator.currentArtwork != nil) == playingAlbum)
        #expect(coordinator.duration == (playingAlbum ? tracks[0].duration : 0))
        #expect(coordinator.playbackProgressState.currentTime == (playingAlbum ? 15 : 0))
        #expect(coordinator.playbackProgressState.seekTarget == (playingAlbum ? 30 : nil))
        if playingAlbum {
            #expect(effects.events.count == start)
        } else {
            #expect(effects.events[start...].contains(.dock(false)))
            #expect(effects.events[start...].contains(.cleared))
        }
    }

    @Test("清空已暂停的专辑后退出旧会话，主动切歌从 Playlist 开始")
    func clearPausedAlbum() async throws {
        let data = try createTestDataService()
        let store = LibraryStore(dataService: data)
        let tracks = makeTracks(count: 3)
        _ = try store.appendPlaylistTracks([tracks[2]])
        let saved = try store.createAlbum(name: "Album", folderURL: nil, tracks: tracks)
        let album = try #require(saved)
        let collection = CollectionManager(libraryStore: store)
        let defaults = try #require(UserDefaults(suiteName: "ClearPausedAlbum.\(UUID())"))
        let core = MockAudioPlayerCore()
        let effects = RecordingPlaybackEffects()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: collection, dataService: data,
            playerCore: core, defaults: defaults, effects: effects)
        coordinator.playAlbum(album, startAt: 1)
        try #require(await waitUntil { coordinator.isPlaying })
        coordinator.pause()
        coordinator.toggleMute()
        coordinator.saveState()
        let session = PlaybackSessionStore(defaults: defaults)
        try #require(session.load()?.albumID == album.id)

        try coordinator.clearAllAlbums()
        #expect(!coordinator.hasPlaybackSession && coordinator.playbackStateManager.currentTrack == nil)
        #expect(coordinator.playbackOrder.history.isEmpty && !coordinator.canGoPrevious)
        #expect(effects.events.last == .cleared)
        try #require(await waitUntil { session.load()?.sourceKind == .playlist })
        #expect(session.load()?.albumID == nil && session.load()?.currentTrackID == nil)
        let reopenedCore = MockAudioPlayerCore()
        let reopened = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(libraryStore: store),
            dataService: data, playerCore: reopenedCore, defaults: defaults)
        #expect(await reopened.restoreState() == false)
        #expect(reopened.playbackStateManager.currentTrack == nil && !reopened.hasPlaybackSession)
        #expect(reopened.volume == 0 && reopenedCore.immediateVolume == 0)
        #expect(reopenedCore.loadTrackCallIDs.isEmpty)

        coordinator.next()
        #expect(await waitUntil { coordinator.isPlaying && coordinator.playbackStateManager.currentTrackID == tracks[2].id })
    }

    @Test("只读曲库写入失败时维持队列、选曲和播放")
    func failedWritesPreservePlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("test.store")
        let writable = try createSQLiteTestDataService(at: store)
        for (index, track) in makeTracks(count: 2).enumerated() {
            let record = SDTrack(from: track)
            record.isInPlaylist = true
            record.playlistOrder = index
            writable.insert(record)
        }
        try writable.save()
        let saved = try LibraryStore(dataService: writable).createAlbum(name: "Album", folderURL: nil, tracks: makeTracks(count: 2))
        let album = try #require(saved)
        let readOnly = try createSQLiteTestDataService(at: store, allowsSave: false)
        let core = MockAudioPlayerCore()
        let collection = CollectionManager(dataService: readOnly)
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: collection, dataService: readOnly,
            statisticsManager: MockStatisticsManager(), playerCore: core)
        coordinator.playPlaylistTrack(at: 0)
        try #require(await waitUntil { coordinator.isPlaying })
        let original = coordinator.playlistManager.tracks
        #expect(throws: AppError.self) { try coordinator.removeTrackFromPlaylist(at: 0) }
        #expect(throws: AppError.self) { try coordinator.clearPlaylist() }
        #expect(throws: AppError.self) { try coordinator.moveTrackInPlaylist(from: 1, to: 0) }
        let extra = root.appendingPathComponent("extra.mp3")
        try Data().write(to: extra)
        let add = await coordinator.addTracksToPlaylist(urls: [extra])
        #expect(add.failure != nil && add.newTracksCount == 0 && add.firstNewTrackIndex == nil)
        await #expect(throws: AppError.self) { try await collection.addAlbumFromPlaylist(name: "Failed", tracks: original) }
        #expect(collection.albums.map(\.id) == [album.id])
        #expect(coordinator.isPlaying && core.playCallCount == 1)
        #expect(coordinator.playbackStateManager.currentTrackID == original[0].id)
        #expect(coordinator.playlistManager.tracks == original)
        #expect(try writable.fetchPlaylistTracks().map(\.stableId) == original.map(\.id))
        coordinator.playAlbum(album, startAt: 1)
        try #require(await waitUntil { core.playCallCount == 2 })
        core.confirmSeek(to: 15)
        #expect(throws: AppError.self) { try coordinator.clearAllAlbums() }
        #expect(coordinator.isPlaying && core.getCurrentPlaybackTime() == 15)
        #expect(coordinator.playbackStateManager.currentTrackID == album.tracks[1].id)
        #expect(collection.albums.map(\.id) == [album.id])
        #expect(try writable.fetchAlbums().count == 1)
    }

    @Test("切歌等待时排序通过 ID 提交，连续下一首仅最后请求生效")
    func rapidNavigationAndReorder() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 4)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        core.loadDelay = .milliseconds(80)
        coordinator.next()
        coordinator.next()
        try coordinator.moveTrackInPlaylist(from: 2, to: 0)
        #expect(await waitUntil { core.playCallCount == 2 })
        #expect(coordinator.playbackStateManager.currentTrackID == tracks[2].id)
        #expect(core.loadTrackCallIDs.last == tracks[2].id)
        #expect(coordinator.playbackOrder.history == [tracks[0].id, tracks[2].id])
    }

    @Test("首次导入并重排后，播放显示的预览曲目", arguments: [false, true])
    func firstPlayUsesPreviewAfterReorder(shuffle: Bool) async throws {
        let data = try createTestDataService()
        let defaults = try #require(UserDefaults(suiteName: "Me2TuneFirstPlayTests.\(UUID())"))
        let core = MockAudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
                                              dataService: data, statisticsManager: MockStatisticsManager(),
                                              playerCore: core, defaults: defaults)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try ["A", "B", "C"].map { name in
            let url = directory.appendingPathComponent("\(name).mp3")
            try Data().write(to: url)
            return url
        }

        let result = await coordinator.addTracksToPlaylist(urls: urls)
        try #require(result.newTracksCount == 3)
        let preview = try #require(coordinator.playbackStateManager.currentTrack)
        #expect(preview.title == "A")
        #expect(core.loadTrackCallIDs.isEmpty)
        try coordinator.moveTrackInPlaylist(from: 1, to: 0)
        #expect(coordinator.playlistManager.tracks.map(\.title) == ["B", "A", "C"])
        #expect(coordinator.playbackStateManager.currentTrack?.id == preview.id)
        if shuffle { coordinator.toggleShuffle() }

        coordinator.play()
        try #require(await waitUntil { core.playCallCount == 1 })
        #expect(core.loadTrackCallIDs == [preview.id])
        #expect(coordinator.playbackStateManager.currentTrack?.id == preview.id)
        if shuffle {
            coordinator.next()
            try #require(await waitUntil { core.playCallCount == 2 })
            coordinator.next()
            try #require(await waitUntil { core.playCallCount == 3 })
            #expect(Set(coordinator.playbackOrder.history) == Set(coordinator.playlistManager.tracks.map(\.id)))
            #expect(coordinator.playbackOrder.history.count == 3)
        }
    }

    @Test("预览曲目加载失败后随机播放其余曲目", arguments: [false, true])
    func firstPreviewFailureKeepsShuffleRemainder(previewAtEnd: Bool) async throws {
        let order = PlaybackOrderState(shuffle: { ids in
            previewAtEnd ? Array(ids.suffix(1)) + Array(ids.dropLast()) : Array(ids.reversed())
        })
        let (coordinator, core, _) = try await playlistCoordinator(count: 3, playbackOrder: order)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playbackStateManager.handlePlaylistTracksAdded()
        try coordinator.moveTrackInPlaylist(from: 1, to: 0)
        coordinator.toggleShuffle()
        core.loadResults[tracks[0].id] = false
        #expect(coordinator.playbackStateManager.currentTrack?.id == tracks[0].id)
        #expect(core.loadTrackCallIDs.isEmpty)

        coordinator.play()
        try #require(await waitUntil { core.playCallCount == 1 })
        #expect(core.loadTrackCallIDs == [tracks[0].id, tracks[2].id])
        #expect(coordinator.isTrackFailed(tracks[0].id))
        #expect(order.history == [tracks[2].id])
        coordinator.next()
        try #require(await waitUntil { core.playCallCount == 2 })
        #expect(core.loadTrackCallIDs == [tracks[0].id, tracks[2].id, tracks[1].id])
        #expect(order.history == [tracks[2].id, tracks[1].id])
        #expect(!coordinator.canGoNext)
    }

    @Test("播放列表结束后重新播放从首曲开始")
    func playAfterPlaylistEndsStartsNewRound() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 3)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 2)
        try #require(await waitUntil { core.playCallCount == 1 })
        coordinator.playerCoreDecodingComplete(for: tracks[2])
        coordinator.playerCoreDidReachEnd()
        try #require(await waitUntil { core.pauseCallCount == 1 })
        try coordinator.moveTrackInPlaylist(from: 2, to: 1)
        await Task.yield()
        #expect(core.enqueueTrackCallIDs.isEmpty)
        coordinator.play()
        try #require(await waitUntil { core.playCallCount == 2 })
        #expect(core.loadTrackCallIDs == [tracks[2].id, tracks[0].id])
    }

    @Test("只记住随机开关，首次播放加载曲目且不提前自动播放")
    func shufflePreferenceAndFirstPlay() async throws {
        let (coordinator, core, defaults) = try await playlistCoordinator(count: 3)
        #expect(!coordinator.isShuffling)
        coordinator.toggleShuffle()
        #expect(defaults.bool(forKey: "shuffleEnabled"))
        #expect(core.playCallCount == 0)
        coordinator.play()
        #expect(await waitUntil { core.playCallCount == 1 })
        #expect(core.loadTrackCallIDs.count == 1)
        let data = try createTestDataService()
        let restored = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
                                           dataService: data, statisticsManager: MockStatisticsManager(),
                                           playerCore: MockAudioPlayerCore(), defaults: defaults)
        #expect(restored.isShuffling)
        #expect(restored.playbackOrder.history.isEmpty)
    }

    @Test("恢复保持暂停且随机历史重新建立，加载期间明确播放不丢失", arguments: [false, true])
    func restoredSessionStartsFreshRound(playWhileRestoring: Bool) async throws {
        let (original, core, defaults) = try await playlistCoordinator(count: 3)
        original.toggleShuffle()
        original.playPlaylistTrack(at: 1)
        #expect(await waitUntil { core.playCallCount == 1 })
        original.saveState()
        let data = try createTestDataService()
        let tracks = original.playlistManager.tracks
        for (index, track) in tracks.enumerated() {
            let stored = SDTrack(from: track)
            stored.isInPlaylist = true
            stored.playlistOrder = index
            data.insert(stored)
        }
        try data.save()
        let restoredCore = MockAudioPlayerCore()
        let restored = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
                                           dataService: data, statisticsManager: MockStatisticsManager(),
                                           playerCore: restoredCore, defaults: defaults)
        if playWhileRestoring {
            restoredCore.heldLoadIDs = [tracks[1].id]
            defer { restoredCore.releaseAllLoads() }
            let restoration = Task { await restored.restoreState() }
            #expect(await waitUntil { restoredCore.loadTrackCallIDs.count == 1 })
            restored.play()
            restoredCore.releaseLoads(for: tracks[1].id)
            #expect(await restoration.value)
        } else {
            #expect(await restored.restoreState())
            #expect(restoredCore.playCallCount == 0)
            #expect(restored.playbackOrder.history.isEmpty)
            restored.play()
        }
        #expect(restored.playbackStateManager.currentTrackID == tracks[1].id)
        #expect(restored.isShuffling)
        #expect(restoredCore.playCallCount == 1)
        #expect(restored.playbackOrder.history == [tracks[1].id])
        #expect(restoredCore.loadTrackCallIDs == [tracks[1].id])
    }

    @Test("恢复首曲读取失败后只在仍请求播放时播放下一首", arguments: ["none", "play", "pause"])
    func failedRestoreHonorsPlaybackIntent(_ action: String) async throws {
        let (coordinator, core, defaults) = try await playlistCoordinator(count: 2)
        let tracks = coordinator.playlistManager.tracks
        let session = PlaybackSessionStore(defaults: defaults)
        session.save(.init(sourceKind: .playlist, currentTrackID: tracks[0].id, volume: 0))
        core.heldLoadIDs = [tracks[0].id]
        core.loadResults[tracks[0].id] = false
        defer { core.releaseAllLoads(); session.clear() }

        let restoration = Task { await coordinator.restoreState() }
        try #require(await waitUntil { core.loadTrackCallIDs == [tracks[0].id] })
        if action != "none" { coordinator.play() }
        if action == "pause" { coordinator.pause() }
        #expect(core.playCallCount == 0)
        core.releaseLoads(for: tracks[0].id)
        _ = await restoration.value

        if action == "play" {
            try #require(await waitUntil { coordinator.isPlaying })
            #expect(core.loadTrackCallIDs == tracks.map(\.id))
            #expect(coordinator.playbackStateManager.currentTrackID == tracks[1].id)
            #expect(core.playCallCount == 1)
        } else {
            #expect(!coordinator.isPlaying && core.playCallCount == 0)
        }
    }

    @Test("加载开始前后切换随机再连续下一首，按最后请求前进", arguments: [false, true])
    func modeSwitchDuringRapidNext(waitForLoad: Bool) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 4)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        core.heldLoadIDs = [tracks[1].id, tracks[2].id]
        defer { core.releaseAllLoads() }
        coordinator.next()
        if waitForLoad { #expect(await waitUntil { core.loadTrackCallIDs.count == 2 }) }
        coordinator.toggleShuffle()
        coordinator.toggleShuffle()
        coordinator.next()
        #expect(coordinator.playbackOrder.requested?.id == tracks[2].id)
        #expect(await waitUntil { core.loadTrackCallIDs.last == tracks[2].id })
        core.releaseLoads(for: tracks[2].id)
        #expect(await waitUntil { core.playCallCount == 2 })
        core.releaseLoads(for: tracks[1].id)
        #expect(await waitUntil { core.completedLoadIDs.count == core.loadTrackCallIDs.count })
        #expect(coordinator.playbackStateManager.currentTrackID == tracks[2].id)
        #expect(coordinator.playbackOrder.history == [tracks[0].id, tracks[2].id])
        #expect(core.playCallCount == 2)
    }

    @Test("切换来源加载前后重复按播放仍保留点选曲目", arguments: [false, true], [false, true])
    func playDuringSourceLoad(shuffling: Bool, toAlbum: Bool) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 4)
        let album = makeAlbum(with: makeTracks(count: 4))
        if shuffling { coordinator.toggleShuffle() }
        if toAlbum { coordinator.playPlaylistTrack(at: 0) }
        else { coordinator.playAlbum(album) }
        #expect(await waitUntil { core.playCallCount == 1 })
        let target = toAlbum ? album.tracks[2] : coordinator.playlistManager.tracks[2]
        core.heldLoadIDs = [target.id]
        defer { core.releaseAllLoads() }
        if toAlbum { coordinator.playAlbum(album, startAt: 2) }
        else { coordinator.playPlaylistTrack(at: 2) }
        coordinator.play()
        #expect(coordinator.playbackOrder.requested?.id == target.id)
        #expect(await waitUntil { core.loadTrackCallIDs.count == 2 })
        coordinator.pause()
        coordinator.play()
        core.releaseLoads(for: target.id)
        #expect(await waitUntil { core.playCallCount == 2 })
        #expect(core.loadTrackCallIDs.count == 2)
        #expect(coordinator.playbackStateManager.currentTrackID == target.id)
        #expect(coordinator.playbackStateManager.playingSource == (toAlbum ? .album(album.id) : .playlist))
        #expect(coordinator.playbackOrder.history == [target.id])
    }

    @Test("回退加载期间删除更早历史，确认后仍能沿原路径前进")
    func deleteHistoryDuringPendingBack() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 4)
        let tracks = coordinator.playlistManager.tracks
        coordinator.toggleShuffle()
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        for count in 2...4 {
            coordinator.next()
            #expect(await waitUntil { core.playCallCount == count })
        }
        let history = coordinator.playbackOrder.history
        let previousID = history[2]
        core.heldLoadIDs = [previousID]
        defer { core.releaseAllLoads() }
        coordinator.previous()
        #expect(await waitUntil { core.loadTrackCallIDs.count == 5 })
        try coordinator.removeTrackFromPlaylist(at: 0)
        core.releaseLoads(for: previousID)
        #expect(await waitUntil { core.playCallCount == 5 })
        #expect(coordinator.playbackOrder.history == history.filter { $0 != tracks[0].id })
        coordinator.next()
        #expect(await waitUntil { core.playCallCount == 6 })
        #expect(coordinator.playbackStateManager.currentTrackID == history.last)
    }


    @Test("模式切换与连续回退、前进交叉时，只有最后请求落地", arguments: [false, true], [false, true])
    func crossedModeNavigation(waitForLoad: Bool, reverseDirection: Bool) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 6)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        for count in 2...4 {
            coordinator.next()
            #expect(await waitUntil { core.playCallCount == count })
        }
        let history = coordinator.playbackOrder.history
        core.heldLoadIDs = Set(tracks.map(\.id))
        defer { core.releaseAllLoads() }
        coordinator.previous() // Pending C in sequential mode.
        if waitForLoad { #expect(await waitUntil { core.loadTrackCallIDs.count == 5 }) }
        coordinator.toggleShuffle()
        coordinator.previous() // B, not the still-audible D.
        #expect(coordinator.playbackOrder.requested?.id == tracks[1].id)
        coordinator.toggleRepeatMode()
        coordinator.toggleShuffle()
        coordinator.previous() // A in sequential mode.
        coordinator.toggleShuffle()
        coordinator.toggleRepeatMode()
        coordinator.next() // B in history, manual next bypasses repeat-one.
        if reverseDirection {
            coordinator.next() // C
            coordinator.next() // D
        }
        let final = tracks[reverseDirection ? 3 : 1].id
        #expect(coordinator.playbackOrder.requested?.id == final)
        #expect(await waitUntil { core.loadTrackCallIDs.last == final })
        core.releaseLoads(for: final)
        #expect(await waitUntil { core.playCallCount == 5 })
        core.releaseAllLoads()
        #expect(await waitUntil { core.completedLoadIDs.count == core.loadTrackCallIDs.count })
        #expect(core.playCallCount == 5)
        #expect(coordinator.playbackStateManager.currentTrackID == final)
        #expect(coordinator.playbackOrder.history == history)
    }

    @Test("连续前进跨过历史末尾后不返回旧路径，过期加载不提交", arguments: [false, true])
    func rapidNextBeyondHistory(waitForLoad: Bool) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 8)
        let tracks = coordinator.playlistManager.tracks
        coordinator.toggleShuffle()
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.playCallCount == 1 })
        for count in 2...6 {
            coordinator.next()
            #expect(await waitUntil { core.playCallCount == count })
        }
        let history = coordinator.playbackOrder.history
        for count in 7...10 {
            coordinator.previous()
            #expect(await waitUntil { core.playCallCount == count })
        }
        #expect(coordinator.playbackStateManager.currentTrackID == history[1])
        core.heldLoadIDs = Set(tracks.map(\.id))
        defer { core.releaseAllLoads() }
        for id in history.dropFirst(2) {
            coordinator.next()
            #expect(coordinator.playbackOrder.requested?.id == id)
            if waitForLoad { #expect(await waitUntil { core.loadTrackCallIDs.last == id }) }
        }
        coordinator.next()
        let firstUnheard = try #require(coordinator.playbackOrder.requested?.id)
        #expect(!history.contains(firstUnheard))
        if waitForLoad { #expect(await waitUntil { core.loadTrackCallIDs.last == firstUnheard }) }
        let final = try #require(tracks.first { !history.contains($0.id) && $0.id != firstUnheard }?.id)
        coordinator.next()
        #expect(coordinator.playbackOrder.requested?.id == final)
        #expect(await waitUntil { core.loadTrackCallIDs.last == final })
        core.releaseLoads(for: final)
        #expect(await waitUntil { core.playCallCount == 11 })
        core.releaseAllLoads()
        #expect(await waitUntil { core.completedLoadIDs.count == core.loadTrackCallIDs.count })
        #expect(core.playCallCount == 11)
        #expect(coordinator.playbackStateManager.currentTrackID == final)
        #expect(coordinator.playbackOrder.history == Array(history.prefix(2)) + [final])
        #expect(!coordinator.canGoNext)
    }

    @Test("歌词定位保留暂停状态，确认后才更新进度，同句重播也通知")
    func lyricSeekConfirmation() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 2)
        coordinator.playPlaylistTrack(at: 0)
        try #require(await waitUntil { coordinator.isPlaying })
        let track = try #require(coordinator.playbackStateManager.currentTrack)
        coordinator.pause()
        core.automaticallyConfirmsSeek = false
        let revision = coordinator.playbackProgressState.seekRevision
        let playCount = core.playCallCount
        coordinator.seek(to: 20, trackID: track.id, metadataRevision: track.metadataRevision)
        #expect(core.seekRequests == [20])
        #expect(coordinator.playbackProgressState.seekRevision == revision)
        #expect(coordinator.playbackProgressState.currentTime == 0)
        core.confirmSeek(to: 20)
        #expect(coordinator.playbackProgressState.seekRevision == revision + 1)
        #expect(coordinator.playbackProgressState.currentTime == 20)
        coordinator.seek(to: 20, trackID: track.id, metadataRevision: track.metadataRevision)
        core.confirmSeek(to: 20)
        #expect(coordinator.playbackProgressState.seekRevision == revision + 2)
        #expect(!coordinator.isPlaying)
        #expect(core.playCallCount == playCount)
    }

    @Test("歌词定位拒绝过期曲目、版本、无效时间及不可定位状态")
    func lyricSeekValidation() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 2)
        #expect(!coordinator.canSeek)
        coordinator.playPlaylistTrack(at: 0)
        try #require(await waitUntil { coordinator.isPlaying })
        let track = try #require(coordinator.playbackStateManager.currentTrack)
        #expect(coordinator.canSeek)
        coordinator.seek(to: 20, trackID: UUID(), metadataRevision: track.metadataRevision)
        coordinator.seek(to: 20, trackID: track.id, metadataRevision: UUID())
        for time in [-1.0, .nan, .infinity, track.duration] {
            coordinator.seek(to: time, trackID: track.id, metadataRevision: track.metadataRevision)
        }
        core.canSeek = false
        #expect(!coordinator.canSeek)
        coordinator.seek(to: 20, trackID: track.id, metadataRevision: track.metadataRevision)
        core.canSeek = true
        #expect(coordinator.beginTagSave(for: track.url))
        #expect(!coordinator.canSeek)
        coordinator.seek(to: 20, trackID: track.id, metadataRevision: track.metadataRevision)
        coordinator.endTagSave()
        coordinator.playPlaylistTrack(at: 1)
        #expect(!coordinator.canSeek)
        try #require(await waitUntil { coordinator.playbackStateManager.currentTrackID != track.id })
        coordinator.seek(to: 20, trackID: track.id, metadataRevision: track.metadataRevision)
        #expect(core.seekRequests.isEmpty)
    }

    @Test("无效播放列表索引不改变当前来源或加载状态", arguments: [0, 2])
    func invalidPlaylistIndices(count: Int) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: count)
        let album = makeAlbum(with: makeTracks(count: 1))
        coordinator.playbackStateManager.switchToAlbum(album, selecting: 0)
        for index in [-1, count] {
            coordinator.playPlaylistTrack(at: index)
            try coordinator.removeTrackFromPlaylist(at: index)
        }
        #expect(coordinator.playbackStateManager.playingSource == .album(album.id))
        #expect(coordinator.playbackStateManager.currentTrack?.id == album.tracks[0].id)
        #expect(coordinator.playlistManager.count == count)
        #expect(core.loadTrackCallIDs.isEmpty)
        #expect(core.prepareCallCount == 0)
    }

    private func playlistCoordinator(count: Int, playbackOrder: PlaybackOrderState? = nil) async throws -> (PlaybackCoordinator, MockAudioPlayerCore, UserDefaults) {
        let data = try createTestDataService()
        for (index, track) in makeTracks(count: count).enumerated() {
            let stored = SDTrack(from: track)
            stored.isInPlaylist = true
            stored.playlistOrder = index
            data.insert(stored)
        }
        try data.save()
        let defaults = try #require(UserDefaults(suiteName: "Me2TuneShuffleTests.\(UUID())"))
        let core = MockAudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
                                              dataService: data, statisticsManager: MockStatisticsManager(),
                                              playerCore: core, defaults: defaults,
                                              playbackOrder: playbackOrder ?? PlaybackOrderState())
        return (coordinator, core, defaults)
    }


    @Test("Tag saving blocks paused, playing and preloaded sessions; manual play starts original track at zero", arguments: [false, true])
    func tagSavePlaybackGate(paused: Bool) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 3)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 1)
        #expect(await waitUntil { coordinator.isPlaying })
        coordinator.seek(to: 50)
        coordinator.playerCoreDecodingComplete(for: tracks[1])
        #expect(await waitUntil { !core.enqueueTrackCallIDs.isEmpty })
        if paused { coordinator.pause() }
        coordinator.toggleShuffle()
        coordinator.repeatMode = .one
        #expect(coordinator.hasPlaybackSession)
        let playCount = core.playCallCount
        let loadCount = core.loadTrackCallIDs.count
        #expect(coordinator.beginTagSave(for: tracks[1].url))
        #expect(!coordinator.beginTagSave(for: tracks[1].url))
        coordinator.play(); coordinator.next(); coordinator.previous(); coordinator.seek(to: 80)
        coordinator.playPlaylistTrack(at: 0)
        coordinator.playerCoreDecodingComplete(for: tracks[1])
        coordinator.playerCoreDidReachEnd()
        coordinator.playerCoreDecodingFailed(for: tracks[1], isCurrent: true)
        #expect(core.loadTrackCallIDs.count == loadCount)
        #expect(core.playCallCount == playCount)
        #expect(core.getCurrentPlaybackTime() == 0)
        #expect(!coordinator.isTrackFailed(tracks[1].id))
        #expect(coordinator.playbackStateManager.currentTrackID == tracks[1].id)
        coordinator.endTagSave()
        #expect(!coordinator.isPlaying)
        #expect(coordinator.isShuffling)
        #expect(coordinator.repeatMode == .one)
        #expect(coordinator.playbackOrder.history.isEmpty)
        coordinator.play()
        #expect(await waitUntil { core.playCallCount == playCount + 1 })
        #expect(core.loadTrackCallIDs.last == tracks[1].id)
        #expect(core.getCurrentPlaybackTime() == 0)
    }

    @Test("Tag saving invalidates a suspended load and explicit selection replaces restart target")
    func tagSaveSuspendedLoad() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 3)
        let tracks = coordinator.playlistManager.tracks
        core.heldLoadIDs = [tracks[1].id]
        coordinator.playPlaylistTrack(at: 1)
        #expect(await waitUntil { core.loadTrackCallIDs.count == 1 })
        #expect(coordinator.hasPlaybackSession)
        #expect(coordinator.beginTagSave(for: tracks[1].url))
        core.releaseAllLoads()
        #expect(await waitUntil { core.completedLoadIDs.count == 1 })
        #expect(core.playCallCount == 0)
        coordinator.endTagSave()
        coordinator.playPlaylistTrack(at: 2)
        #expect(await waitUntil { coordinator.isPlaying })
        coordinator.pause(); coordinator.play()
        #expect(core.loadTrackCallIDs == [tracks[1].id, tracks[2].id])
        #expect(coordinator.playbackStateManager.currentTrackID == tracks[2].id)
    }

    @Test("Saving another song preserves playback, position, preloading and automatic transitions", arguments: [false, true])
    func tagSaveOtherSong(paused: Bool) async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 3)
        let tracks = coordinator.playlistManager.tracks
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { coordinator.isPlaying })
        coordinator.seek(to: 50)
        if paused { coordinator.pause() }
        coordinator.playerCoreDecodingComplete(for: tracks[0])
        #expect(await waitUntil { core.enqueueTrackCallIDs == [tracks[1].id] })
        let history = coordinator.playbackOrder.history
        let prepareCount = core.prepareCallCount
        #expect(!coordinator.tagSaveStopsPlayback(for: tracks[1].url))
        #expect(coordinator.tagSaveStopsPlayback(for: tracks[0].url))
        #expect(coordinator.beginTagSave(for: tracks[1].url))
        #expect(coordinator.isSavingTags)
        #expect(!coordinator.isPlaybackBlockedForTagSave)
        #expect(coordinator.isPlaying == !paused)
        #expect(core.getCurrentPlaybackTime() == 50)
        #expect(core.prepareCallCount == prepareCount)
        #expect(coordinator.playbackOrder.history == history)
        coordinator.playerCoreDidUpdateTime(currentTime: 51, duration: 120)
        #expect(coordinator.playbackProgressState.currentTime == 51)
        // Events arriving while a different song is being saved must not be dropped.
        coordinator.playerCoreNowPlayingChanged(to: tracks[1])
        coordinator.playerCoreDecodingComplete(for: tracks[1])
        #expect(await waitUntil { core.enqueueTrackCallIDs == [tracks[1].id, tracks[2].id] })
        #expect(coordinator.playbackStateManager.currentTrackID == tracks[1].id)
        coordinator.endTagSave()
        #expect(core.prepareCallCount == prepareCount)
        #expect(coordinator.playbackOrder.history == history + [tracks[1].id])
    }

    @Test("Saving another song does not cancel a suspended load")
    func tagSaveOtherSongWhileLoading() async throws {
        let (coordinator, core, _) = try await playlistCoordinator(count: 2)
        let tracks = coordinator.playlistManager.tracks
        core.heldLoadIDs = [tracks[0].id]
        coordinator.playPlaylistTrack(at: 0)
        #expect(await waitUntil { core.loadTrackCallIDs.count == 1 })
        #expect(coordinator.beginTagSave(for: tracks[1].url))
        core.releaseAllLoads()
        #expect(await waitUntil { coordinator.isPlaying })
        #expect(core.loadTrackCallIDs == [tracks[0].id])
        coordinator.endTagSave()
    }

    @Test("读取慢列表时保存会话并响应播放、暂停和切换专辑", arguments: ["play", "pause", "album"])
    func commandsDuringPlaylistRead(_ action: String) async throws {
        let data = try createTestDataService()
        let tracks = makeTracks(count: 2)
        let gate = SuspensionGate()
        let playlist = PlaylistManager(libraryStore: LibraryStore(dataService: data), readPlaylist: {
            await gate.suspend()
            return PlaylistSnapshot(tracks: tracks, needsOrderRepair: false)
        })
        let core = MockAudioPlayerCore()
        let defaults = UserDefaults(suiteName: "Startup.\(UUID())")!
        let session = PlaybackSessionStore(defaults: defaults)
        defer { session.clear() }
        session.save(.init(sourceKind: .playlist, currentTrackID: tracks[1].id, volume: 0.3))
        let coordinator = PlaybackCoordinator(
            collectionManager: CollectionManager(dataService: data), playlistManager: playlist,
            statisticsManager: MockStatisticsManager(), playerCore: core, defaults: defaults,
            effects: RecordingPlaybackEffects(), artworkProvider: TestPlaybackArtwork()
        )
        let vm = PlayerViewModel(coordinator: coordinator)
        try await requireEventually { gate.isWaiting }
        #expect(vm.isRestoring && !vm.isPlaylistLoaded)
        #expect(vm.volume == 0.3)
        vm.volume = 0.5
        vm.play()
        if action == "pause" { vm.pause() }
        vm.saveState()
        #expect(session.load()?.currentTrackID == tracks[1].id)
        #expect(core.loadTrackCallIDs.isEmpty)
        if action == "album" {
            vm.playAlbum(makeAlbum(with: [tracks[0]]))
            #expect(!vm.isRestoring && !vm.isPlaylistLoaded)
        }
        gate.finish()
        try #require(await waitUntil { vm.isPlaylistLoaded && !core.loadTrackCallIDs.isEmpty })
        let selected = action == "album" ? tracks[0] : tracks[1]
        #expect(core.loadTrackCallIDs == [selected.id])
        #expect(vm.currentTrack?.id == selected.id)
        #expect(vm.volume == 0.5)
        #expect(core.playCallCount == (action == "pause" ? 0 : 1))
    }

    @Test("启动时只向可用曲库转发文件，故障时退出保留上次选择", arguments: [false, true])
    func openFilesAtStartup(failed: Bool) async throws {
        let (file, _) = try TrackTagServiceTests().setup("vorbis.flac")
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "library.store")
        if failed { try Data("Unreadable SQLite store".utf8).write(to: url) }
        let data = DataService(storeURL: url)
        try #require(data.isMigrationFailed == failed)
        let defaults = UserDefaults(suiteName: "FailedStore.\(UUID())")!
        let session = PlaybackSessionStore(defaults: defaults)
        defer { session.clear() }
        let savedID = UUID()
        session.save(.init(sourceKind: .playlist, currentTrackID: savedID, volume: 0.4))
        let core = MockAudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, playerCore: core, defaults: defaults)
        let player = PlayerViewModel(coordinator: coordinator)
        let delegate = AppDelegate()
        delegate.application(NSApp, open: [file])
        let connected = delegate.connectPlayer(player, library: data)
        try #require(connected == !failed)
        if connected {
            try await requireEventually { player.isPlaying }
            #expect(player.currentTrack?.url == file)
            #expect(core.playCallCount == 1)
            return
        }
        #expect(!delegate.application(NSApp, openFile: file.path))
        try #require(await waitUntil { player.restorationPhase == .completed })
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(session.load()?.currentTrackID == savedID)
        #expect(player.playlistManager.isEmpty)
        #expect(core.loadTrackCallIDs.isEmpty)
    }

    enum FinderAction: CaseIterable { case none, selectAlbum, remotePause, remotePauseWhilePaused }

    @Test("Finder 导入保留文件，后续点播专辑或系统暂停优先于自动播放", arguments: FinderAction.allCases)
    func finderAutoplay(_ action: FinderAction) async throws {
        let data = try createTestDataService()
        let gate = SuspensionGate()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp3")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let imported = SDTrack.makeSample(urlString: file.absoluteString).toAudioTrack()
        let playlist = PlaylistManager(libraryStore: LibraryStore(dataService: data), metadataLoader: { _ in
            await gate.suspend()
            return [imported]
        })
        let core = MockAudioPlayerCore()
        let effects = RecordingPlaybackEffects()
        let vm = PlayerViewModel(coordinator: PlaybackCoordinator(
            collectionManager: CollectionManager(dataService: data), playlistManager: playlist,
            statisticsManager: MockStatisticsManager(), playerCore: core,
            defaults: UserDefaults(suiteName: "Open.\(UUID())")!,
            effects: effects, artworkProvider: TestPlaybackArtwork()
        ))
        let album = makeAlbum(with: makeTracks(count: 1))
        let sendsPause = action == .remotePause || action == .remotePauseWhilePaused
        if sendsPause {
            try #require(await waitUntil { vm.isPlaylistLoaded })
            vm.playAlbum(album)
            try #require(await waitUntil { vm.isPlaying && effects.handlers != nil })
            if action == .remotePauseWhilePaused { vm.pause() }
        }
        let opening = Task { await vm.openFiles([file]) }
        try await requireEventually { gate.isWaiting }
        if action == .selectAlbum { vm.playAlbum(album) }
        if sendsPause { effects.handlers?.pause() }
        gate.finish()
        let result = await opening.value
        #expect(result.newTracksCount == 1)
        #expect(playlist.tracks.first?.id == imported.id)
        let expected = action == .none ? imported : album.tracks[0]
        try #require(await waitUntil { core.playCallCount == 1 })
        #expect(vm.currentTrack?.id == expected.id)
        #expect(core.loadTrackCallIDs == [expected.id])
        #expect(vm.isPlaying == !sendsPause)
    }

    @Test("首读失败不写入空列表，重试后按最新音量恢复原选择")
    func retryFailedPlaylistRead() async throws {
        let data = try createTestDataService()
        let store = LibraryStore(dataService: data)
        let tracks = try store.appendPlaylistTracks(makeTracks(count: 2))
        var reads = 0
        let playlist = PlaylistManager(libraryStore: store, readPlaylist: {
            reads += 1
            if reads == 1 { throw CocoaError(.fileReadUnknown) }
            return try await store.playlist()
        })
        let core = MockAudioPlayerCore()
        let defaults = UserDefaults(suiteName: "Retry.\(UUID())")!
        let session = PlaybackSessionStore(defaults: defaults)
        defer { session.clear() }
        session.save(.init(sourceKind: .playlist, currentTrackID: tracks[1].id, volume: 0.3))
        let coordinator = PlaybackCoordinator(
            collectionManager: CollectionManager(dataService: data), playlistManager: playlist,
            statisticsManager: MockStatisticsManager(), playerCore: core, defaults: defaults,
            effects: RecordingPlaybackEffects(), artworkProvider: TestPlaybackArtwork()
        )
        let vm = PlayerViewModel(coordinator: coordinator)
        try #require(await waitUntil { !vm.isRestoring })
        #expect(!vm.isPlaylistLoaded && playlist.loadError != nil)
        let result = await vm.addTracksToPlaylist(urls: [tracks[0].url])
        #expect(result.failure != nil)
        try vm.clearPlaylist()
        vm.volume = 0.6
        vm.saveState()
        #expect(session.load()?.currentTrackID == tracks[1].id)
        #expect(core.loadTrackCallIDs.isEmpty)
        await vm.retryPlaylistLoad()
        #expect(vm.isPlaylistLoaded && playlist.loadError == nil)
        #expect(playlist.tracks.map(\.id) == tracks.map(\.id))
        #expect(vm.volume == 0.6)
        #expect(core.loadTrackCallIDs == [tracks[1].id])
        #expect(core.playCallCount == 0)
    }

    private func makeTracks(count: Int) -> [AudioTrack] {
        (0..<count).map { index in
            AudioTrack(
                id: UUID(),
                url: URL(fileURLWithPath: "/tmp/test_track_\(index).mp3"),
                title: "Track \(index)",
                artist: nil,
                albumTitle: nil,
                duration: 120,
                format: .unknown
            )
        }
    }

    private func makeAlbum(with tracks: [AudioTrack]) -> Album {
        Album(
            id: UUID(),
            name: "Test Album",
            folderURL: URL(fileURLWithPath: "/tmp/test_album"),
            tracks: tracks
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        interval: Duration = .milliseconds(10),
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timeout {
            if condition() {
                return true
            }
            try? await Task.sleep(for: interval)
        }
        return condition()
    }
}

@MainActor
private final class MockStatisticsManager: StatisticsManagerProtocol {
    let statisticsRevision = 0
    private(set) var incrementCount = 0

    func incrementTodayPlayCount() async {
        incrementCount += 1
    }

    func fetchAggregatedStats(period: StatPeriod) async -> [DailyStatItem] {
        []
    }

    func fetchRecentStatistics(days: Int) async -> [DailyStatItem] {
        []
    }

    func cleanupOldData(keepDays: Int) {}
}

@MainActor
private final class MockAudioPlayerCore: AudioPlayerCoreProtocol {
    var canSeek = true
    weak var delegate: (any AudioPlayerCoreDelegate)?
    var isPlaying = false
    var repeatMode: RepeatMode = .off

    private var loadedTrack: AudioTrack?
    var loadResults: [UUID: Bool] = [:]
    var loadDelay: Duration?
    var heldLoadIDs: Set<UUID> = []
    private var heldLoads: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private(set) var completedLoadIDs: [UUID] = []

    func releaseLoads(for id: UUID) {
        heldLoadIDs.remove(id)
        for continuation in heldLoads.removeValue(forKey: id) ?? [] { continuation.resume() }
    }

    func releaseAllLoads() {
        for id in heldLoadIDs { releaseLoads(for: id) }
    }

    var automaticallyConfirmsSeek = true
    private(set) var seekRequests: [TimeInterval] = []
    private(set) var loadTrackCallIDs: [UUID] = []
    private(set) var enqueueTrackCallIDs: [UUID] = []
    private(set) var playCallCount = 0
    private(set) var pauseCallCount = 0
    private(set) var prepareCallCount = 0

    private var currentTime: TimeInterval = 0

    func loadTrack(_ track: AudioTrack, startingAt time: TimeInterval = 0) async -> Bool {
        loadedTrack = track
        loadTrackCallIDs.append(track.id)
        currentTime = time
        if let loadDelay {
            try? await Task.sleep(for: loadDelay)
        }
        if heldLoadIDs.contains(track.id) {
            await withCheckedContinuation { heldLoads[track.id, default: []].append($0) }
        }
        completedLoadIDs.append(track.id)
        return loadResults[track.id] ?? true
    }

    var enqueueGate: SuspensionGate?
    private(set) var cancelledEnqueues: [UUID] = []
    private(set) var submittedEnqueues: [UUID] = []

    func enqueueTrack(_ track: AudioTrack) async -> AudioEnqueueResult {
        enqueueTrackCallIDs.append(track.id)
        if let gate = enqueueGate {
            enqueueGate = nil
            await gate.suspend()
            if Task.isCancelled {
                cancelledEnqueues.append(track.id)
                return .failed
            }
        }
        submittedEnqueues.append(track.id)
        return .enqueued(track.id)
    }

    func play() {
        isPlaying = true
        playCallCount += 1
        delegate?.playerCoreDidUpdatePlaybackState(true)
        if let loadedTrack {
            self.loadedTrack = nil
            delegate?.playerCoreNowPlayingChanged(to: loadedTrack)
        }
    }

    func pause() {
        isPlaying = false
        pauseCallCount += 1
        delegate?.playerCoreDidUpdatePlaybackState(false)
    }

    func seek(to time: TimeInterval) {
        seekRequests.append(time)
        if automaticallyConfirmsSeek { confirmSeek(to: time) }
    }

    func confirmSeek(to time: TimeInterval) {
        currentTime = time
        delegate?.playerCoreDidConfirmSeek(to: time)
    }

    private(set) var immediateVolume: Double?
    func setVolume(_ volume: Double, immediately: Bool) {
        if immediately { immediateVolume = volume }
    }

    func prepareForTrackSwitch() {
        prepareCallCount += 1
        currentTime = 0
        loadedTrack = nil
        isPlaying = false
        delegate?.playerCoreDidUpdatePlaybackState(false)
    }

    func getCurrentPlaybackTime() -> TimeInterval {
        currentTime
    }

}
