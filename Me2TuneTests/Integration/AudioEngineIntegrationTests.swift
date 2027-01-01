//
//  AudioEngineIntegrationTests.swift
//  Me2TuneTests
//
//  Real SFBAudioEngine playback using generated silent audio, with no library dependencies.
//

import AppKit
import AVFoundation
import Foundation
import Observation
import SFBAudioEngine
import Testing
@testable import Me2Tune

@MainActor
@Suite("SFBAudioEngine 实际播放", .serialized)
struct AudioEngineIntegrationTests {
    @Test("改名后原路径无法播放，重新导入新路径可直读和缓冲")
    func renamedTrackNeedsReimport() async throws {
        let (url, _) = try TrackTagServiceTests().setup("vorbis.flac")
        let directory = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = await PlaylistManager(dataService: try createTestDataService())
        _ = await manager.addTracks(urls: [url])
        let track = try #require(manager.tracks.first)
        let moved = directory.appending(path: "renamed.flac")
        try FileManager.default.moveItem(at: url, to: moved)
        let result = await manager.addTracks(urls: [moved])
        #expect(result.newTracksCount == 1)
        #expect(manager.tracks.map(\.url) == [url, moved])
        let added = try #require(manager.tracks.last)
        #expect(added.id != track.id)
        let loader = AudioDecoderLoader()
        for buffered in [false, true] {
            await #expect(throws: (any Error).self) {
                let decoder = try await loader.decoder(for: track, bufferingEnabled: buffered)
                try decoder.open()
                try? decoder.close()
            }
            let decoder = try await loader.decoder(for: added, bufferingEnabled: buffered)
            try decoder.open()
            defer { try? decoder.close() }
            #expect(decoder.length > 0)
        }
    }

    @Test("软链接和实际文件遵守相同的 100 MiB 缓冲上限")
    func bufferingFileSize() throws {
        let (url, _) = try TrackTagServiceTests().setup("vorbis.flac")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let link = url.deletingLastPathComponent().appending(path: "link.flac")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let limit: UInt64 = 100 * 1024 * 1024
        for size in [limit, limit + 1] {
            try file.truncate(atOffset: size)
            for path in [url, link] {
                #expect(AudioDecoderLoader.canBuffer(path) == (size <= limit))
            }
        }
    }

    @Test("整文件缓冲失败时沿用直读，两个文件入口均在后台")
    func bufferingFallback() async throws {
        let track = try makeSilentTrack(seconds: 1)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let buffered = DispatchSemaphore(value: 0)
        let loader = AudioDecoderLoader { url, flags in
            #expect(!Thread.isMainThread)
            if flags.contains(.loadFilesInMemory) {
                buffered.signal()
                throw CocoaError(.fileReadUnknown)
            }
            #expect(buffered.wait(timeout: .now()) == .success)
            return try InputSource(for: url, flags: flags)
        }
        let decoder = try await loader.decoder(for: track, bufferingEnabled: true)
        try decoder.open()
        defer { try? decoder.close() }
        #expect(decoder.length > 0)
    }

    @Test("慢读时可立即切歌，迟到的成功或失败均不影响新曲", arguments: [false, true])
    func delayedReadAfterSwitch(fails: Bool) async throws {
        let slow = try makeSilentTrack(seconds: 2)
        let next = try makeSilentTrack(seconds: 2)
        defer { for track in [slow, next] { try? FileManager.default.removeItem(at: track.url) } }
        let read = HeldAudioRead(url: slow.url)
        let core = AudioPlayerCore(loader: read.loader(fails: fails))
        let spy = AudioCoreSpy()
        core.delegate = spy
        defer { read.release.signal(); core.prepareForTrackSwitch() }
        let reading = Task { await core.loadTrack(slow) }
        try #require(await waitUntil { read.hasStarted })
        core.prepareForTrackSwitch()
        core.setVolume(0, immediately: true)
        try #require(await core.loadTrack(next))
        read.release.signal()
        #expect(await reading.value == false)
        core.play()
        #expect(await waitUntil { spy.nowPlayingIDs == [next.id] })
        #expect(core.currentTrack?.id == next.id)
        #expect(spy.errors.isEmpty && spy.failures.isEmpty)
    }

    @Test("预载等待文件期间取消，不占用下一首位置")
    func cancelSlowEnqueue() async throws {
        let current = try makeSilentTrack(seconds: 4)
        let slow = try makeSilentTrack(seconds: 2)
        defer { for track in [current, slow] { try? FileManager.default.removeItem(at: track.url) } }
        let read = HeldAudioRead(url: slow.url)
        let core = AudioPlayerCore(loader: read.loader())
        defer { read.release.signal(); core.prepareForTrackSwitch() }
        try #require(await core.loadTrack(current))
        let enqueuing = Task { await core.enqueueTrack(slow) }
        try #require(await waitUntil { read.hasStarted })
        enqueuing.cancel()
        read.release.signal()
        #expect(await !enqueuing.value.enqueued)
        #expect(core.queuedTrackID == nil)
        #expect(await core.enqueueTrack(current).enqueued)
        #expect(core.queuedTrackID == current.id)
    }

    @Test("慢预载晚于曲终时继续播放，遇损坏曲跳到下一首", arguments: [false, true])
    func delayedSuccessorAfterEnd(corrupt: Bool) async throws {
        let tracks = try [0.4, 0.4, 1.2].map { try makeSilentTrack(seconds: $0) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        if corrupt {
            try Data([82, 73, 70, 70, 4, 0, 0, 0, 87, 65, 86, 69]).write(to: tracks[1].url)
        }
        let read = HeldAudioRead(url: tracks[1].url)
        let core = AudioPlayerCore(loader: read.loader())
        let data = try createTestDataService()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, statisticsManager: EngineTestStatistics(), playerCore: core)
        defer { read.release.signal(); core.prepareForTrackSwitch() }
        coordinator.setVolume(0, immediately: true)
        coordinator.playAlbum(Album(id: UUID(), name: "Slow", folderURL: nil, tracks: tracks))
        try #require(await waitUntil { read.hasStarted })
        try #require(await waitUntil { !coordinator.isPlaying && coordinator.playbackOrder.history == [tracks[0].id] })
        read.release.signal()
        let expected = corrupt ? [tracks[0].id, tracks[2].id] : tracks.map(\.id)
        // A paused decoder can enter the history without rendering any audio.
        try #require(await waitUntil {
            core.currentTrack?.id == tracks[2].id && core.isPlaying && core.getCurrentPlaybackTime() > 0.05
        })
        #expect(await waitUntil { coordinator.playbackOrder.history == expected && !coordinator.hasPlaybackSession })
        #expect(coordinator.isTrackFailed(tracks[1].id) == corrupt)
    }

    @Test("Opus in Ogg decodes with direct and buffered input", arguments: ["opus", "ogg", "oga"])
    func opusPlayback(_ ext: String) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try FileManager.default.copyItem(at: TrackTagServiceTests.fixtures.appendingPathComponent("opus.opus"), to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let track = TrackImportReader.read(url)
        for buffered in [false, true] {
            let decoder = try await AudioDecoderLoader().decoder(for: track, bufferingEnabled: buffered)
            try decoder.open()
            defer { try? decoder.close() }
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 1024))
            try decoder.decode(into: buffer)
            #expect(buffer.frameLength == 1024)
        }
    }

    @Test("首次导入并重排后真实引擎以静音播放预览曲目", arguments: [false, true])
    func firstPlayAfterReorderUsesPreview(delayStart: Bool) async throws {
        let tracks = try (0..<3).map { _ in try makeSilentTrack(seconds: 4) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        let data = try createTestDataService()
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, statisticsManager: EngineTestStatistics(), playerCore: core)
        defer { core.prepareForTrackSwitch() }
        let result = await coordinator.addTracksToPlaylist(urls: tracks.map(\.url))
        try #require(result.newTracksCount == 3)
        let preview = try #require(coordinator.playbackStateManager.currentTrack)
        try coordinator.moveTrackInPlaylist(from: 1, to: 0)
        #expect(coordinator.playlistManager.track(at: 0)?.id != preview.id)
        #expect(coordinator.playbackStateManager.currentTrack?.id == preview.id)

        coordinator.toggleMute()
        if delayStart { try await Task.sleep(for: .milliseconds(550)) }
        #expect(core.outputVolume == nil)
        coordinator.play()
        try #require(await waitUntil { core.currentTrack?.id == preview.id && core.getCurrentPlaybackTime() > 0.05 })
        #expect(core.outputVolume == 0)
        #expect(coordinator.playbackStateManager.currentTrack?.id == preview.id)
    }

    @Test("真实输出在首次加载时使用最新音量，滑块合并，静音立即生效")
    func initialVolumeAndMute() async throws {
        let track = try makeSilentTrack(seconds: 3)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let data = try createTestDataService()
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, playerCore: core)
        let viewModel = PlayerViewModel(coordinator: coordinator)
        defer { core.prepareForTrackSwitch() }

        viewModel.volume = 0.25
        #expect(core.outputVolume == nil)
        try #require(await core.loadTrack(track))
        #expect(core.outputVolume == 0.25)

        viewModel.volume = 0.75
        viewModel.volume = 0.5
        #expect(core.outputVolume == 0.25)
        try #require(await waitUntil { core.outputVolume == 0.5 })
        viewModel.volume = 0.25
        viewModel.toggleMute()
        #expect(core.outputVolume == 0)
        try await Task.sleep(for: .milliseconds(550))
        #expect(core.outputVolume == 0)
        viewModel.toggleMute()
        #expect(viewModel.volume == 0.25)
        #expect(core.outputVolume == 0.25)
    }

    @Test("慢封面期间保留手动暂停与恢复意图", arguments: [false, true])
    func explicitLoadWaitsForArtwork(restoring: Bool) async throws {
        let track = try makeSilentTrack(seconds: 3)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let data = try createTestDataService()
        let record = SDTrack(from: track)
        record.isInPlaylist = true
        record.playlistOrder = 0
        data.insert(record)
        try data.save()
        let suite = "SlowCover.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = AudioPlayerCore()
        let cover = HeldPlaybackArtwork(holdingNext: track.url)
        let effects = RecordingPlaybackEffects()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, playerCore: core, defaults: defaults, effects: effects, artworkProvider: cover)
        defer { cover.release(); core.prepareForTrackSwitch() }
        let restore: Task<Bool, Never>?
        if restoring {
            PlaybackSessionStore(defaults: defaults).save(.init(sourceKind: .playlist, currentTrackID: track.id,
                                                                 albumID: nil, volume: 0))
            restore = Task { await coordinator.restoreState() }
        } else {
            restore = nil
            coordinator.playPlaylistTrack(at: 0)
        }
        try #require(await waitUntil { cover.isWaiting })
        #expect(!core.isPlaying && coordinator.playbackStateManager.currentTrackID == track.id)
        if restoring { #expect(core.outputVolume == 0) }
        if restoring { coordinator.play() } else { coordinator.pause() }
        #expect(!core.isPlaying)
        let image = NSImage(size: NSSize(width: 8, height: 8))
        cover.release(with: image)
        if let restore { #expect(await restore.value) }
        try #require(await waitUntil { effects.events.contains(.commandsReady) })
        #expect(core.isPlaying == restoring && coordinator.currentArtwork === image)
        core.setVolume(0)
        coordinator.play()
        #expect(await waitUntil { core.getCurrentPlaybackTime() > 0.05 })
    }

    @Test("Saving preloaded tags preserves playback and activation uses refreshed metadata", arguments: TrackTagServiceTests.names)
    func savePreloadedTags(_ name: String) async throws {
        let first = try makeSilentTrack(seconds: 4)
        let (url, service) = try TrackTagServiceTests().setup(name)
        defer {
            try? FileManager.default.removeItem(at: first.url)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        if url.pathExtension == "m4a" {
            // Use the platform encoder for native playback; metadata-only fixtures also
            // contain very short ffmpeg streams that CoreAudio's callback reader rejects.
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
            let codec = name == "aac.m4a" ? kAudioFormatMPEG4AAC : kAudioFormatAppleLossless
            let output = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: codec,
                AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2])
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 13_230))
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 { buffer.floatChannelData?[channel].initialize(repeating: 0, count: Int(buffer.frameLength)) }
            try output.write(from: buffer)
        }
        let next = TrackImportReader.read(url)
        let data = try createTestDataService()
        for (index, track) in [first, next].enumerated() {
            let stored = SDTrack(from: track)
            stored.isInPlaylist = true; stored.playlistOrder = index
            data.insert(stored)
        }
        try data.save()
        let cache = ArtworkCacheService(cacheDirectory: url.deletingLastPathComponent().appendingPathComponent("artwork"))
        let core = AudioPlayerCore()
        let collection = CollectionManager(dataService: data)
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: collection,
            dataService: data, statisticsManager: EngineTestStatistics(), playerCore: core, artworkProvider: cache)
        coordinator.playPlaylistTrack(at: 0)
        defer { core.prepareForTrackSwitch() }
        try #require(await waitUntil { coordinator.isPlaying })
        // Submit the successor early so the test does not depend on catching the
        // final audio buffer's brief preload interval during host-app startup.
        coordinator.playerCoreDecodingComplete(for: first)
        try #require(await waitUntil { core.queuedTrackID == next.id && core.getCurrentPlaybackTime() > 0 })
        core.setVolume(0)
        let position = core.getCurrentPlaybackTime()
        #expect(coordinator.beginTagSave(for: url))
        #expect(!coordinator.isPlaybackBlockedForTagSave)
        let snapshot = try await service.read(url: url)
        let jpeg = try Data(contentsOf: TrackTagServiceTests.fixtures.appendingPathComponent("cover.jpg"))
        let receipt = try await service.save(trackID: next.id, baseline: snapshot,
            patch: TagPatch(fields: ["TITLE": "Saved while queued"], artworkChanged: true, artwork: jpeg))
        let saved = try await service.readLibraryMetadata(url: url)
        let lyrics = LyricsCacheService(cacheDirectory: url.deletingLastPathComponent().appending(path: "lyrics"))
        let synchronizer = TagMetadataSynchronizer(store: LibraryStore(dataService: data), collectionManager: collection,
                                                 playback: coordinator, artworkProvider: cache, lyricsCache: lyrics)
        try await synchronizer.synchronize(id: next.id, snapshot: saved)
        try await service.finishSave(receipt: receipt)
        coordinator.endTagSave()
        #expect(core.isPlaying)
        #expect(core.getCurrentPlaybackTime() >= position)
        #expect(await waitUntil { coordinator.playbackOrder.history == [first.id, next.id] && !coordinator.isPlaying })
        #expect(coordinator.playbackStateManager.currentTrack?.title == "Saved while queued")
        #expect(await waitUntil { coordinator.currentArtwork != nil })
        #expect(!coordinator.isTrackFailed(next.id))
    }

    @Test("Tag save stops current and preloaded playback; manual replay starts a fresh session", arguments: [false, true])
    func stopBeforeTagSave(playing: Bool) async throws {
        let first = try makeSilentTrack(seconds: 4)
        let next = try makeSilentTrack(seconds: 4)
        defer {
            try? FileManager.default.removeItem(at: first.url)
            try? FileManager.default.removeItem(at: next.url)
        }
        let core = AudioPlayerCore()
        #expect(await core.loadTrack(first))
        #expect(await core.enqueueTrack(next).enqueued)
        core.setVolume(0)
        if playing {
            core.play()
            #expect(await waitUntil { core.getCurrentPlaybackTime() > 0 })
        }
        core.prepareForTrackSwitch()
        #expect(!core.isPlaying)
        #expect(core.queuedTrackID == nil)
        #expect(core.getCurrentPlaybackTime() == 0)
        // A new session must remain usable and keep the user's volume.
        #expect(await core.loadTrack(first))
        #expect(core.outputVolume == 0)
        core.play()
        #expect(await waitUntil { core.getCurrentPlaybackTime() > 0 })
        core.prepareForTrackSwitch()
    }

    @Test("真实引擎歌词定位：暂停重播与连续点击以最终确认位置为准")
    func lyricSeekingThroughCoordinator() async throws {
        let track = try makeSilentTrack(seconds: 4)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let data = try createTestDataService()
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, statisticsManager: EngineTestStatistics(), playerCore: core)
        #expect(!coordinator.canSeek)
        coordinator.playAlbum(Album(id: UUID(), name: "Lyrics", folderURL: nil, tracks: [track]))
        defer { core.prepareForTrackSwitch() }
        core.setVolume(0)
        try #require(await waitUntil { coordinator.canSeek && core.getCurrentPlaybackTime() > 0.05 })
        coordinator.pause()
        let revision = coordinator.playbackProgressState.seekRevision
        coordinator.seek(to: 1, trackID: track.id, metadataRevision: track.metadataRevision)
        try #require(await waitUntil { coordinator.playbackProgressState.seekRevision == revision + 1 })
        #expect(abs(coordinator.playbackProgressState.currentTime - 1) < 0.02)
        #expect(!coordinator.isPlaying)
        coordinator.seek(to: 1, trackID: track.id, metadataRevision: track.metadataRevision)
        try #require(await waitUntil { coordinator.playbackProgressState.seekRevision == revision + 2 })
        coordinator.seek(to: 2, trackID: track.id, metadataRevision: track.metadataRevision)
        coordinator.seek(to: 3, trackID: track.id, metadataRevision: track.metadataRevision)
        try #require(await waitUntil { abs(coordinator.playbackProgressState.currentTime - 3) < 0.02 })
        #expect(!core.isPlaying)
        core.prepareForTrackSwitch()
        #expect(!coordinator.canSeek)
    }

    @Test("进度条松手后保持最后点击的位置直到引擎确认", arguments: [false, true])
    func progressBarHandoff(paused: Bool) async throws {
        let track = try makeSilentTrack(seconds: 6)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let data = try createTestDataService()
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, statisticsManager: EngineTestStatistics(), playerCore: core)
        let progress = coordinator.playbackProgressState
        defer { core.prepareForTrackSwitch() }
        coordinator.playAlbum(Album(id: UUID(), name: "Seek", folderURL: nil, tracks: [track]))
        try #require(await waitUntil { coordinator.canSeek && core.getCurrentPlaybackTime() > 0.05 })
        if paused { coordinator.pause() }

        let revision = progress.seekRevision
        let confirmedTime = progress.currentTime
        coordinator.seek(to: 4)
        #expect(progress.progressBarTime == 4)
        coordinator.seek(to: 2)
        #expect(progress.progressBarTime == 2)
        #expect(progress.currentTime == confirmedTime)
        #expect(progress.seekRevision == revision)
        try #require(await waitUntil { progress.seekRevision == revision + 1 })
        #expect(abs(progress.currentTime - 2) < 0.1)
        #expect(progress.progressBarTime == progress.currentTime)
        #expect(core.isPlaying == !paused)
    }

    @Test("暂停跳转、连续跳转及原地跳转均确认实际位置")
    func pausedAndRapidSeeking() async throws {
        let track = try makeSilentTrack(seconds: 4)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        #expect(await core.loadTrack(track))
        core.setVolume(0)
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { core.getCurrentPlaybackTime() > 0.05 })
        core.pause()
        core.seek(to: 1)
        #expect(await waitUntil { spy.seekTimes.count == 1 })
        #expect(abs((spy.seekTimes.last ?? -1) - 1) < 0.02)
        #expect(!core.isPlaying)
        core.seek(to: 1)
        #expect(await waitUntil { spy.seekTimes.count == 2 })
        core.seek(to: 2)
        core.seek(to: 3)
        #expect(await waitUntil { abs((spy.seekTimes.last ?? -1) - 3) < 0.02 })
        #expect(!core.isPlaying)
        let count = spy.seekTimes.count
        core.seek(to: .nan)
        core.seek(to: -1)
        try await Task.sleep(for: .milliseconds(80))
        #expect(spy.seekTimes.count == count)
        #expect(spy.errors.isEmpty)
    }

    @Test("播放中跳转保持播放且越界跳转被限制到末帧")
    func playingAndClampedSeeking() async throws {
        let track = try makeSilentTrack(seconds: 4)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        #expect(await core.loadTrack(track))
        core.setVolume(0)
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { core.getCurrentPlaybackTime() > 0.05 })
        core.seek(to: 1)
        #expect(await waitUntil { !spy.seekTimes.isEmpty })
        #expect(core.isPlaying)
        core.pause()
        core.seek(to: 100)
        #expect(await waitUntil { spy.seekTimes.count == 2 })
        let last = try #require(spy.seekTimes.last)
        #expect(last < 4 && last > 3.99)
        #expect(!core.isPlaying)
    }

    @Test("同格式和不同采样率的短音频顺序切换并结束", arguments: [44_100.0, 48_000.0])
    func shortTrackTransition(nextSampleRate: Double) async throws {
        let first = try makeSilentTrack(seconds: 0.25)
        let next = try makeSilentTrack(seconds: 0.25, sampleRate: nextSampleRate)
        defer {
            try? FileManager.default.removeItem(at: first.url)
            try? FileManager.default.removeItem(at: next.url)
        }
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        #expect(await core.loadTrack(first))
        #expect(await core.enqueueTrack(next).enqueued)
        core.setVolume(0)
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { spy.endCount == 1 })
        #expect(spy.nowPlayingIDs == [first.id, next.id])
        #expect(spy.decodedIDs == [first.id, next.id])
        #expect(!core.isPlaying)
        #expect(spy.errors.isEmpty)
    }

    @Test("手动切歌后旧引擎事件不能覆盖新曲目")
    func manualSwitchDiscardsOldEvents() async throws {
        let first = try makeSilentTrack(seconds: 0.1)
        let next = try makeSilentTrack(seconds: 2)
        defer {
            try? FileManager.default.removeItem(at: first.url)
            try? FileManager.default.removeItem(at: next.url)
        }
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        #expect(await core.loadTrack(first))
        core.setVolume(0)
        core.play()
        core.prepareForTrackSwitch()
        #expect(await core.loadTrack(next))
        spy.nowPlayingIDs.removeAll()
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { core.getCurrentPlaybackTime() > 0.15 })
        #expect(core.currentTrack?.id == next.id)
        #expect(spy.nowPlayingIDs.allSatisfy { $0 == next.id })
        #expect(spy.endCount == 0)
    }

    @Test("自动预加载连续三首短音频，不重复播放")
    func automaticThreeTrackPlayback() async throws {
        let tracks = try (0..<3).map { _ in try makeSilentTrack(seconds: 0.15) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        spy.onDecoded = { [weak core] track in
            guard let index = tracks.firstIndex(where: { $0.id == track.id }), index + 1 < tracks.count else { return }
            Task { @MainActor in _ = await core?.enqueueTrack(tracks[index + 1]) }
        }
        #expect(await core.loadTrack(tracks[0]))
        core.setVolume(0)
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { spy.endCount == 1 })
        #expect(spy.nowPlayingIDs == tracks.map(\.id))
        #expect(spy.decodedIDs == tracks.map(\.id))
    }

    @Test("同曲的三个播放实例连续循环")
    func repeatedPlaybackInstances() async throws {
        let track = try makeSilentTrack(seconds: 0.15)
        defer { try? FileManager.default.removeItem(at: track.url) }
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        var completed = 0
        spy.onDecoded = { [weak core] item in
            completed += 1
            if completed < 3 { Task { @MainActor in _ = await core?.enqueueTrack(item) } }
        }
        #expect(await core.loadTrack(track))
        core.setVolume(0)
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { spy.endCount == 1 })
        #expect(spy.nowPlayingIDs == Array(repeating: track.id, count: 3))
        #expect(spy.decodedIDs.count == 3)
    }

    @Test("预加载损坏文件不终止当前曲目，可继续入队后继")
    func corruptedPreloadDoesNotStopCurrentTrack() async throws {
        let first = try makeSilentTrack(seconds: 1)
        let bad = try makeSilentTrack(seconds: 0.2)
        let next = try makeSilentTrack(seconds: 0.2)
        defer {
            for item in [first, bad, next] { try? FileManager.default.removeItem(at: item.url) }
        }
        try Data([82, 73, 70, 70, 4, 0, 0, 0, 87, 65, 86, 69]).write(to: bad.url)
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        #expect(await core.loadTrack(first))
        #expect(await core.enqueueTrack(bad).enqueued)
        core.setVolume(0)
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { !spy.failures.isEmpty })
        #expect(spy.failures.first?.0 == bad.id)
        #expect(spy.failures.first?.1 == false)
        #expect(core.isPlaying)
        #expect(core.currentTrack?.id == first.id)
        #expect(await core.enqueueTrack(next).enqueued)
        #expect(await waitUntil { spy.endCount == 1 })
        #expect(spy.nowPlayingIDs == [first.id, next.id])
    }

    @Test("损坏 WAV 经异步解码中止回调报告失败")
    func corruptedAudioReportsDecoderFailure() async throws {
        let track = try makeSilentTrack(seconds: 1)
        defer { try? FileManager.default.removeItem(at: track.url) }
        try Data([82, 73, 70, 70, 4, 0, 0, 0, 87, 65, 86, 69]).write(to: track.url)
        let spy = AudioCoreSpy()
        let core = AudioPlayerCore()
        core.delegate = spy
        _ = await core.loadTrack(track)
        core.setVolume(0)
        core.play()
        defer { core.pause() }
        #expect(await waitUntil { !spy.failures.isEmpty })
        #expect(spy.failures.first?.0 == track.id)
        #expect(spy.failures.first?.1 == true)
        #expect(spy.endCount == 0)
    }

    @Test("M4A 分组不会覆盖内嵌歌词")
    func mp4GroupingDoesNotReplaceLyrics() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let output = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ])
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 4410))
            buffer.frameLength = 4410
            for channel in 0..<Int(buffer.format.channelCount) {
                buffer.floatChannelData?[channel].initialize(repeating: 0, count: Int(buffer.frameLength))
            }
            try output.write(from: buffer)
        }
        let audioFile = try SFBAudioEngine.AudioFile(readingPropertiesAndMetadataFrom: url)
        audioFile.metadata.lyrics = "[00:00.00]Expected lyrics"
        audioFile.metadata.grouping = "Different grouping text"
        try audioFile.writeMetadata()
        let reader = FileMetadataReader()
        let result = await reader.metadata(for: url, includingArtworkData: false)
        #expect(result?.lyricsText == "[00:00.00]Expected lyrics")
    }

    @Test("随机专辑真实播放一轮不重不漏，末尾停止且再次播放重新开始")
    func shuffledAlbumRound() async throws {
        let tracks = try (0..<4).map { _ in try makeSilentTrack(seconds: 0.2) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        let data = try createTestDataService()
        let defaults = try #require(UserDefaults(suiteName: "Me2TuneShuffleEngine.\(UUID())"))
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
                                              dataService: data, statisticsManager: EngineTestStatistics(),
                                              playerCore: core, defaults: defaults)
        coordinator.toggleShuffle()
        coordinator.playAlbum(Album(id: UUID(), name: "Shuffle", folderURL: nil, tracks: tracks), startAt: 1)
        defer { core.prepareForTrackSwitch() }
        #expect(await waitUntil { !coordinator.playbackOrder.history.isEmpty })
        core.setVolume(0)
        try #require(await waitUntil { coordinator.playbackOrder.history.count == 4 && !coordinator.hasPlaybackSession })
        #expect(coordinator.playbackOrder.history.first == tracks[1].id)
        #expect(Set(coordinator.playbackOrder.history) == Set(tracks.map(\.id)))
        #expect(!coordinator.canGoNext)
        coordinator.play()
        #expect(await waitUntil {
            coordinator.isPlaying && coordinator.playbackOrder.history.count == 1 && core.getCurrentPlaybackTime() > 0.03
        })
    }

    @Test("末曲首次显示停止时立即重播，迟到的结束通知不吞掉播放请求")
    func replayOnFirstStop() async throws {
        let tracks = try [0.7, 0.5].map { try makeSilentTrack(seconds: $0) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        let data = try createTestDataService()
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
            dataService: data, statisticsManager: EngineTestStatistics(), playerCore: core)
        defer { core.prepareForTrackSwitch() }
        coordinator.setVolume(0, immediately: true)
        coordinator.playAlbum(Album(id: UUID(), name: "Replay", folderURL: nil, tracks: tracks), startAt: 1)
        try #require(await waitUntil { coordinator.isPlaying && core.getCurrentPlaybackTime() > 0.05 })

        // Act on the first main-actor turn after the visible playback state changes.
        withObservationTracking {
            _ = coordinator.isPlaying
        } onChange: {
            Task { @MainActor in
                #expect(!coordinator.hasPlaybackSession)
                coordinator.play()
            }
        }
        #expect(await waitUntil {
            core.currentTrack?.id == tracks[0].id && coordinator.isPlaying && core.getCurrentPlaybackTime() > 0.05
        })
    }

    @Test("已预加载后切换随机不重载当前音频且只保留一首后继")
    func shuffleToggleRetainsSubmittedAudio() async throws {
        let tracks = try (0..<3).map { _ in try makeSilentTrack(seconds: 0.7) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        let data = try createTestDataService()
        let defaults = try #require(UserDefaults(suiteName: "Me2TuneShuffleEngine.\(UUID())"))
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
                                              dataService: data, statisticsManager: EngineTestStatistics(),
                                              playerCore: core, defaults: defaults)
        coordinator.playAlbum(Album(id: UUID(), name: "Modes", folderURL: nil, tracks: tracks))
        defer { core.prepareForTrackSwitch() }
        #expect(await waitUntil { core.getCurrentPlaybackTime() > 0.15 })
        core.setVolume(0)
        #expect(await waitUntil { core.queuedTrackID == tracks[1].id })
        let position = core.getCurrentPlaybackTime()
        coordinator.toggleShuffle()
        coordinator.toggleShuffle()
        coordinator.toggleShuffle()
        #expect(core.getCurrentPlaybackTime() >= position)
        #expect(core.currentTrack?.id == tracks[0].id)
        #expect(core.isPlaying)
        #expect(await waitUntil { coordinator.playbackOrder.history.count == 3 && !coordinator.isPlaying })
        #expect(coordinator.playbackOrder.history == tracks.map(\.id))
    }

    @Test("删除已预加载歌曲后真实引擎恢复暂停位置且不播放被删歌曲")
    func removePreloadedTrackPreservesPausedPosition() async throws {
        let tracks = try (0..<3).map { _ in try makeSilentTrack(seconds: 1.2) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        let data = try createTestDataService()
        for (index, track) in tracks.enumerated() {
            let stored = SDTrack(from: track)
            stored.isInPlaylist = true
            stored.playlistOrder = index
            data.insert(stored)
        }
        try data.save()
        let defaults = try #require(UserDefaults(suiteName: "Me2TuneShuffleEngine.\(UUID())"))
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: CollectionManager(dataService: data),
                                              dataService: data, statisticsManager: EngineTestStatistics(),
                                              playerCore: core, defaults: defaults)
        coordinator.playPlaylistTrack(at: 0)
        defer { core.prepareForTrackSwitch() }
        #expect(await waitUntil { core.getCurrentPlaybackTime() > 0.2 })
        core.setVolume(0)
        #expect(await waitUntil { core.queuedTrackID == tracks[1].id })
        coordinator.pause()
        let position = core.getCurrentPlaybackTime()
        try coordinator.removeTrackFromPlaylist(at: 1)
        #expect(await waitUntil { abs(core.getCurrentPlaybackTime() - position) < 0.03 })
        #expect(!core.isPlaying)
        coordinator.play()
        #expect(await waitUntil { coordinator.playbackOrder.history.last == tracks[2].id && !coordinator.isPlaying })
        #expect(!coordinator.playbackOrder.history.contains(tracks[1].id))
    }

    @Test("真实引擎清空专辑目录只停止专辑播放", arguments: [true, false])
    func clearAlbumsDuringPlayback(playingAlbum: Bool) async throws {
        let tracks = try [3.0, 1.2, 3.0].map { try makeSilentTrack(seconds: $0) }
        defer { for track in tracks { try? FileManager.default.removeItem(at: track.url) } }
        let data = try createTestDataService()
        let store = LibraryStore(dataService: data)
        let collection = CollectionManager(libraryStore: store)
        _ = try await collection.addAlbumFromPlaylist(name: "Album", tracks: tracks)
        let album = try #require(collection.albums.first)
        if !playingAlbum { _ = try store.appendPlaylistTracks(tracks) }
        let core = AudioPlayerCore()
        let coordinator = await makeTestPlaybackCoordinator(collectionManager: collection, dataService: data, playerCore: core)
        let vm = PlayerViewModel(coordinator: coordinator)
        defer { core.prepareForTrackSwitch() }

        if playingAlbum { vm.playAlbum(album, startAt: 1) } else { vm.playPlaylistTrack(at: 1) }
        try #require(await waitUntil { core.isPlaying && core.getCurrentPlaybackTime() > 0.05 && core.queuedTrackID == tracks[2].id })
        let position = core.getCurrentPlaybackTime()
        try vm.clearAllAlbums()
        #expect(collection.albums.isEmpty)
        #expect(try await store.albums().isEmpty)
        if playingAlbum {
            #expect(!core.isPlaying && core.queuedTrackID == nil && vm.currentTrack == nil)
            #expect(!coordinator.canGoNext && !coordinator.canGoPrevious)
            vm.next()
            vm.previous()
            try await Task.sleep(for: .seconds(1.3))
            #expect(!core.isPlaying && !coordinator.hasPlaybackSession && vm.currentTrack == nil)
        } else {
            #expect(core.queuedTrackID == tracks[2].id && vm.currentTrack?.id == tracks[1].id)
            try #require(await waitUntil { vm.currentTrack?.id == tracks[1].id && core.getCurrentPlaybackTime() > position })
            vm.next()
            try #require(await waitUntil { core.isPlaying && core.currentTrack?.id == tracks[2].id })
            vm.previous()
            #expect(await waitUntil { core.isPlaying && core.currentTrack?.id == tracks[1].id })
        }
    }

    private func makeSilentTrack(seconds: Double, sampleRate: Double = 44_100) throws -> AudioTrack {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let frames = AVAudioFrameCount(seconds * sampleRate)
        do {
            let output = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            for channel in 0..<2 {
                buffer.floatChannelData?[channel].initialize(repeating: 0, count: Int(frames))
            }
            try output.write(from: buffer)
        }
        return AudioTrack(id: UUID(), url: url, title: url.lastPathComponent,
                          artist: nil, albumTitle: nil, duration: seconds, format: .unknown)
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(5) {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

/// Hold only the synchronous SFB input call, leaving the player free to handle commands.
private struct HeldAudioRead: Sendable {
    let url: URL
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    var hasStarted: Bool { started.wait(timeout: .now()) == .success }

    func loader(fails: Bool = false) -> AudioDecoderLoader {
        AudioDecoderLoader { sourceURL, flags in
            #expect(!Thread.isMainThread)
            if sourceURL == url {
                if fails && flags.contains(.loadFilesInMemory) { throw CocoaError(.fileReadUnknown) }
                started.signal()
                #expect(release.wait(timeout: .now() + 5) == .success)
                if fails { throw CocoaError(.fileReadUnknown) }
            }
            return try InputSource(for: sourceURL, flags: flags)
        }
    }
}

@MainActor
private final class AudioCoreSpy: AudioPlayerCoreDelegate {
    var seekTimes: [TimeInterval] = []
    var nowPlayingIDs: [UUID] = []
    var decodedIDs: [UUID] = []
    var endCount = 0
    var errors: [Error] = []
    var failures: [(UUID, Bool)] = []
    var onDecoded: ((AudioTrack) -> Void)?
    func playerCoreDidUpdatePlaybackState(_ isPlaying: Bool) {}
    func playerCoreDidUpdateTime(currentTime: TimeInterval, duration: TimeInterval) {}
    func playerCoreDidChangeSeekTarget(to time: TimeInterval?) {}
    func playerCoreDidEncounterError(_ error: Error) { errors.append(error) }
    func playerCoreDidConfirmSeek(to time: TimeInterval) { seekTimes.append(time) }
    func playerCoreDecodingFailed(for track: AudioTrack, isCurrent: Bool) { failures.append((track.id, isCurrent)) }
    func playerCoreDidReachEnd() { endCount += 1 }
    func playerCoreDecodingComplete(for track: AudioTrack) {
        decodedIDs.append(track.id)
        onDecoded?(track)
    }
    func playerCoreNowPlayingChanged(to track: AudioTrack?) {
        if let track { nowPlayingIDs.append(track.id) }
    }
}

@MainActor
private final class EngineTestStatistics: StatisticsManagerProtocol {
    var statisticsRevision = 0
    func incrementTodayPlayCount() async {}
    func fetchAggregatedStats(period: StatPeriod) async -> [DailyStatItem] { [] }
    func fetchRecentStatistics(days: Int) async -> [DailyStatItem] { [] }
    func cleanupOldData(keepDays: Int) {}
}
