import SwiftUI

/// Apple Design expressed through native macOS surfaces and semantic colors.
/// Material belongs to the outer chrome; content stays on quiet, readable surfaces.
public enum RelayVisualStyle {
    public static let panelWidth: CGFloat = 320
    public static let panelHeight: CGFloat = 480
    public static let detailPanelWidth: CGFloat = 350
    public static let detailPanelHeight: CGFloat = 500
    public static let formPanelWidth: CGFloat = panelWidth
    public static let formPanelHeight: CGFloat = panelHeight
    public static let settingsPanelWidth: CGFloat = panelWidth
    public static let settingsPanelHeight: CGFloat = panelHeight
    public static let auxiliaryPanelCornerRadius: CGFloat = panelCornerRadius
    public static let buttonHeight: CGFloat = 26
    public static let iconButtonDiameter: CGFloat = 24
    public static let inputHeight: CGFloat = 28
    public static let navigationHeight: CGFloat = 30
    static let fieldLabelFont = Font.caption.weight(.medium)
    static let sectionFont = Font.callout.weight(.semibold)
    static let amountFont = Font.system(size: 32, weight: .semibold).monospacedDigit()
    public static let radiusSmall: CGFloat = 8
    public static let radiusMedium: CGFloat = 10
    public static let cardCornerRadius: CGFloat = 13
    public static let panelCornerRadius: CGFloat = 16
    public static let spacingSection: CGFloat = 16
    public static let disclosureAnimation = Animation.spring(response: 0.32, dampingFraction: 1)

    public static func preferredColorScheme(for mode: AppearanceMode) -> ColorScheme? {
        switch mode {
        case .followSystem: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// One title bar for every auxiliary page; keep navigation, type and insets identical.
struct RelayPageHeader: View {
    let title: String
    let onBack: () -> Void
    var accessorySystemImage: String? = nil
    var accessoryLabel: String = ""
    var onAccessory: () -> Void = {}
    var body: some View {
        HStack(spacing: 8) {
            Button(action: onBack) { Image(systemName: "chevron.left") }
                .buttonStyle(RelayCircularIconButtonStyle())
                .help("返回首页").accessibilityLabel("返回首页")
            Text(title).font(.system(size: 16, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let accessorySystemImage {
                Button(action: onAccessory) { Image(systemName: accessorySystemImage) }
                    .buttonStyle(RelayCircularIconButtonStyle())
                    .help(accessoryLabel).accessibilityLabel(accessoryLabel)
            }
        }
        .frame(height: RelayVisualStyle.navigationHeight)
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
    }
}

/// Actions sit on the page itself, separated by a quiet inset rule, never a second panel.
struct RelayPageFooter<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 10, content: content)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .overlay(alignment: .top) { Divider().opacity(0.35).padding(.horizontal, 14) }
    }
}

/// Keep the result by its action, even when the fields scroll off screen.
struct RelayFormFeedback: View {
    let error: String?
    var success: String? = nil

    var body: some View {
        if let message = error ?? success {
            let label = Label(message, systemImage: error == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(error == nil ? Color.primary : .red)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            ViewThatFits(in: .vertical) {
                label
                ScrollView { label }.frame(height: 72)
            }
            .frame(maxHeight: 72, alignment: .bottomLeading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 6)
        }
    }
}

/// One glass surface per panel. Keep the content subtree (including focus and
/// in-flight forms) mounted when the system changes its accessibility settings.
private struct RelayPanelSurface: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let solid = reduceTransparency || contrast == .increased
        content
            .background {
                // Keep glass out of the control hierarchy. The thin blur diffuses
                // text in other windows that would read through Clear alone.
                if solid {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(scheme == .dark ? Color.black.opacity(0.38) : Color.white.opacity(0.12))
                        .glassEffect(.clear, in: shape)
                        .background(.ultraThinMaterial, in: shape)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if solid {
                    shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.55 : 0.25), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .tint(.accentColor)
    }
}

/// Separate groups with a light wash on the panel, not an opaque card or a
/// second glass pass. The summary retains its budget/consumption accent.
private struct RelaySurface: ViewModifier {
    enum Kind { case content, inset, summary }
    let kind: Kind
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let solid = reduceTransparency || contrast == .increased
        content
            .background {
                if solid {
                    shape.fill(Color(nsColor: .controlBackgroundColor))
                } else {
                    switch kind {
                    case .content: shape.fill(.primary.opacity(scheme == .dark ? 0.06 : 0.035))
                    case .summary: shape.fill(Color.accentColor.opacity(scheme == .dark ? 0.1 : 0.065))
                    case .inset: shape.fill(.primary.opacity(scheme == .dark ? 0.045 : 0.025))
                    }
                }
            }
            .overlay {
                shape.strokeBorder(Color.primary.opacity(solid ? 0.45 : (kind == .inset ? 0.04 : 0.08)),
                                   lineWidth: solid ? 1 : 0.5)
                    .allowsHitTesting(false)
            }
            .tint(.accentColor)
    }
}

/// The label keeps its intrinsic width while the action is in progress.
/// The native Button owns activation and cancellation; only release animates.
public struct RelayCapsuleButtonStyle: ButtonStyle {
    public enum Emphasis { case primary, secondary }
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityShowBorders) private var showBorders
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let emphasis: Emphasis
    let isLoading: Bool

    public init(_ emphasis: Emphasis, isLoading: Bool = false) {
        self.emphasis = emphasis
        self.isLoading = isLoading
    }

    public func makeBody(configuration: Configuration) -> some View {
        let primary = emphasis == .primary
        let tint = configuration.role == .destructive ? Color.red : Color.accentColor
        let pressed = isEnabled && !isLoading && configuration.isPressed
        let border = showBorders || contrast == .increased
        let secondaryFill = reduceTransparency || contrast == .increased
            ? Color(nsColor: .controlBackgroundColor) : Color.primary.opacity(0.065)
        configuration.label
            .font(.callout.weight(primary ? .semibold : .medium))
            .foregroundStyle(primary ? .white : tint)
            .opacity(isLoading ? 0 : 1)
            .padding(.horizontal, primary ? 15 : 13)
            .frame(minHeight: RelayVisualStyle.buttonHeight)
            .background(primary ? tint : secondaryFill, in: Capsule())
            .overlay {
                if !primary || border {
                    Capsule().strokeBorder(Color.primary.opacity(border ? 0.55 : 0.12),
                                           lineWidth: border ? 1 : 0.5).allowsHitTesting(false)
                }
                if isLoading {
                    ProgressView("处理中").labelsHidden().controlSize(.small).tint(primary ? .white : tint)
                }
            }
            .contentShape(Capsule())
            .brightness(pressed ? -0.08 : 0)
            .opacity(isEnabled || isLoading ? 1 : 0.4)
            .scaleEffect(pressed && !reduceMotion ? 0.98 : 1)
            .animation(pressed || reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 1), value: pressed)
            .allowsHitTesting(!isLoading)
            .accessibilityValue(isLoading ? "处理中" : "")
    }
}

public struct RelayCircularIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityShowBorders) private var showBorders
    public let diameter: CGFloat
    public let isSelected: Bool
    public init(diameter: CGFloat = RelayVisualStyle.iconButtonDiameter, isSelected: Bool = false) {
        self.diameter = diameter; self.isSelected = isSelected
    }
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .frame(width: diameter, height: diameter)
            .background((isSelected ? Color.accentColor : .primary)
                .opacity(configuration.isPressed ? 0.2 : isSelected ? 0.12 : 0.05), in: Circle())
            .overlay {
                if showBorders || contrast == .increased {
                    Circle().strokeBorder(Color.primary.opacity(0.55), lineWidth: 1).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

/// Rows give local feedback without scaling the surrounding list or typography.
public struct RelayCardButtonStyle: ButtonStyle {
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(RelayRowFeedback(isPressed: configuration.isPressed))
    }
}

private struct RelayRowFeedback: ViewModifier {
    let isPressed: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func body(content: Content) -> some View {
        let pressed = isEnabled && isPressed
        let active = isEnabled && hovering
        let shape = RoundedRectangle(cornerRadius: RelayVisualStyle.radiusMedium, style: .continuous)
        content
            .contentShape(Rectangle())
            .overlay {
                shape.fill(Color.accentColor.opacity(pressed ? 0.14 : active ? 0.06 : 0)).allowsHitTesting(false)
                if contrast == .increased && (pressed || active) {
                    shape.strokeBorder(Color.primary, lineWidth: pressed ? 2 : 1).allowsHitTesting(false)
                }
            }
            .onHover { hovering = $0 }
            .opacity(isEnabled ? 1 : 0.45)
    }
}

public struct RelayTextButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(configuration.role == .destructive ? Color.red : Color.accentColor)
            .padding(.horizontal, 6)
            .frame(minHeight: RelayVisualStyle.buttonHeight)
            .background(Color.accentColor.opacity(configuration.isPressed ? 0.1 : 0), in: Capsule())
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

private struct RelayInputSurfaceModifier: ViewModifier {
    let isFocused: Bool
    let cornerRadius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        let solid = reduceTransparency || contrast == .increased
        content
            .background(Color(nsColor: .textBackgroundColor).opacity(solid ? 1 : isFocused ? 0.34 : 0.18),
                        in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(isFocused ? Color.accentColor : Color.primary.opacity(contrast == .increased ? 0.45 : 0.1),
                                  lineWidth: isFocused ? 2 : contrast == .increased ? 1 : 0.5)
                    .allowsHitTesting(false)
            }
    }
}

private struct RelayFormFieldModifier: ViewModifier {
    @FocusState private var isFocused: Bool
    @Environment(\.isEnabled) private var isEnabled
    func body(content: Content) -> some View {
        content.textFieldStyle(.plain)
            .font(.callout)
            .focused($isFocused)
            .padding(.horizontal, 10)
            .frame(minHeight: RelayVisualStyle.inputHeight)
            .modifier(RelayInputSurfaceModifier(isFocused: isFocused, cornerRadius: RelayVisualStyle.radiusSmall))
            .opacity(isEnabled ? 1 : 0.5)
    }
}

struct RelaySearchField: View {
    @Binding var text: String
    @FocusState private var isFocused: Bool
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索站点或账户", text: $text)
                .textFieldStyle(.plain).focused($isFocused)
                .accessibilityLabel("搜索账户、站点、服务商或分组")
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark") }
                    .buttonStyle(RelayCircularIconButtonStyle(diameter: 20))
                    .accessibilityLabel("清除搜索")
            }
        }
        .font(.callout).padding(.horizontal, 10)
        .frame(height: RelayVisualStyle.inputHeight)
        .modifier(RelayInputSurfaceModifier(isFocused: isFocused, cornerRadius: 10))
    }
}

struct RelayProviderIcon: View {
    let kind: ProviderKind
    var size: CGFloat = 34
    private var color: Color {
        switch kind {
        case .deepseek: return Color(red: 0.30, green: 0.42, blue: 0.91)
        case .pipio: return Color(red: 0.23, green: 0.44, blue: 0.35)
        default: return .secondary
        }
    }
    var body: some View {
        Group {
            switch kind {
            case .deepseek:
                Canvas { context, bounds in
                    let coordinates: [(CGFloat, CGFloat)] = [(6,19),(7,12),(13,10),(19,12),(24,17),(29,12),(28,21),(24,24),(15,24),(10,22)]
                    let points = coordinates.map { CGPoint(x: $0.0 / 34 * bounds.width, y: $0.1 / 34 * bounds.height) }
                    var path = Path(); path.addLines(points); path.closeSubpath()
                    context.fill(path, with: .color(color))
                    context.fill(Path(ellipseIn: CGRect(x: bounds.width * 12 / 34, y: bounds.height * 15 / 34,
                        width: bounds.width * 1.5 / 34, height: bounds.height * 1.5 / 34)), with: .color(.white))
                }
            case .pipio:
                Text("P").font(.system(size: size * 0.56, weight: .semibold)).foregroundStyle(color)
            default:
                Image(systemName: kind == .workbuddy2api ? "bolt.fill" : "network")
                    .font(.system(size: size * 0.48, weight: .medium)).foregroundStyle(color)
            }
        }
            .frame(width: size, height: size)
            .background(color.opacity(0.075), in: RoundedRectangle(cornerRadius: size * 0.3))
            .accessibilityHidden(true)
    }
}

public extension View {
    func relayPanelSurface(cornerRadius: CGFloat = RelayVisualStyle.panelCornerRadius) -> some View {
        modifier(RelayPanelSurface(cornerRadius: cornerRadius)).relayInitialFocus()
            #if RELAY_NAVIGATION_CHECKS
            // Ask SwiftUI to publish its accessibility tree for the test process
            // without requiring VoiceOver or changing the user's preferences.
            .environment(\.accessibilityEnabled, true)
            #endif
    }
    func relaySummarySurface() -> some View {
        modifier(RelaySurface(kind: .summary, cornerRadius: 14))
    }
    func relayContentSurface(cornerRadius: CGFloat = RelayVisualStyle.cardCornerRadius) -> some View {
        modifier(RelaySurface(kind: .content, cornerRadius: cornerRadius))
    }
    func relayInsetSurface(cornerRadius: CGFloat = RelayVisualStyle.radiusSmall) -> some View {
        modifier(RelaySurface(kind: .inset, cornerRadius: cornerRadius))
    }
    func relayFormField() -> some View { modifier(RelayFormFieldModifier()) }
}
