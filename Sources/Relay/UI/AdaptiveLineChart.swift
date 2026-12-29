import SwiftUI
import Charts
import AppKit

/// Adapts to the existing detail tile. Only supplied, known dates are plotted;
/// the display strings don't contain enough calendar information to fill gaps.
public struct AdaptiveLineChart: View {
    public let dataPoints: [DailySpendPoint]
    public let unit: String
    public var onSelect: (DailySpendPoint?) -> Void
    public var isSelectable: Bool
    public var isCompact: Bool
    private let timeline: AdaptiveChartTimeline
    @State private var selectedPointID: String?
    @FocusState private var hasKeyboardFocus: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    public init(dataPoints: [DailySpendPoint], unit: String = "$", isSelectable: Bool = true, isCompact: Bool = false,
                weekEnding: Date? = nil, calendar: Calendar = .current,
                onSelect: @escaping (DailySpendPoint?) -> Void = { _ in }) {
        self.dataPoints = dataPoints
        self.timeline = AdaptiveChartTimeline(points: dataPoints, weekEnding: weekEnding, calendar: calendar)
        self.unit = unit
        self.isSelectable = isSelectable
        self.isCompact = isCompact
        self.onSelect = onSelect
    }

    private var selectedIndex: Int? {
        dataPoints.firstIndex { $0.id == selectedPointID }
    }

    private var selectedPoint: DailySpendPoint? {
        selectedIndex.map { dataPoints[$0] }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dataPoints.isEmpty {
                Text("暂无可用趋势数据")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("未记录的消耗为未知，不是 0。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else {
                if isSelectable, !isCompact, let readout = selectedPoint ?? dataPoints.last {
                    HStack(spacing: 6) {
                        Text(readout.dateString)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(amountText(readout))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                        Spacer(minLength: 0)
                        Text(selectedPoint == nil ? "最近记录" : "所选日期")
                            .font(.system(size: 9)).foregroundStyle(.tertiary)
                    }
                    .frame(height: 14)
                    .padding(.horizontal, 4)
                    .accessibilityElement(children: .combine)
                }
                chart
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: dataPoints.map(\.id)) { _, ids in
            if let selectedPointID, !ids.contains(selectedPointID) {
                self.selectedPointID = nil
                onSelect(nil)
            }
        }
    }

    private var chart: some View {
        Chart {
            ForEach(Array(dataPoints.enumerated()), id: \.element.id) { item in
                let point = item.element
                let slot = timeline.slots[item.offset]
                let segment = timeline.segment(at: item.offset)
                let isolated = timeline.isIsolated(at: item.offset)
                if !isolated {
                    LineMark(
                        x: .value("日期", slot),
                        y: .value("消耗金额", point.amount),
                        series: .value("连续日期", segment)
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: isCompact && contrast != .increased ? 1.8 : 2.2, lineCap: .round, lineJoin: .round))
                    .accessibilityHidden(true)

                    AreaMark(
                        x: .value("日期", slot),
                        yStart: .value("基线", 0), yEnd: .value("消耗金额", point.amount),
                        series: .value("连续日期", segment)
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(LinearGradient(
                        colors: [Color.accentColor.opacity(0.12), Color.accentColor.opacity(0.01)],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                    .accessibilityHidden(true)
                }

                PointMark(
                    x: .value("日期", slot),
                    y: .value("消耗金额", point.amount)
                )
                .foregroundStyle(Color.accentColor)
                .symbolSize(markerSize(for: point, isolated: isolated))
                .accessibilityLabel(point.dateString)
                .accessibilityValue(amountText(point))
            }
        }
        .chartLegend(.hidden)
        .chartXScale(domain: 0...timeline.lastSlot, range: .plotDimension(startPadding: 14, endPadding: 14))
        .chartXAxis {
            AxisMarks(values: axisSlots) { value in
                if let slot = value.as(Int.self), let index = timeline.slots.firstIndex(of: slot) {
                    AxisValueLabel {
                        Text(dataPoints[index].dateString).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Color.secondary.opacity(contrast == .increased ? 0.55 : 0.2))
                if unit == "Token", let number = value.as(Double.self) {
                    AxisValueLabel {
                        Text(RelayNumberFormatter.modelMetric(Decimal(number)))
                            .font(.system(size: 9)).foregroundStyle(Color.secondary)
                    }
                } else {
                    AxisValueLabel()
                        .font(.system(size: 9))
                        .foregroundStyle(Color.secondary)
                }
            }
        }
        .chartYScale(range: .plotDimension(startPadding: 0, endPadding: 18))
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    let positions = timeline.slots.map { proxy.position(forX: $0) }
                    let widths = dataPoints.map { labelWidth($0, availableWidth: plot.width) }
                    let labels = isCompact ? Set([selectedIndex ?? dataPoints.count - 1]) : AdaptiveChartSelection.annotationIndices(
                        amounts: dataPoints.map(\.amount),
                        selectedIndex: selectedIndex,
                        positions: positions,
                        labelWidths: widths,
                        plotWidth: plot.width
                    )

                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .frame(width: plot.width, height: plot.height)
                            .gesture(isSelectable ? DragGesture(minimumDistance: 0)
                                .onChanged { value in select(at: value.location.x, positions: positions) } : nil)
                            .offset(x: plot.minX, y: plot.minY)
                            .accessibilityHidden(true)

                        if let index = selectedIndex ?? (hasKeyboardFocus ? dataPoints.indices.last : nil),
                           let x = positions[index] {
                            Rectangle().fill(Color.accentColor.opacity(contrast == .increased ? 0.7 : 0.32))
                                .frame(width: 1, height: max(0, plot.height - 18))
                                .position(x: plot.minX + x, y: plot.midY + 9)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }

                        ForEach(dataPoints.indices.filter { labels.contains($0) }, id: \.self) { index in
                            if let x = positions[index],
                               let y = proxy.position(forY: dataPoints[index].amount) {
                                Text(annotationText(at: index))
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(index == selectedIndex ? Color.accentColor : Color.secondary)
                                    .lineLimit(1)
                                    .frame(width: widths[index])
                                    .position(
                                        x: plot.minX + AdaptiveChartSelection.labelCenter(x, width: widths[index], plotWidth: plot.width),
                                        y: plot.minY + min(max(8, y - 14), max(8, plot.height - 8))
                                    )
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
        }
        .help(isSelectable ? "点击或拖动选择已知日期；仅展示已记录数据，缺失日期不代表零消耗。"
                           : "仅展示已记录数据，缺失日期不代表零消耗。")
        .accessibilityLabel("每日消耗趋势")
        .accessibilityValue(accessibilitySummary)
        .accessibilityHint("可调整以选择前后日期；未记录日期为未知，不代表零消耗。")
        .accessibilityAdjustableAction { direction in
            guard isSelectable else { return }
            switch direction {
            case .increment: moveSelection(by: 1)
            case .decrement: moveSelection(by: -1)
            @unknown default: break
            }
        }
        .focusable(isSelectable)
        .focused($hasKeyboardFocus)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .left: moveSelection(by: -1)
            case .right: moveSelection(by: 1)
            default: break
            }
        }
    }

    private func markerSize(for point: DailySpendPoint, isolated: Bool) -> CGFloat {
        if point.id == selectedPointID { return 40 }
        if point.id == dataPoints.last?.id && isCompact { return 20 }
        return isolated || !isCompact ? 14 : 0
    }

    private var axisSlots: [Int] {
        let strideSize = max(1, Int(ceil(Double(dataPoints.count) / 5)))
        var indices = Array(stride(from: 0, to: dataPoints.count, by: strideSize))
        if let last = dataPoints.indices.last, indices.last != last { indices.append(last) }
        return indices.map { timeline.slots[$0] }
    }

    private var accessibilitySummary: String {
        guard let last = dataPoints.last else { return "暂无数据，未记录消耗为未知。" }
        let summary = "\(dataPoints.count)个已知日期，最后日期\(last.dateString)，消耗\(amountText(last))。"
        if let selected = selectedPoint {
            return summary + "已选择\(selected.dateString)，消耗\(amountText(selected))。"
        }
        return summary + (dataPoints.count == 1 ? "仅有一个数据点，尚不能判断趋势。" : "缺失日期不代表零消耗。")
    }

    private func amountText(_ point: DailySpendPoint) -> String {
        if unit == "Token" { return RelayNumberFormatter.tokens(NSDecimalNumber(decimal: point.amount).int64Value) + " Token" }
        return "\(unit)\(RelayNumberFormatter.decimal(point.amount))"
    }

    private func labelWidth(_ point: DailySpendPoint, availableWidth: CGFloat) -> CGFloat {
        let text = (isCompact && point.id == selectedPointID ? point.dateString + " · " : "") + amountText(point)
        return min(max(0, availableWidth), ceil(text.size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold)
        ]).width) + 2)
    }

    private func annotationText(at index: Int) -> String {
        let point = dataPoints[index]
        return (isCompact && index == selectedIndex ? point.dateString + " · " : "") + amountText(point)
    }

    private func select(at x: CGFloat, positions: [CGFloat?]) {
        guard let index = AdaptiveChartSelection.nearestIndex(to: x, positions: positions) else { return }
        hasKeyboardFocus = true
        select(index)
    }

    private func moveSelection(by offset: Int) {
        guard isSelectable, !dataPoints.isEmpty else { return }
        let index = selectedIndex.map { min(max(0, $0 + offset), dataPoints.count - 1) }
            ?? (offset > 0 ? 0 : dataPoints.count - 1)
        select(index)
    }

    private func select(_ index: Int) {
        guard dataPoints[index].id != selectedPointID else { return }
        selectedPointID = dataPoints[index].id
        onSelect(dataPoints[index])
    }
}

/// The detail chart has seven calendar slots but only known samples are selectable.
/// No date parsing or 24-hour arithmetic: a local day can be 23 or 25 hours long.
struct AdaptiveChartTimeline {
    let slots: [Int]
    let lastSlot: Int

    init(points: [DailySpendPoint], weekEnding: Date?, calendar: Calendar) {
        if let weekEnding, let start = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: weekEnding)) {
            let days = points.compactMap { point in
                point.day.flatMap { calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: $0)).day }
            }
            if days.count == points.count, days.allSatisfy({ (0...6).contains($0) }),
               zip(days, days.dropFirst()).allSatisfy({ $0 < $1 }) {
                slots = days
                lastSlot = 6
                return
            }
        }
        // Generic charts without a date domain preserve the supplied sample order.
        slots = Array(points.indices)
        lastSlot = max(1, points.count - 1)
    }

    // Only missing days advance the segment, so neither line nor fill bridges a gap.
    func segment(at index: Int) -> Int { slots[index] - index }

    func isIsolated(at index: Int) -> Bool {
        (index == 0 || segment(at: index - 1) != segment(at: index)) &&
        (index == slots.count - 1 || segment(at: index + 1) != segment(at: index))
    }
}

/// Pure layout/selection rules: real plot positions, stable extrema ties, no data synthesis.
/// Selected > last > maximum > minimum, with labels that collide omitted.
enum AdaptiveChartSelection {
    static func nearestIndex(to x: CGFloat, positions: [CGFloat?]) -> Int? {
        guard x.isFinite else { return nil }
        return positions.indices.filter { positions[$0]?.isFinite == true }.min {
            abs(positions[$0]! - x) < abs(positions[$1]! - x)
        }
    }

    static func labelCenter(_ x: CGFloat, width: CGFloat, plotWidth: CGFloat) -> CGFloat {
        min(max(width / 2, x), max(width / 2, plotWidth - width / 2))
    }

    static func annotationIndices(
        amounts: [Decimal], selectedIndex: Int?, positions: [CGFloat?],
        labelWidths: [CGFloat], plotWidth: CGFloat
    ) -> Set<Int> {
        guard !amounts.isEmpty, positions.count == amounts.count,
              labelWidths.count == amounts.count, plotWidth > 0 else { return [] }
        var candidates = [Int]()
        if let selectedIndex, amounts.indices.contains(selectedIndex) { candidates.append(selectedIndex) }
        candidates.append(amounts.count - 1)
        if let maximum = amounts.max(), let index = amounts.firstIndex(of: maximum) { candidates.append(index) }
        if let minimum = amounts.min(), let index = amounts.firstIndex(of: minimum) { candidates.append(index) }
        var accepted = Set<Int>()
        var ranges = [ClosedRange<CGFloat>]()
        for index in candidates where !accepted.contains(index) {
            guard let x = positions[index], x.isFinite else { continue }
            let width = labelWidths[index]
            guard width.isFinite, width > 0, width <= plotWidth else { continue }
            let center = labelCenter(x, width: width, plotWidth: plotWidth)
            let range = (center - width / 2)...(center + width / 2)
            guard !ranges.contains(where: { range.lowerBound < $0.upperBound + 6 && range.upperBound + 6 > $0.lowerBound }) else { continue }
            accepted.insert(index)
            ranges.append(range)
        }
        return accepted
    }
}
