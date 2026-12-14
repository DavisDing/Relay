import SwiftUI

@MainActor
struct SettingsAccountsPage: View {
    @ObservedObject var store: RelayStore
    @Binding var accountPendingDeletion: AccountModel?
    @State private var selected = Set<UUID>()
    @State private var groupName = ""
    @State private var isCleaningUp = false
    @State private var batchMessage: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onEditAccount: ((AccountModel) -> Void)?

    private var managedAccounts: [AccountModel] {
        let parents = Dictionary(uniqueKeysWithValues: store.accounts.filter { $0.parentAccountID == nil }.map { ($0.id, $0) })
        return AccountOrganizationService.manualOrder(store.accountConfigurations).compactMap { parents[$0.id.uuidString] }
    }

    var body: some View {
        let accounts = managedAccounts
        let list = SettingsPageScroll {
            SettingsSection("账号顺序与管理") {
                SettingsHint("排序立即保存。首页置顶优先，网关子账户跟随网关。")

                if !accounts.isEmpty {
                    HStack {
                        Text("已选 \(selected.count) 项").font(.system(size: 10)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("全选") { selected = Set(managedAccounts.compactMap { UUID(uuidString: $0.id) }) }
                        Button("取消选择") { selected.removeAll() }.disabled(selected.isEmpty)
                    }.buttonStyle(RelayTextButtonStyle())
                    if !selected.isEmpty {
                        HStack {
                            TextField("目标分组，留空取消", text: $groupName).relayFormField()
                            Button("移动分组") { applyBatch(group: groupName, changeGroup: true) }
                                .buttonStyle(RelayCapsuleButtonStyle(.secondary))
                        }
                    }
                    if let batchMessage { Text(batchMessage).font(.caption).foregroundStyle(.secondary) }
                }
                if let error = store.globalErrorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if store.pendingCredentialCleanupCount > 0 {
                    Button("重试清理本机凭据（\(store.pendingCredentialCleanupCount)）") {
                        isCleaningUp = true
                        Task {
                            await store.retryCredentialCleanup()
                            isCleaningUp = false
                        }
                    }
                    .disabled(isCleaningUp)
                }
                if accounts.isEmpty {
                    Text("暂无已添加账号")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                } else {
                    ForEach(Array(accounts.enumerated()), id: \.element.id) { item in
                        accountManagementRow(item.element, index: item.offset, count: accounts.count)
                    }
                }
            }
        }
        // The translucent action row needs its own space: never scroll labels
        // underneath it or add a second glass layer to hide them.
        return VStack(spacing: 0) {
            list
            if !selected.isEmpty {
                HStack(spacing: 0) {
                    batchAction("隐藏", icon: "eye.slash") { applyBatch(hidden: true) }
                    batchAction("显示", icon: "eye") { applyBatch(hidden: false) }
                    batchAction("停用", icon: "pause.circle") { applyBatch(enabled: false) }
                    batchAction("启用", icon: "play.circle") { applyBatch(enabled: true) }
                }
                .padding(4)
                .relayContentSurface(cornerRadius: RelayVisualStyle.panelCornerRadius)
                .padding(8)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : RelayVisualStyle.disclosureAnimation, value: selected.isEmpty)
        .onChange(of: store.accounts.map(\.id)) { _, _ in
            selected.formIntersection(Set(managedAccounts.compactMap { UUID(uuidString: $0.id) }))
        }
    }

    private func batchAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16, weight: .regular))
                Text(title).font(.system(size: 10))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(RelayCardButtonStyle())
        .accessibilityLabel("\(title)选中的 \(selected.count) 个账户")
    }

    @ViewBuilder
    private func accountManagementRow(_ account: AccountModel, index: Int, count: Int) -> some View {
        HStack(spacing: 9) {
            if let id = UUID(uuidString: account.id) {
                Toggle("选择\(account.name)", isOn: Binding(get: { selected.contains(id) }, set: {
                    if $0 { selected.insert(id) } else { selected.remove(id) }
                })).labelsHidden().toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(account.name).font(.callout.weight(.medium)).lineLimit(1).help(account.name)
                let status = [account.isHidden ? "已隐藏" : nil, account.isEnabled ? nil : "已停用",
                              account.kind.displayName, SiteAccountGroup.displayAddress(for: account)]
                    .compactMap { $0 }.joined(separator: " · ")
                Text(status).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).help(status)
            }
            Spacer(minLength: 6)
            HStack(spacing: 2) {
                orderButton(account, index: index, count: count, offset: -1, icon: "arrow.up", title: "上移")
                orderButton(account, index: index, count: count, offset: 1, icon: "arrow.down", title: "下移")
            }
            Menu {
                if let id = UUID(uuidString: account.id) {
                    if let onEditAccount {
                        Button("编辑账号") {
                            onEditAccount(account)
                        }
                    }
                    Button(account.isEnabled ? "停用账号" : "启用账号") {
                        store.setEnabled(accountID: id, enabled: !account.isEnabled)
                    }
                    Button(account.isHidden ? "取消隐藏" : "隐藏账号") {
                        store.setHidden(accountID: id, hidden: !account.isHidden)
                    }
                    Divider()
                    Button("删除账号", role: .destructive) {
                        accountPendingDeletion = account
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("账号操作")
            .accessibilityLabel("\(account.name)的账号操作")
            .accessibilityHint(UUID(uuidString: account.id).map { store.health(for: $0).detail } ?? "")
            .accessibilityValue(account.isEnabled ? (account.isHidden ? "已启用，已隐藏" : "已启用") : (account.isHidden ? "已停用，已隐藏" : "已停用"))
        }
        .padding(.vertical, 5)
    }

    private func orderButton(_ account: AccountModel, index: Int, count: Int, offset: Int, icon: String, title: String) -> some View {
        Button { move(account, offset: offset) } label: { Image(systemName: icon) }
            .buttonStyle(RelayCircularIconButtonStyle())
            .disabled(!(0..<count).contains(index + offset))
            .help(title)
            .accessibilityLabel("\(title)\(account.name)")
            .accessibilityValue("第 \(index + 1) 项，共 \(count) 项")
    }

    private func move(_ account: AccountModel, offset: Int) {
        var ids = managedAccounts.compactMap { UUID(uuidString: $0.id) }
        guard let id = UUID(uuidString: account.id), let index = ids.firstIndex(of: id),
              ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        do {
            try store.reorderAccounts(ids)
            batchMessage = "账号顺序已保存。"
        } catch { batchMessage = error.localizedDescription }
    }
    private func applyBatch(group: String? = nil, changeGroup: Bool = false, hidden: Bool? = nil, enabled: Bool? = nil) {
        do {
            try store.organizeAccounts(selected, group: group, changeGroup: changeGroup, hidden: hidden, enabled: enabled)
            batchMessage = "已更新 \(selected.count) 个账户。"; selected.removeAll()
        } catch { batchMessage = error.localizedDescription }
    }

}
