//
//  StatisticsChartView.swift
//  Me2Tune
//
//  统计图表组件 - 使用 SwiftUI Charts 展示播放趋势
//

import AppKit
import Charts
import SwiftUI

struct StatisticsChartView: View {
    let data: [DailyStatItem]
    let period: StatPeriod

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let dateFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let labelFont = NSFont.systemFont(ofSize: 11.5)
    private static let countFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let countSpacing: CGFloat = 4

    @State private var isAnimating = false
    @State private var selectedDate: Date?
    @State private var tooltipContentWidth: CGFloat?

    var body: some View {
        let selectedItem = selectedDate.flatMap(findMatchingItem)
        return Chart(data) { item in
            BarMark(
                x: .value(String(localized: "stat_axis_date"), item.date, unit: xAxisUnit),
                y: .value(String(localized: "stat_plays_count"), isAnimating ? max(item.playCount, 1) : 0)
            )
            .foregroundStyle(barStyle(for: item, isSelected: item.id == selectedItem?.id))
            .cornerRadius(period == .monthly ? 6 : 4)
        }
        .chartXAxis {
            xAxisContent
        }
        .chartYAxis {
            AxisMarks(position: .leading)
        }
        .chartYScale(domain: 0...max(10, data.map(\.playCount).max() ?? 10))
        .chartXSelection(value: $selectedDate)
        .overlay(alignment: .top) {
            ZStack {
                if let selectedItem {
                    hoverTooltip(for: selectedItem)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: selectedItem != nil)
            .allowsHitTesting(false)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .onChange(of: data, initial: true) {
            updateTooltipWidth()
            triggerAnimation()
        }
        .onChange(of: period) { updateTooltipWidth() }
        .onChange(of: locale) { updateTooltipWidth() }
    }

    // MARK: - Hover Tooltip

    private func hoverTooltip(for item: DailyStatItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tooltipDateText(for: item))
                .font(Font(Self.dateFont))
                .foregroundStyle(.primary)

            HStack(spacing: Self.countSpacing) {
                Text(tooltipCountLabel)
                    .font(Font(Self.labelFont))
                    .foregroundStyle(.secondary)
                Text(tooltipCountText(for: item.playCount))
                    .font(Font(Self.countFont))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: tooltipContentWidth, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(.ultraThinMaterial)
                .shadow(color: .black.opacity(0.1), radius: 8, x: 0, y: 4)
        }
        .padding(.top, 8)
    }

    private func updateTooltipWidth() {
        func width(of text: String, font: NSFont) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }

        let countPrefixWidth = width(of: tooltipCountLabel, font: Self.labelFont) + Self.countSpacing
        tooltipContentWidth = data.reduce(CGFloat.zero) { widest, item in
            let dateWidth = width(of: tooltipDateText(for: item), font: Self.dateFont)
            let countWidth = width(of: tooltipCountText(for: item.playCount), font: Self.countFont)
            return max(widest, dateWidth, countPrefixWidth + countWidth)
        }
    }

    // MARK: - Item Matching

    /// Finds the data item matching the selected date based on the current period
    private func findMatchingItem(for selectedDate: Date) -> DailyStatItem? {
        let calendar = Calendar.current

        switch period {
        case .daily:
            // Match same day
            return data.first(where: { calendar.isDate($0.date, inSameDayAs: selectedDate) })

        case .weekly:
            // Match same week
            return data.first(where: {
                calendar.isDate($0.date, equalTo: selectedDate, toGranularity: .weekOfYear)
            })

        case .monthly:
            // Match same month
            return data.first(where: {
                calendar.isDate($0.date, equalTo: selectedDate, toGranularity: .month)
            })
        }
    }

    // MARK: - Tooltip Content Helpers

    private func tooltipDateText(for item: DailyStatItem) -> String {
        let calendar = Calendar.current

        switch period {
        case .daily:
            return item.date.formatted(.dateTime.month(.abbreviated).day().weekday(.wide).locale(locale))

        case .weekly:
            guard let weekInterval = calendar.dateInterval(of: .weekOfYear, for: item.date) else {
                return item.date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
            }

            let weekEnd = calendar.date(byAdding: .second, value: -1, to: weekInterval.end)!

            let format = Date.FormatStyle.dateTime.month().day().locale(locale)
            let startFormat = weekInterval.start.formatted(format)
            let endFormat = weekEnd.formatted(format)
            return "\(startFormat) - \(endFormat)"

        case .monthly:
            return item.date.formatted(.dateTime.year().month(.wide).locale(locale))
        }
    }

    private var tooltipCountLabel: String {
        String(localized: "stat_plays_count", defaultValue: "Plays", locale: locale)
    }

    private func tooltipCountText(for count: Int) -> String {
        let unit = String(localized: "stat_count_unit", defaultValue: "", locale: locale)
        return unit.isEmpty ? "\(count)" : "\(count) \(unit)"
    }

    // MARK: - Helpers

    private func triggerAnimation() {
        isAnimating = false
        withAnimation(.interactiveSpring(response: 0.6, dampingFraction: 0.8, blendDuration: 0.5)) {
            isAnimating = true
        }
    }

    private func barStyle(for item: DailyStatItem, isSelected: Bool) -> AnyShapeStyle {
        if item.playCount == 0 {
            return AnyShapeStyle(Color.secondary.opacity(isSelected ? 0.25 : 0.15))
        } else {
            let baseOpacity = isSelected ? 1.0 : 0.8
            let bottomOpacity = isSelected ? 0.6 : 0.4

            return AnyShapeStyle(LinearGradient(
                colors: [
                    Color.accentColor.opacity(baseOpacity),
                    Color.accentColor.opacity(bottomOpacity)
                ],
                startPoint: .top,
                endPoint: .bottom
            ))
        }
    }

    @AxisContentBuilder
    private var xAxisContent: some AxisContent {
        switch period {
        case .daily:
            AxisMarks(values: xAxisKeyDates) { value in
                if let date = value.as(Date.self) {
                    AxisValueLabel {
                        if Calendar.current.isDateInToday(date) {
                            Text(String(localized: "stat_today", defaultValue: "Today"))
                        } else {
                            Text(date, format: .dateTime.month().day())
                        }
                    }
                    .offset(x: labelXOffset(for: date), y: edgeLabelYOffset)
                }
            }
        case .weekly:
            AxisMarks(values: xAxisKeyDates) { value in
                if let date = value.as(Date.self) {
                    AxisValueLabel {
                        if date == data.first?.date {
                            Text(weekCountText)
                        } else {
                            Text(String(localized: "stat_this_week", defaultValue: "This Week"))
                        }
                    }
                    .offset(x: labelXOffset(for: date), y: edgeLabelYOffset)
                }
            }
        case .monthly:
            AxisMarks(values: .stride(by: .month, count: 1)) { _ in
                AxisValueLabel(format: .dateTime.month())
            }
        }
    }

    private var xAxisUnit: Calendar.Component {
        switch period {
        case .daily: return .day
        case .weekly: return .weekOfYear
        case .monthly: return .month
        }
    }

    private var xAxisStride: Int {
        switch period {
        case .daily: return 5
        case .weekly: return 2
        case .monthly: return 1
        }
    }

    private var xAxisKeyDates: [Date] {
        guard !data.isEmpty else { return [] }

        switch period {
        case .daily:
            guard let first = data.first?.date,
                  let last = data.last?.date else { return [] }
            let midIndex = data.count / 2
            let mid = data[midIndex].date
            return [first, mid, last]

        case .weekly:
            guard let first = data.first?.date,
                  let last = data.last?.date else { return [] }
            return [first, last]

        case .monthly:
            return []
        }
    }

    private var weekCountText: String {
        let count = data.count
        let format = String(localized: "stat_weeks_ago_format", defaultValue: "%d Weeks Ago")
        return String(format: format, count)
    }

    // MARK: - Label Position Adjustments

    private var edgeLabelYOffset: CGFloat {
        4.0
    }

    /// Calculates horizontal offset for axis labels.
    private func labelXOffset(for date: Date) -> CGFloat {
        let baseOffset: CGFloat = -15.0 // Approx. half the average label width to center under tick
        let edgeNudge: CGFloat = 13.0 // Additional shift to pull edge labels toward the chart body

        if date == data.first?.date {
            return baseOffset + edgeNudge
        } else if date == data.last?.date {
            return baseOffset - edgeNudge
        } else {
            return baseOffset
        }
    }
}

#Preview {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let data: [DailyStatItem] = (0 ..< 30).map { i in
        let date = calendar.date(byAdding: .day, value: -i, to: today)!
        return DailyStatItem(id: "\(i)", date: date, playCount: i % 7 == 0 ? 0 : Int.random(in: 1...50))
    }.reversed()

    return StatisticsChartView(data: data, period: .daily)
        .frame(height: 240)
}
