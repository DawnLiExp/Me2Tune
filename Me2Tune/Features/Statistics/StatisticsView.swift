//
//  StatisticsView.swift
//  Me2Tune
//
//  统计主视图 - 集成图表与概览卡片
//

import SwiftUI

struct StatisticsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var viewModel: StatisticsViewModel
    @Namespace private var periodPickerAnimation

    var body: some View {
        VStack(spacing: 0) {
            // MARK: - Period Picker

            periodPicker
                .padding(.horizontal, 24)
                .padding(.top, 6)
                .padding(.bottom, 18)

            // MARK: - Chart Section

            ZStack {
                if viewModel.isLoading {
                    ProgressView()
                } else if viewModel.stats.isEmpty || viewModel.stats.allSatisfy({ $0.playCount == 0 }) {
                    EmptyStateView()
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                } else {
                    StatisticsChartView(data: viewModel.stats, period: viewModel.selectedPeriod)
                        .id(viewModel.selectedPeriod)
                        .transition(.opacity)
                }
            }
            .frame(height: 240)
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: viewModel.isLoading)
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: viewModel.stats.isEmpty)
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: viewModel.selectedPeriod)

            Divider()

            // MARK: - Overview Cards

            HStack(spacing: 16) {
                StatCard(
                    title: String(localized: "stat_tracks", defaultValue: "Total Tracks"),
                    value: viewModel.overview?.totalTracks,
                    icon: "music.note"
                )
                StatCard(
                    title: String(localized: "stat_albums", defaultValue: "Total Albums"),
                    value: viewModel.overview?.totalAlbums,
                    icon: "square.stack"
                )
                StatCard(
                    title: String(localized: "stat_artists", defaultValue: "Unique Artists"),
                    value: viewModel.overview?.uniqueArtists,
                    icon: "person.2"
                )
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
        }
    }

    // MARK: - Period Picker

    private var periodPicker: some View {
        HStack(spacing: 6) {
            ForEach(StatPeriod.allCases, id: \.self) { period in
                periodButton(for: period)
            }
        }
        .modifier(SettingsTabAnimation(selection: viewModel.selectedPeriod))
        .padding(4)
        .frame(width: 255, height: 35)
        .background(periodPickerBackground)
    }

    private func periodButton(for period: StatPeriod) -> some View {
        Button {
            SettingsTabButtonStyle.select(period, in: $viewModel.selectedPeriod)
        } label: {
            Text(period.displayName)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(SettingsTabButtonStyle(
            kind: .period,
            isSelected: viewModel.selectedPeriod == period,
            namespace: periodPickerAnimation
        ))
    }

    private var periodPickerBackground: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(periodPickerSurfaceFill)
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(periodPickerSurfaceBorder, lineWidth: 1)
            }
    }

    private var periodPickerSurfaceFill: Color {
        Color(nsColor: .underPageBackgroundColor)
            .opacity(colorScheme == .dark ? 0.84 : 0.72)
    }

    private var periodPickerSurfaceBorder: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05)
    }
}

#Preview {
    StatisticsView(viewModel: StatisticsViewModel(
        readOverview: DataService.shared.fetchLibraryOverview,
        statisticsManager: StatisticsManager()
    ))
    .frame(width: 500, height: 525)
}
