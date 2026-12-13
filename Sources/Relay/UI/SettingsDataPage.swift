import SwiftUI

@MainActor
struct SettingsDataPage: View {
    @Binding var refreshIntervalMinutes: String
    @Binding var rateRefreshInterval: RateRefreshInterval
    @Binding var historyRetention: HistoryRetention
    @AppStorage("budgetNotificationsEnabled") private var budgetNotificationsEnabled = false

    var body: some View {
        SettingsPageScroll {
            SettingsSection("数据刷新") {
                HStack(spacing: 8) {
                    Text("自动刷新间隔")
                    Spacer()
                    TextField("5", text: $refreshIntervalMinutes)
                        .relayFormField()
                        .frame(width: 58)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("自动刷新间隔")
                        .accessibilityHint("单位为分钟")
                    Text("分钟").foregroundStyle(.secondary)
                }
                Picker("额度/汇率刷新", selection: $rateRefreshInterval) {
                    ForEach(RateRefreshInterval.allCases, id: \.self) { interval in
                        Text(interval.displayName).tag(interval)
                    }
                }
                SettingsHint("刷新失败不改变原有效期。选择「仅手动」后，在首页刷新。")
            }

            SettingsSection("历史数据") {
                Picker("保留策略", selection: $historyRetention) {
                    Text("一月").tag(HistoryRetention.oneMonth)
                    Text("半年").tag(HistoryRetention.halfYear)
                    Text("一年").tag(HistoryRetention.oneYear)
                    Text("永久").tag(HistoryRetention.forever)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                SettingsHint("仅保留每日汇总。缩短保留期会清除更早的记录。")
            }

            SettingsSection("月预算通知") {
                SettingsToggleRow(title: "消费达到预算的 80% 和 100% 时提醒", isOn: $budgetNotificationsEnabled)
                SettingsHint("按账户原币计算；未知、币种不同或过期的月消费不会触发通知。")
            }
        }
    }
}
