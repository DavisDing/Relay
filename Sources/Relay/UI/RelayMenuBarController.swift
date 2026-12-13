import AppKit
import Combine
import SwiftUI

/// AppKit shell for the menu-bar popover and its auxiliary pages.
///
/// The dashboard stays a lightweight NSPopover, while forms and detail pages
/// use borderless key windows with the same panel surface as the dashboard.
/// SwiftUI sheets hosted directly by an NSPopover are unreliable in accessory
/// applications: the transient popover can close or lose key-window status as
/// soon as a sheet is interacted with.
private final class RelayPanelWindow: NSWindow {
    var prepareToClose: (() -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func close() {
        guard prepareToClose?() ?? true else { return }
        super.close()
    }
}

private struct RelayAuxiliaryPanel<Content: View>: View {
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .followSystem
    private let size: CGSize
    private let content: Content

    init(size: CGSize, @ViewBuilder content: () -> Content) {
        self.size = size
        self.content = content()
    }

    private var preferredColorScheme: ColorScheme? {
        RelayVisualStyle.preferredColorScheme(for: appearanceMode)
    }

    var body: some View {
        content
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: RelayVisualStyle.auxiliaryPanelCornerRadius, style: .continuous))
            .preferredColorScheme(preferredColorScheme)
    }
}

@MainActor
public final class RelayMenuBarController: NSObject, NSWindowDelegate, NSPopoverDelegate {
    private let store: RelayStore
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var storeObservation: AnyCancellable?
    private var globalMouseMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var appearanceObserver: NSObjectProtocol?
    private var auxiliaryWindowController: NSWindowController?
    private var auxiliaryCloseHandler: RelayPageCloseHandler?
    private let onApplyGlobalShortcut: ((GlobalShortcutConfiguration) -> GlobalShortcutRegistrationOutcome)?
    private let updateState: RelayUpdateState

    private let statusItemAutosaveName = NSStatusItem.AutosaveName("cloud.dinghao.relay.status-item")
    private let fixedStatusItemLength: CGFloat = 70
    // Match the compact visual scale used by native macOS menu-bar items.
    private let statusItemSymbolPointSize: CGFloat = 14

    public init(
        store: RelayStore,
        initialGlobalShortcutConfiguration: GlobalShortcutConfiguration = GlobalShortcutConfigurationStore.load(),
        onApplyGlobalShortcut: ((GlobalShortcutConfiguration) -> GlobalShortcutRegistrationOutcome)? = nil
    ) {
        self.store = store
        self.onApplyGlobalShortcut = onApplyGlobalShortcut
        self.updateState = RelayUpdateState()
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        // Keep a stable public identity and make the item non-removable. Hidden
        // Bar can still be configured by the user, but Relay no longer behaves
        // like a disposable status item or changes identity on each launch.
        statusItem.autosaveName = statusItemAutosaveName
        statusItem.behavior = []
        statusItem.isVisible = true

        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleStatusItemClick(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.imageScaling = .scaleProportionallyDown
        statusItem.button?.alignment = .center
        statusItem.button?.toolTip = "Relay（左键打开，右键显示菜单）"
        statusItem.button?.cell?.usesSingleLineMode = true
        statusItem.button?.cell?.lineBreakMode = .byTruncatingTail

        // Do not use .transient here. A transient popover is allowed to dismiss
        // itself when an accessory app presents or activates another window,
        // which made the settings and account forms appear unclickable.
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
        popover.contentSize = NSSize(width: RelayVisualStyle.panelWidth, height: RelayVisualStyle.panelHeight)
        popover.contentViewController = NSHostingController(
            rootView: MainPopoverView(
                store: store,
                initialGlobalShortcutConfiguration: initialGlobalShortcutConfiguration,
                onApplyGlobalShortcut: onApplyGlobalShortcut,
                onPresentAddAccount: { [weak self] in self?.showAddAccountWindow() },
                onPresentSettings: { [weak self] in self?.showSettingsWindow() },
                onPresentDetail: { [weak self] account in
                    self?.showAccountDetailWindow(accountID: account.id)
                },
                onPresentEdit: { [weak self] account in self?.showAccountEditWindow(account: account) },
                onPresentConsumptionOverview: { [weak self] in self?.showConsumptionOverviewWindow() },
                onPresentAccountManagement: { [weak self] in self?.showSettingsWindow(manageAccounts: true) }
            )
        )

        storeObservation = store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateStatusItem() }
        }
        installDismissMonitors()
        installAppearanceObservation()
        applyConfiguredAppearance()
        updateStatusItem()
        // Perform one silent release check for every app launch. The result is
        // shared with Settings → 关于 so opening that page does not duplicate
        // the request.
        Task { @MainActor [weak self] in
            _ = await self?.updateState.checkForUpdates()
        }
    }

    deinit {
        storeObservation?.cancel()
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    public func toggle() {
        defer { resetStatusItemHighlight() }
        pendingDashboardReturn = nil
        guard let button = statusItem.button else { return }
        // Restore the existing hosting controller, including SwiftUI form state.
        // Only an explicit cancel/save/close may destroy a draft.
        if let window = auxiliaryWindowController?.window {
            if window.isVisible && NSApp.isActive && window.isKeyWindow {
                window.orderOut(nil)
            } else {
                NSApp.activate(ignoringOtherApps: true)
                window.deminiaturize(nil)
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(window.initialFirstResponder)
            }
            return
        }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            if let window = popover.contentViewController?.view.window {
                window.makeFirstResponder(window.initialFirstResponder)
            }
        }
    }

    public func close() {
        defer { resetStatusItemHighlight() }
        pendingDashboardReturn = nil
        if popover.isShown { popover.performClose(nil) }
        auxiliaryWindowController?.window?.orderOut(nil)
    }

    @objc private func handleStatusItemClick(_ sender: Any?) {
        let isContextMenu = NSApp.currentEvent?.type == .rightMouseUp
        resetStatusItemHighlight()
        // Let native button tracking finish before activating a window or
        // entering the context menu's nested event loop. Capture the event now:
        // NSApp.currentEvent may have changed when this block runs.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if isContextMenu {
                self.showContextMenu()
            } else {
                self.toggle()
            }
        }
    }

    private func resetStatusItemHighlight() {
        guard let button = statusItem.button else { return }
        button.state = .off
        button.highlight(false)
    }

    public func popoverDidShow(_ notification: Notification) {
        resetStatusItemHighlight()
    }

    public func popoverDidClose(_ notification: Notification) {
        resetStatusItemHighlight()
    }

    private func installDismissMonitors() {
        // The popover is application-defined, so close it explicitly when a
        // click happens in another app. Local events are intentionally not
        // intercepted: controls in the popover and auxiliary windows must
        // receive their normal mouse events.
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.close() }
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.close() }
        }
    }

    private func installAppearanceObservation() {
        appearanceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applyConfiguredAppearance() }
        }
    }

    private func applyConfiguredAppearance() {
        let rawValue = UserDefaults.standard.string(forKey: "appearanceMode")
        let mode = rawValue.flatMap(AppearanceMode.init(rawValue:)) ?? .followSystem
        switch mode {
        case .followSystem:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func showContextMenu() {
        defer { resetStatusItemHighlight() }
        close()
        let menu = NSMenu()
        menu.autoenablesItems = false

        let openItem = menu.addItem(
            withTitle: "打开 Relay",
            action: #selector(openPopoverFromMenu(_:)),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.isEnabled = true

        let refreshItem = menu.addItem(
            withTitle: "立即刷新",
            action: #selector(refreshFromMenu(_:)),
            keyEquivalent: ""
        )
        refreshItem.target = self
        refreshItem.isEnabled = true

        let updateItem = menu.addItem(
            withTitle: "检查更新…",
            action: #selector(checkForUpdatesFromMenu(_:)),
            keyEquivalent: ""
        )
        updateItem.target = self
        updateItem.isEnabled = true

        menu.addItem(.separator())
        let quitItem = menu.addItem(
            withTitle: "退出 Relay",
            action: #selector(quitFromMenu(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        quitItem.isEnabled = true

        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func openPopoverFromMenu(_ sender: Any?) {
        guard !popover.isShown else { return }
        toggle()
    }

    @objc private func refreshFromMenu(_ sender: Any?) {
        Task { await store.refreshAll(forceRateRefresh: true) }
    }

    @objc private func checkForUpdatesFromMenu(_ sender: Any?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.updateState.checkForUpdates()
            guard let result else {
                if case .failed(let message) = self.updateState.status {
                    self.presentUpdateAlert(
                        title: "检查更新失败",
                        message: message,
                        buttons: ["知道了"]
                    )
                }
                return
            }
            switch result {
            case .upToDate(let currentVersion):
                self.presentUpdateAlert(
                    title: "Relay 已是最新版本",
                    message: "当前版本：\(currentVersion)",
                    buttons: ["知道了"]
                )
            case .available(let update):
                let alert = NSAlert()
                alert.messageText = "发现 Relay 新版本 \(update.version)"
                alert.informativeText = "是否下载 macOS Apple Silicon 安装包？下载后会保存到“下载”文件夹。"
                alert.addButton(withTitle: "下载")
                alert.addButton(withTitle: "稍后")
                guard alert.runModal() == .alertFirstButtonReturn else { return }

                do {
                    let downloadedURL = try await self.updateState.download(update)
                    NSWorkspace.shared.activateFileViewerSelecting([downloadedURL])
                    self.presentUpdateAlert(
                        title: "更新包已下载",
                        message: "已保存到：\n\(downloadedURL.path)\n请退出 Relay 后，用新版本替换 Applications 文件夹中的旧版本。",
                        buttons: ["知道了"]
                    )
                } catch {
                    self.presentUpdateAlert(
                        title: "下载失败",
                        message: error.localizedDescription,
                        buttons: ["知道了"]
                    )
                }
            }
        }
    }

    private func presentUpdateAlert(title: String, message: String, buttons: [String]) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        alert.runModal()
    }

    @objc private func quitFromMenu(_ sender: Any?) {
        NSApplication.shared.terminate(nil)
    }

    func prepareForTermination() -> Bool {
        guard auxiliaryCloseHandler?.requestTermination() ?? true else { return false }
        store.cancelRefreshes()
        return true
    }

    // Every auxiliary page returns home on explicit close; hiding remains separate.
    private var pendingDashboardReturn: UUID?

    private func presentAuxiliaryWindow<Content: View>(
        title: String,
        size: NSSize,
        closeHandler: RelayPageCloseHandler? = nil,
        @ViewBuilder content: () -> Content
    ) {
        guard auxiliaryCloseHandler?.requestClose() ?? true else { return }
        // Capture the dashboard content frame before dismissing its popover.
        let anchor: NSRect? = popover.contentViewController.map { controller in
            let view = controller.view
            return view.window?.convertToScreen(view.convert(view.bounds, to: nil)) ?? .zero
        }
        let screen = statusItem.button?.window?.screen
        close()
        // Replacing a page is not user navigation back to the dashboard.
        // Detach before closing so the old window cannot schedule a return home.
        auxiliaryWindowController?.window?.delegate = nil
        (auxiliaryWindowController?.window as? RelayPanelWindow)?.prepareToClose = nil
        auxiliaryCloseHandler?.prepareToClose = nil
        auxiliaryCloseHandler?.prepareToTerminate = nil
        auxiliaryWindowController?.close()
        auxiliaryWindowController = nil
        auxiliaryCloseHandler = closeHandler

        let window = RelayPanelWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.prepareToClose = { [weak closeHandler] in closeHandler?.requestClose() ?? true }
        window.contentViewController = NSHostingController(
            rootView: RelayAuxiliaryPanel(size: size) {
                AnyView(content())
            }
        )
        window.delegate = self

        let controller = NSWindowController(window: window)
        auxiliaryWindowController = controller
        if let screen {
            let visible = screen.visibleFrame
            let buttonFrame = statusItem.button?.window?.frame ?? visible
            let contentTop = anchor.flatMap { $0 == .zero ? nil : $0 }
            let rect = NSRect(
                x: contentTop?.minX ?? (buttonFrame.midX - size.width / 2),
                y: (contentTop?.maxY ?? visible.maxY) - size.height,
                width: size.width, height: size.height
            )
            var frame = window.frameRect(forContentRect: rect)
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
            frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
            window.setFrame(frame, display: false)
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(window.initialFirstResponder)
    }

    private func closeAuxiliaryWindow() {
        // windowWillClose owns cleanup and the common return-to-home behavior.
        auxiliaryWindowController?.close()
    }

    private func showAddAccountWindow() {
        let closeHandler = RelayPageCloseHandler()
        presentAuxiliaryWindow(title: "添加服务商账号", size: NSSize(width: RelayVisualStyle.formPanelWidth, height: RelayVisualStyle.formPanelHeight), closeHandler: closeHandler) {
            AccountAddModalView(
                closeHandler: closeHandler,
                onDismiss: { [weak self] in self?.closeAuxiliaryWindow() },
                onSave: { [weak self] draft in
                    guard let self else { return }
                    try await self.store.addAccount(draft)
                },
                onProbe: { [weak self] draft in
                    guard let self else { throw ProviderError.transport }
                    return try await self.store.probe(draft)
                }
            )
        }
    }

    private func showConsumptionOverviewWindow() {
        presentAuxiliaryWindow(title: "消费总览", size: NSSize(width: RelayVisualStyle.panelWidth, height: RelayVisualStyle.panelHeight)) {
            ConsumptionOverviewView(store: self.store, onClose: { [weak self] in self?.closeAuxiliaryWindow() })
        }
    }

    private func showSettingsWindow(manageAccounts: Bool = false) {
        let closeHandler = RelayPageCloseHandler()
        presentAuxiliaryWindow(title: "Relay 设置", size: NSSize(width: RelayVisualStyle.settingsPanelWidth, height: RelayVisualStyle.settingsPanelHeight), closeHandler: closeHandler) {
            SettingsWindowView(
                initialSettings: self.store.settings,
                initialGlobalShortcutConfiguration: GlobalShortcutConfigurationStore.load(),
                onApplyGlobalShortcut: self.onApplyGlobalShortcut,
                syncStatus: self.store.syncStatus,
                syncConflictReport: self.store.syncConflictReport,
                onResolveSyncConflict: { [weak self] decision in
                    await self?.store.resolveSyncConflict(decision)
                },
                onEditAccount: { [weak self] account in
                    self?.showAccountEditWindow(account: account)
                },
                updateState: self.updateState,
                store: self.store,
                closeHandler: closeHandler,
                onClose: { [weak self] in self?.closeAuxiliaryWindow() },
                onSave: { [weak self] settings in
                    guard let self else { return "Relay 已关闭，设置未保存。" }
                    return self.store.updateSettings(settings)
                },
                initiallyManageAccounts: manageAccounts
            )
        }
    }

    private func showAccountDetailWindow(accountID: String) {
        presentAuxiliaryWindow(title: "账号详情", size: NSSize(width: RelayVisualStyle.detailPanelWidth, height: RelayVisualStyle.detailPanelHeight)) {
            AccountDetailContainerView(
                store: self.store,
                accountID: accountID,
                onClose: { [weak self] in self?.closeAuxiliaryWindow() },
                onSubAccountAction: { [weak self] action, parent, uid in
                    guard let self else { return }
                    try await self.store.performSubAccountAction(action, parentID: parent, externalID: uid)
                }
            )
        }
    }

    private func showAccountEditWindow(account: AccountModel) {
        let closeHandler = RelayPageCloseHandler()
        presentAuxiliaryWindow(title: "编辑账号", size: NSSize(width: RelayVisualStyle.formPanelWidth, height: RelayVisualStyle.formPanelHeight), closeHandler: closeHandler) {
            AccountEditContainerView(
                store: self.store,
                account: account,
                closeHandler: closeHandler,
                onDismiss: { [weak self] in self?.closeAuxiliaryWindow() },
                onSave: { [weak self] name, threshold, credential, rateUpdate, baseURL, tokenUpdate, preferences in
                    guard let self, let id = UUID(uuidString: account.id) else { return }
                    try await self.store.updateAccount(
                        accountID: id,
                        displayName: name,
                        lowBalanceThreshold: threshold,
                        replacementCredential: credential,
                        replacementBaseURL: baseURL,
                        manualUSDToCNY: rateUpdate,
                        deepSeekUserTokenUpdate: tokenUpdate,
                        preferences: preferences
                    )
                }
            )
        }
    }

    public func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === auxiliaryWindowController?.window else { return }
        auxiliaryWindowController = nil
        auxiliaryCloseHandler?.prepareToClose = nil
        auxiliaryCloseHandler?.prepareToTerminate = nil
        auxiliaryCloseHandler = nil
        let request = UUID()
        pendingDashboardReturn = request
        // Wait for AppKit to finish closing any auxiliary page, not just details.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingDashboardReturn == request else { return }
            self.pendingDashboardReturn = nil
            // A later hide/toggle/page change cancels this pending return.
            guard self.auxiliaryWindowController == nil,
                  !self.popover.isShown, let button = self.statusItem.button else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            self.popover.contentViewController?.view.window?.makeKey()
            if let window = self.popover.contentViewController?.view.window {
                window.makeFirstResponder(window.initialFirstResponder)
            }
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let total = store.todaySpendTotalCNY
        let presentation = MenuBarStatusPresentation(
            todaySpendAmount: total.isComplete && store.settings.showTodayInMenuBar ? total.value?.amount : nil,
            isRefreshing: store.isRefreshing,
            hasWarning: store.hasAnyWarning || store.hasLowBalance
        )
        let symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: statusItemSymbolPointSize,
            weight: .regular
        )
        let image = NSImage(
            systemSymbolName: presentation.symbolName,
            accessibilityDescription: presentation.statusDescription
        )?.withSymbolConfiguration(symbolConfiguration)
        image?.isTemplate = true
        button.image = image
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = nil
        button.imagePosition = presentation.title.isEmpty ? .imageOnly : .imageLeading
        button.alignment = .center
        button.title = presentation.title
        button.font = NSFont.monospacedDigitSystemFont(
            ofSize: NSFont.smallSystemFontSize,
            weight: .regular
        )
        button.toolTip = presentation.toolTip
        button.setAccessibilityLabel(presentation.toolTip)
        let fixedWidth = UserDefaults.standard.object(forKey: "fixedMenuBarWidth") as? Bool ?? true
        // Keep Relay accessible, but don't reserve empty metric space or show --.
        statusItem.length = presentation.title.isEmpty ? NSStatusItem.squareLength
            : (fixedWidth ? fixedStatusItemLength : NSStatusItem.variableLength)
    }
}
