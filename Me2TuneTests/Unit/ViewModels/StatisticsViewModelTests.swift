//
//  StatisticsViewModelTests.swift
//  Me2TuneTests
//
//  Unit tests for settings statistics snapshot refresh scheduling.
//

import AppKit
import SwiftUI
import Testing
@testable import Me2Tune

@MainActor
@Suite("StatisticsViewModel 单元测试")
struct StatisticsViewModelTests {
    @Test("refreshPresentationSnapshot 会刷新概览与所有周期缓存")
    func refreshPresentationSnapshotRefreshesOverviewAndAllPeriods() async throws {
        let dataService = try createTestDataService()

        let albumA = SDAlbum(name: "Album A", folderURLString: "file:///tmp/album-a", displayOrder: 0)
        let albumB = SDAlbum(name: "Album B", folderURLString: "file:///tmp/album-b", displayOrder: 1)
        dataService.insert(albumA)
        dataService.insert(albumB)

        dataService.insert(SDTrack.makeSample(title: "Track 1", artist: "Artist A", albumTitle: "Album A", urlString: "file:///tmp/stat-track-1.mp3"))
        dataService.insert(SDTrack.makeSample(title: "Track 2", artist: "Artist B", albumTitle: "Album A", urlString: "file:///tmp/stat-track-2.mp3"))
        let albumOnly = SDTrack.makeSample(title: "Track 3", artist: "Artist A", albumTitle: "Album B", urlString: "file:///tmp/stat-track-3.mp3")
        dataService.insert(albumOnly)
        dataService.insert(SDAlbumTrackEntry(trackOrder: 0, album: albumB, track: albumOnly))
        try dataService.save()

        let statisticsManager = MockStatisticsManager(periodData: [
            .daily: [DailyStatItem(id: "d", date: Date(), playCount: 2)],
            .weekly: [DailyStatItem(id: "w", date: Date(), playCount: 5)],
            .monthly: [DailyStatItem(id: "m", date: Date(), playCount: 9)]
        ])
        let viewModel = StatisticsViewModel(
            readOverview: dataService.fetchLibraryOverview,
            statisticsManager: statisticsManager
        )
        viewModel.selectedPeriod = .weekly

        await viewModel.refreshPresentationSnapshot()

        #expect(viewModel.overview?.totalTracks == 3)
        #expect(viewModel.overview?.totalAlbums == 2)
        #expect(viewModel.overview?.uniqueArtists == 2)
        #expect(viewModel.stats == (statisticsManager.periodData[.weekly] ?? []))
        #expect(statisticsManager.fetchCalls.sorted { $0.rawValue < $1.rawValue } == StatPeriod.allCases.sorted { $0.rawValue < $1.rawValue })
    }

    @Test("同一模型重新展示会读取未触发播放的曲库改动，趋势仍使用缓存")
    func changedLibraryWithoutPlayback() async throws {
        let dataService = try createTestDataService()
        let manager = MockStatisticsManager()
        let model = StatisticsViewModel(readOverview: dataService.fetchLibraryOverview, statisticsManager: manager)
        #expect(model.overview == nil)
        await model.refreshPresentationSnapshot()
        #expect(model.overview?.totalTracks == 0)

        let track = SDTrack.makeSample(title: "New", artist: "A", albumTitle: "Collection", urlString: "file:///tmp/new.mp3")
        let album = SDAlbum(name: "Collection", folderURLString: nil, displayOrder: 0)
        dataService.insert(album)
        dataService.insert(track)
        dataService.insert(SDAlbumTrackEntry(trackOrder: 0, album: album, track: track))
        try dataService.save()
        await model.refreshPresentationSnapshot()
        #expect(model.overview?.totalTracks == 1)
        #expect(model.overview?.totalAlbums == 1)
        #expect(model.overview?.uniqueArtists == 1)
        #expect(manager.fetchCalls.count == StatPeriod.allCases.count)
    }

    @Test("无新增播放时跨本地午夜刷新所有周期，次日再次展示复用缓存")
    func refreshAfterMidnightWithoutPlayback() async {
        let manager = MockStatisticsManager()
        let model = StatisticsViewModel(readOverview: {
            LibraryOverview(totalTracks: 0, totalAlbums: 0, uniqueArtists: 0)
        }, statisticsManager: manager)
        let midnight = Calendar.autoupdatingCurrent.startOfDay(for: .now)
        await model.refreshPresentationSnapshot(at: midnight.addingTimeInterval(-1))

        for period in StatPeriod.allCases {
            manager.periodData[period] = [DailyStatItem(id: period.rawValue, date: midnight, playCount: 0)]
        }
        await model.refreshPresentationSnapshot(at: midnight)
        #expect(model.stats.last?.date == midnight)
        for period in StatPeriod.allCases {
            model.selectedPeriod = period
            #expect(model.stats == manager.periodData[period])
        }

        await model.refreshPresentationSnapshot(at: midnight.addingTimeInterval(60))
        #expect(manager.fetchCalls.count == StatPeriod.allCases.count * 2)
    }

    @Test("上次概览读取已取消，迟到的结果不会覆盖新数据，趋势无需等待概览")
    func cancelledOverviewCannotReplaceNewSnapshot() async throws {
        let manager = MockStatisticsManager(periodData: [.daily: [DailyStatItem(id: "d", date: Date(), playCount: 7)]])
        let gate = SuspensionGate()
        var reads = 0
        let model = StatisticsViewModel(readOverview: {
            reads += 1
            let count = reads
            if count == 1 { await gate.suspend() }
            return LibraryOverview(totalTracks: count, totalAlbums: 1, uniqueArtists: 1)
        }, statisticsManager: manager)

        let old = Task { await model.refreshPresentationSnapshot() }
        try await requireEventually { gate.isWaiting }
        let deadline = ContinuousClock.now + .seconds(2)
        while model.isLoading, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(model.overview == nil)
        #expect(model.stats == (manager.periodData[.daily] ?? []))
        old.cancel()
        await model.refreshPresentationSnapshot()
        gate.finish()
        await old.value
        #expect(model.overview?.totalTracks == 2)
        #expect(manager.fetchCalls.count == StatPeriod.allCases.count)
    }

    @Test("概览读取失败保留上次快照，不影响播放趋势的版本刷新")
    func failedReadPreservesCardsAndRefreshesChart() async {
        let manager = MockStatisticsManager()
        let model = StatisticsViewModel(readOverview: {
            if manager.statisticsRevision > 0 { throw CocoaError(.fileReadUnknown) }
            return LibraryOverview(totalTracks: 2, totalAlbums: 1, uniqueArtists: 1)
        }, statisticsManager: manager)
        await model.refreshPresentationSnapshot()
        manager.statisticsRevision += 1
        manager.periodData[.daily] = [DailyStatItem(id: "d", date: Date(), playCount: 7)]
        await model.refreshPresentationSnapshot()
        #expect(model.overview?.totalTracks == 2)
        #expect(model.stats == (manager.periodData[.daily] ?? []))
        #expect(manager.fetchCalls.count == StatPeriod.allCases.count * 2)
    }

    @Test("在功能标签打开设置不读取曲库概览或趋势")
    func openingSettingsOnFeaturesDoesNotFetch() async throws {
        var reads = 0
        let manager = MockStatisticsManager()
        let model = StatisticsViewModel(readOverview: {
            reads += 1
            return LibraryOverview(totalTracks: 1, totalAlbums: 1, uniqueArtists: 1)
        }, statisticsManager: manager)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 525),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SettingsView(statisticsViewModel: model, restartApp: {}, resetDatabase: {}))
        window.orderBack(nil)
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(window.isVisible)
        #expect(reads == 0)
        #expect(manager.fetchCalls.isEmpty)
    }
}

@MainActor
private final class MockStatisticsManager: StatisticsManagerProtocol {
    var statisticsRevision: Int
    var periodData: [StatPeriod: [DailyStatItem]]
    private(set) var fetchCalls: [StatPeriod] = []

    init(
        statisticsRevision: Int = 0,
        periodData: [StatPeriod: [DailyStatItem]] = [:]
    ) {
        self.statisticsRevision = statisticsRevision
        self.periodData = periodData
    }

    func incrementTodayPlayCount() async {}

    func fetchAggregatedStats(period: StatPeriod) async -> [DailyStatItem] {
        fetchCalls.append(period)
        return periodData[period] ?? []
    }

    func fetchRecentStatistics(days: Int) async -> [DailyStatItem] {
        []
    }

    func cleanupOldData(keepDays: Int) {}
}
