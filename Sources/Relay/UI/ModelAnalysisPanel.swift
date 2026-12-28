import SwiftUI

public enum ModelAnalysisScope {
    case dailyEstimate
    case dailySpend
    case dailyCredits
}

/// One aligned row per model, with an explicit reporting scope and unit.
public struct ModelAnalysisPanel: View {
    public let items: [ModelUsageItem]?
    public let dateLabel: String
    public let scope: ModelAnalysisScope
    public let unavailableMessage: String
    @State private var sort: ModelAnalysisSort = .spend
    @State private var topFive = false

    public init(items: [ModelUsageItem]?, dateLabel: String = "今日",
                scope: ModelAnalysisScope = .dailySpend,
                unavailableMessage: String = "该日期暂无可用模型明细。") {
        self.items = items
        self.dateLabel = dateLabel
        self.scope = scope
        self.unavailableMessage = unavailableMessage
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider().opacity(0.45)
            HStack(spacing: 6) {
                Text("模型用量").font(RelayVisualStyle.sectionFont).accessibilityAddTraits(.isHeader)
                Text(scope == .dailySpend ? dateLabel : "网关全部账户 · " + dateLabel).font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                if let items, !items.isEmpty {
                    Menu {
                        Picker("排序", selection: $sort) {
                            ForEach(ModelAnalysisSort.allCases) {
                                Text(sortLabel($0)).tag($0)
                            }
                        }
                        Divider()
                        Toggle("仅显示 Top 5", isOn: $topFive)
                    } label: {
                        HStack(spacing: 3) {
                            Text((topFive ? "Top 5 · " : "按") + sortLabel(sort))
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium))
                        }.font(.caption2).foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).controlSize(.mini)
                    .foregroundStyle(.secondary).tint(.secondary).fixedSize()
                    .accessibilityLabel("模型排序与 Top 5")
                }
            }
            if let items, !items.isEmpty {
                let analysis = ModelAnalysisService.analyze(items, sort: sort, topFive: topFive)
                ModelUsageColumns {
                    Text("模型").frame(maxWidth: .infinity, alignment: .leading)
                    column("总 Token")
                    column(scope == .dailyEstimate ? "请求" : "缓存占比")
                    column(unitCostTitle)
                    column(spendTitle)
                }
                .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                .help(scope == .dailyCredits
                    ? "积分按面板扣费样本 Token 折算，缺少样本时显示 --。"
                    : scope == .dailyEstimate ? "按网关模型价格估算美元费用，未定价时留空。"
                    : "费用/百万：当日消费 ÷ 当日总 Token × 100 万；未知值显示 --。")
                VStack(spacing: 2) {
                    ForEach(analysis.rows) { row in
                        ModelUsageColumns {
                            Text(row.item.modelName).font(.caption2)
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading).help(row.item.modelName)
                            column(row.item.tokenCount.map(RelayNumberFormatter.tokens) ?? "--")
                                .help("总 Token：\(row.item.tokens)")
                                .accessibilityLabel("总 Token：\(row.item.tokens)")
                            if scope == .dailyEstimate {
                                column(row.item.requestCount.map(RelayNumberFormatter.tokens) ?? "--")
                                    .accessibilityLabel("请求 " + (row.item.requestCount?.formatted() ?? "未知"))
                            } else {
                                column(row.item.cacheHitRate.map(RelayNumberFormatter.percent) ?? "--")
                                    .accessibilityLabel("缓存占比：" + (row.item.cacheHitRate.map(RelayNumberFormatter.percent) ?? "未知"))
                            }
                            let unitCost = row.unitAmount.map { amountText($0, currency: row.item.currency) }
                            let spend = row.item.cost.map { amountText($0, currency: row.item.currency) }
                            let note = row.item.creditMetrics?.sampleNote.map { " · " + $0 } ?? ""
                            column(row.unitAmount.map { compactAmountText($0, currency: row.item.currency) } ?? "--")
                                .help(unitCostTitle + "：" + (unitCost ?? "未知"))
                                .accessibilityLabel(unitCostTitle + "：" + (unitCost ?? "未知"))
                            column(row.item.cost.map { compactAmountText($0, currency: row.item.currency) } ?? "--")
                                .help(spendTitle + "：" + (spend ?? "未知") + note
                                    + "；" + shareTitle + (row.spendShare.map { "：" + RelayNumberFormatter.percent($0) } ?? "未知"))
                                .accessibilityLabel(spendTitle + "：" + (spend ?? "未知") + note)
                        }
                        .font(.caption2).monospacedDigit()
                        .frame(minHeight: 18)
                        .accessibilityElement(children: .combine)
                    }
                }
            } else {
                Text(items == nil ? unavailableMessage : scope == .dailyCredits
                    ? "当天网关没有模型记录。" : "该日期没有模型消耗记录。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func sortLabel(_ value: ModelAnalysisSort) -> String {
        guard value == .spend else { return value.rawValue }
        return scope == .dailyEstimate ? "估算" : scope == .dailyCredits ? "积分" : value.rawValue
    }

    private var unitCostTitle: String {
        scope == .dailyEstimate ? "估算/百万" : scope == .dailyCredits ? "积分/百万" : "费用/百万"
    }
    private var spendTitle: String { scope == .dailyEstimate ? "当日估算" : scope == .dailyCredits ? "当日积分" : "当日消费" }
    private var shareTitle: String {
        scope == .dailyEstimate ? "已获取模型估算占比" : scope == .dailyCredits ? "已获取模型当日积分占比" : "已获取模型消费占比"
    }
    private func amountText(_ amount: Decimal, currency: Currency?) -> String {
        guard !amount.isNaN, amount >= 0 else { return "--" }
        guard let currency else { return RelayNumberFormatter.decimal(amount) }
        return RelayNumberFormatter.money(amount, currency: currency)
    }

    private func compactAmountText(_ amount: Decimal, currency: Currency?) -> String {
        guard !amount.isNaN, amount >= 0 else { return "--" }
        guard let currency else { return RelayNumberFormatter.compactDecimal(amount) }
        return RelayNumberFormatter.compactMoney(amount, currency: currency)
    }

    private func column(_ text: String) -> some View {
        Text(text).lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct ModelUsageColumns: Layout {
    private let spacing: CGFloat = 4
    // A third of the row preserves identifiers; aligned numeric columns keep
    // all five metrics readable in the 350 pt cockpit.
    private func widths(_ width: CGFloat) -> [CGFloat] {
        let available = max(0, width - spacing * 4)
        let modelWidth = min(available, max(0, width * 0.32))
        let metricWidth = (available - modelWidth) / 4
        return [modelWidth] + Array(repeating: metricWidth, count: 4)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 310
        let height = zip(subviews, widths(width)).map { view, width in
            view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }.max() ?? 0
        return CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(bounds.width)) {
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}
