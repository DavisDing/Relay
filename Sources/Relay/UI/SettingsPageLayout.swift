import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case data
    case shortcuts
    case sync
    case accountManagement
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "常规"
        case .data: return "数据"
        case .shortcuts: return "快捷键"
        case .sync: return "同步"
        case .accountManagement: return "账户"
        case .about: return "关于"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .data: return "chart.bar.xaxis"
        case .shortcuts: return "keyboard"
        case .sync: return "icloud"
        case .accountManagement: return "person.2"
        case .about: return "info.circle"
        }
    }
}

@MainActor
struct SettingsTabBar: View {
    @Binding var selectedTab: SettingsTab
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityShowBorders) private var showBorders
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SettingsTab.allCases) { tab in
                let selected = selectedTab == tab
                Button { selectedTab = tab } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 16, weight: .regular))
                            .symbolVariant(selected ? .fill : .none)
                        Text(tab.title)
                            .font(.caption2.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(selected ? Color.accentColor : contrast == .increased ? Color.primary : .secondary)
                    .background {
                        if selected {
                            let shape = RoundedRectangle(cornerRadius: RelayVisualStyle.radiusMedium, style: .continuous)
                            let solid = reduceTransparency || contrast == .increased
                            shape.fill(solid ? Color(nsColor: .controlBackgroundColor) : Color.accentColor.opacity(0.12))
                                .overlay {
                                    shape.strokeBorder(Color.primary.opacity(solid || showBorders ? 0.55 : 0.08))
                                }
                                .matchedGeometryEffect(id: "selectedTab", in: indicator)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .buttonStyle(RelayCardButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityLabel(tab.title)
            }
        }
        // Scope motion to the tab strip. Forms, scroll position and focus switch immediately.
        .animation(reduceMotion ? nil : RelayVisualStyle.disclosureAnimation, value: selectedTab)
        .padding(.horizontal, 14).padding(.bottom, 4)
    }
}

@MainActor
struct SettingsPageScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RelayVisualStyle.spacingSection, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.vertical, 8)
        }
        .font(.callout)
        .controlSize(.small)
        .buttonStyle(RelayCapsuleButtonStyle(.secondary))
    }
}

/// A compact hierarchy shared by all settings pages, without nested glass cards.
@MainActor
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(RelayVisualStyle.sectionFont)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10, content: content)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).relayContentSurface()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
struct SettingsHint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
struct SettingsActionRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            content()
        }
        .buttonStyle(RelayCapsuleButtonStyle(.secondary))
    }
}

@MainActor
struct SettingsToggleRow: View {
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.medium))
                if let detail { SettingsHint(detail) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .accessibilityLabel(title)
        .accessibilityHint(detail ?? "")
    }
}
