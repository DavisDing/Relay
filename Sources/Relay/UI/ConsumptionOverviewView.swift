import SwiftUI

@MainActor
struct ConsumptionOverviewView: View {
    @ObservedObject var store: RelayStore
    let onClose: () -> Void
    @State private var daily = true

    var body: some View {
        let rows = store.consumptionOverview()
        VStack(spacing: 0) {
            RelayPageHeader(title: "消费总览", onBack: onClose)
            Picker("消费周期", selection: $daily) {
                Text("当日消费").tag(true)
                Text("月度消费").tag(false)
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, 14).padding(.bottom, 8)

            if rows.isEmpty {
                ContentUnavailableView("暂无可统计账户", systemImage: "chart.bar",
                    description: Text("隐藏、停用及积分账户不参与统计。"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        sectionTitle(daily ? "当日分组" : "本月分组")
                        ForEach(ConsumptionOverviewService.groups(rows, daily: daily)) { group in
                            VStack(alignment: .leading, spacing: 4) {
                                amountRow(group.name, group.amounts)
                                Text("已记录 \(group.knownDays)/\(group.expectedDays) " + (daily ? "个账户" : "个账户日"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .relayContentSurface().accessibilityElement(children: .combine)
                        }
                        sectionTitle("账户明细").padding(.top, 6)
                        ForEach(rows) { row in
                            VStack(alignment: .leading, spacing: 5) {
                                amountRow(row.name, daily ? row.today.amounts : row.month.amounts)
                                if !daily {
                                    Text("本月覆盖 \(row.month.knownDays)/\(row.month.expectedDays) 日")
                                    amountRow("上月 · \(row.previousMonth.knownDays)/\(row.previousMonth.expectedDays) 日",
                                              row.previousMonth.amounts)
                                    if let change = row.changePercent {
                                        Text("已结束自然日环比 \(RelayNumberFormatter.decimal(change))%")
                                    } else {
                                        Text("同期数据不足，暂不显示环比")
                                    }
                                }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 4).padding(.vertical, 3)
                            .accessibilityElement(children: .combine)
                        }
                        Text("按供应商日历分币种统计已记录消费，缺失不补零。隐藏、停用及积分账户不参与。")
                            .font(.caption2).foregroundStyle(.secondary).padding(.top, 6)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
        .frame(width: RelayVisualStyle.panelWidth, height: RelayVisualStyle.panelHeight)
        .relayPanelSurface()
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(RelayVisualStyle.sectionFont).accessibilityAddTraits(.isHeader)
    }

    private func amountRow(_ title: String, _ values: [MoneyValue]) -> some View {
        let amounts = values.isEmpty ? "未知" : values.map {
            RelayNumberFormatter.money($0.amount, currency: $0.currency)
        }.joined(separator: " · ")
        return ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).fixedSize()
                Spacer(minLength: 8)
                Text(amounts).monospacedDigit().fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(amounts).monospacedDigit()
            }
        }
        .font(.callout.weight(.medium)).foregroundStyle(.primary)
    }
}
