//
//  StatisticsViewModel.swift
//  Me2Tune
//
//  统计功能视图模型 - 负责数据聚合加载与性能优化
//

import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class StatisticsViewModel {
    // MARK: - Properties
    
    private(set) var stats: [DailyStatItem] = []
    private(set) var overview: LibraryOverview?
    var isLoading: Bool { statsCache.isEmpty }

    var selectedPeriod: StatPeriod = .daily {
        didSet {
            if let cachedData = statsCache[selectedPeriod] {
                stats = cachedData
            }
        }
    }
    
    private let readOverview: @MainActor () async throws -> LibraryOverview
    private let statisticsManager: any StatisticsManagerProtocol

    // MARK: - Cache
    
    private var statsCache: [StatPeriod: [DailyStatItem]] = [:]
    @ObservationIgnored private var loadedChart: (revision: Int, day: Date)?

    // MARK: - Initialization
    
    init(
        readOverview: @escaping @MainActor () async throws -> LibraryOverview,
        statisticsManager: any StatisticsManagerProtocol
    ) {
        self.readOverview = readOverview
        self.statisticsManager = statisticsManager
    }
    
    // MARK: - Actions
    
    func refreshPresentationSnapshot(at date: Date = .now) async {
        guard !Task.isCancelled else { return }
        async let cards: Void = refreshOverview()
        await refreshChartIfNeeded(at: date)
        await cards
    }

    private func refreshOverview() async {
        do {
            let snapshot = try await readOverview()
            guard !Task.isCancelled else { return }
            overview = snapshot
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            Logger.persistence.logError(error, context: "fetchLibraryOverview")
        }
    }

    private func refreshChartIfNeeded(at date: Date) async {
        let revision = statisticsManager.statisticsRevision
        let day = Calendar.autoupdatingCurrent.startOfDay(for: date)
        guard revision != loadedChart?.revision || day != loadedChart?.day else { return }

        let snapshots = await fetchAllPeriodsSnapshot()
        guard !Task.isCancelled else { return }
        statsCache = snapshots
        stats = snapshots[selectedPeriod] ?? []
        loadedChart = (revision, day)
    }

    private func fetchAllPeriodsSnapshot() async -> [StatPeriod: [DailyStatItem]] {
        var snapshots: [StatPeriod: [DailyStatItem]] = [:]

        await withTaskGroup(of: (StatPeriod, [DailyStatItem]).self) { group in
            for period in StatPeriod.allCases {
                group.addTask {
                    let data = await self.statisticsManager.fetchAggregatedStats(period: period)
                    return (period, data)
                }
            }
            
            for await (period, data) in group {
                snapshots[period] = data
            }
        }

        return snapshots
    }
}
