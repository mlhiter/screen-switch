import AppKit
import ScreenSwitchCore

/// 菜单栏状态项与交互菜单控制器。
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let coordinator: SwitchCoordinator
    private let toDeskMonitor: ToDeskMonitor
    private let loginItemManager: LoginItemManager
    private let appVersion: String

    private let menu = NSMenu()
    private var latestState: CoordinatorState

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(
        coordinator: SwitchCoordinator,
        toDeskMonitor: ToDeskMonitor,
        loginItemManager: LoginItemManager,
        appVersion: String
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.coordinator = coordinator
        self.toDeskMonitor = toDeskMonitor
        self.loginItemManager = loginItemManager
        self.appVersion = appVersion
        self.latestState = coordinator.state
        super.init()

        menu.delegate = self
        menu.autoenablesItems = false

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarButtonClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        coordinator.onStateChanged = { [weak self] newState in
            self?.applyState(newState)
        }

        applyState(coordinator.state)
    }

    // MARK: - Status Button Click

    @objc private func handleStatusBarButtonClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        // 按住 Option 点击菜单栏图标：直接一键切换单屏/双屏
        if let event = event, event.modifierFlags.contains(.option), event.type == .leftMouseUp {
            coordinator.toggleDisplayModeManually()
            return
        }

        // 其余左键/右键点击：刷新并弹出原生菜单
        rebuildMenu(with: latestState)
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        // 弹出完毕后解除常驻绑定，以便下次继续截获 Option+点击手势
        DispatchQueue.main.async { [weak self] in
            self?.statusItem.menu = nil
        }
    }

    // MARK: - State Rendering

    private func applyState(_ state: CoordinatorState) {
        latestState = state
        updateStatusBarButton(with: state)
        if menu.supermenu == nil {
            rebuildMenu(with: state)
        }
    }

    private func updateStatusBarButton(with state: CoordinatorState) {
        guard let button = statusItem.button else { return }
        button.image = StatusBarIcon.image(for: state)
        button.imagePosition = .imageOnly

        let modeLabel: String
        switch state.topology.state {
        case .singlePhysical:
            modeLabel = "单显示器"
        case .extendedMulti:
            modeLabel = "扩展双屏（办公模式）"
        case .mirroredSingle:
            modeLabel = state.autoSwitchedToSingle ? "镜像单屏（远程自动）" : "镜像单屏（手动）"
        }

        button.toolTip = "ScreenSwitch — \(modeLabel)\nToDesk：\(state.toDeskStatus.summaryText)\n提示：按住 ⌥ Option 点击图标可一键切换"
    }

    // MARK: - Menu Construction

    private func rebuildMenu(with state: CoordinatorState) {
        menu.removeAllItems()

        // 1. 当前模式标题
        let modeTitle = disabledInfoItem(title: modeHeadline(for: state), isBold: true)
        menu.addItem(modeTitle)

        if let pending = state.pendingAutoTransitionDescription {
            menu.addItem(disabledInfoItem(title: "⏳ \(pending)"))
        }

        if state.manualOverrideSessionActive && state.toDeskStatus.isBeingRemotelyControlled {
            menu.addItem(disabledInfoItem(title: "✋ 本轮远程已手动覆盖，暂不自动切换"))
        }

        if let err = state.lastErrorMessage {
            menu.addItem(disabledInfoItem(title: "⚠️ \(err)"))
        }

        menu.addItem(.separator())

        // 2. 显示器拓扑明细
        let displaysHeader = disabledInfoItem(title: "显示器拓扑（\(state.topology.physicalDisplayCount) 块在线）")
        menu.addItem(displaysHeader)

        if state.topology.displays.isEmpty {
            menu.addItem(disabledInfoItem(title: "  • 未检测到在线显示器"))
        } else {
            for display in state.topology.displays {
                menu.addItem(disabledInfoItem(title: formatDisplayLine(display)))
            }
        }

        if !state.topology.hasMultiplePhysicalDisplays {
            menu.addItem(disabledInfoItem(title: "  提示：仅 1 块显示器时自动跳过切换"))
        }

        menu.addItem(.separator())

        // 3. ToDesk 检测状态
        menu.addItem(disabledInfoItem(title: "ToDesk：\(state.toDeskStatus.summaryText)"))
        if case .remoteControlActive(let sessions) = state.toDeskStatus, let first = sessions.first {
            var details: [String] = []
            if let port = first.localPort { details.append("Port \(port)") }
            if first.parentIsSessionProxy { details.append("受控会话") }
            if !details.isEmpty {
                menu.addItem(disabledInfoItem(title: "  • \(details.joined(separator: " · "))"))
            }
        }

        menu.addItem(.separator())

        // 4. 手动切换操作
        if state.topology.hasMultiplePhysicalDisplays {
            let toSingleItem = NSMenuItem(
                title: "切换为单屏模式（镜像合并）",
                action: #selector(handleSwitchToSingle),
                keyEquivalent: "1"
            )
            toSingleItem.target = self
            toSingleItem.state = state.isCurrentlyMirroredSingle ? .on : .off
            toSingleItem.isEnabled = !state.isCurrentlyMirroredSingle
            menu.addItem(toSingleItem)

            let toDualItem = NSMenuItem(
                title: "切换为双屏模式（恢复扩展）",
                action: #selector(handleSwitchToDual),
                keyEquivalent: "2"
            )
            toDualItem.target = self
            toDualItem.state = state.isCurrentlyExtendedMulti ? .on : .off
            toDualItem.isEnabled = !state.isCurrentlyExtendedMulti
            menu.addItem(toDualItem)
        } else {
            let unavailableItem = disabledInfoItem(title: "单屏/双屏切换（仅检测到 1 块显示器）")
            menu.addItem(unavailableItem)
        }

        menu.addItem(.separator())

        // 5. 自动化与开机自启设置
        let autoItem = NSMenuItem(
            title: "ToDesk 远程时自动切单屏",
            action: #selector(handleToggleAutoSwitch),
            keyEquivalent: ""
        )
        autoItem.target = self
        autoItem.state = state.autoSwitchEnabled ? .on : .off
        autoItem.isEnabled = true
        menu.addItem(autoItem)

        // 断开防抖子菜单
        let debounceParent = NSMenuItem(
            title: String(format: "断开防抖延迟（%.0f 秒）", state.exitDebounceSeconds),
            action: nil,
            keyEquivalent: ""
        )
        let debounceMenu = NSMenu()
        for seconds in [2.0, 4.0, 8.0, 12.0] {
            let label = seconds == 4.0 ? "4 秒（推荐）" : String(format: "%.0f 秒", seconds)
            let item = NSMenuItem(
                title: label,
                action: #selector(handleSelectDebounce(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = seconds
            item.state = abs(state.exitDebounceSeconds - seconds) < 0.5 ? .on : .off
            debounceMenu.addItem(item)
        }
        debounceParent.submenu = debounceMenu
        menu.addItem(debounceParent)

        // 开机自启开关
        let loginState = loginItemManager.currentState()
        let loginTitle: String
        switch loginState {
        case .enabled:
            loginTitle = "开机自动启动"
        case .requiresApproval:
            loginTitle = "开机自动启动（需在系统设置批准）"
        case .disabled:
            loginTitle = "开机自动启动"
        }
        let loginItem = NSMenuItem(
            title: loginTitle,
            action: #selector(handleToggleLoginItem),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = loginState.isEnabledOrPending ? .on : .off
        loginItem.isEnabled = true
        menu.addItem(loginItem)

        if loginState == .requiresApproval {
            let openSettingsItem = NSMenuItem(
                title: "  打开系统登录项设置...",
                action: #selector(handleOpenLoginItemSettings),
                keyEquivalent: ""
            )
            openSettingsItem.target = self
            openSettingsItem.isEnabled = true
            menu.addItem(openSettingsItem)
        }

        menu.addItem(.separator())

        // 6. 工具与诊断
        let refreshItem = NSMenuItem(
            title: "刷新状态",
            action: #selector(handleRefreshNow),
            keyEquivalent: "r"
        )
        refreshItem.target = self
        refreshItem.isEnabled = true
        menu.addItem(refreshItem)

        if state.isCurrentlyExtendedMulti {
            let restoreLayoutItem = NSMenuItem(
                title: "修复/恢复已保存的双屏分辨率与排列",
                action: #selector(handleRestoreSavedLayout),
                keyEquivalent: ""
            )
            restoreLayoutItem.target = self
            restoreLayoutItem.isEnabled = true
            menu.addItem(restoreLayoutItem)
        }

        let resetLayoutItem = NSMenuItem(
            title: "重置已保存的双屏布局快照",
            action: #selector(handleResetSavedLayout),
            keyEquivalent: ""
        )
        resetLayoutItem.target = self
        resetLayoutItem.isEnabled = coordinator.hasSavedLayoutForCurrentDisplays()
        menu.addItem(resetLayoutItem)

        let logsParent = NSMenuItem(title: "最近活动日志", action: nil, keyEquivalent: "")
        let logsMenu = NSMenu()
        if state.recentLogs.isEmpty {
            logsMenu.addItem(disabledInfoItem(title: "暂无日志"))
        } else {
            for entry in state.recentLogs.prefix(12) {
                let ts = Self.timeFormatter.string(from: entry.timestamp)
                logsMenu.addItem(disabledInfoItem(title: "[\(ts)] \(entry.message)"))
            }
        }
        logsMenu.addItem(.separator())
        let copyDiagItem = NSMenuItem(
            title: "复制完整诊断信息",
            action: #selector(handleCopyDiagnostics),
            keyEquivalent: ""
        )
        copyDiagItem.target = self
        copyDiagItem.isEnabled = true
        logsMenu.addItem(copyDiagItem)
        logsParent.submenu = logsMenu
        menu.addItem(logsParent)

        menu.addItem(.separator())

        // 7. 关于与退出
        let aboutItem = NSMenuItem(
            title: "关于 ScreenSwitch (v\(appVersion))",
            action: #selector(handleShowAbout),
            keyEquivalent: ""
        )
        aboutItem.target = self
        aboutItem.isEnabled = true
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(
            title: "退出 ScreenSwitch",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        quitItem.isEnabled = true
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func handleSwitchToSingle() {
        coordinator.switchToSingleManually()
    }

    @objc private func handleSwitchToDual() {
        coordinator.switchToDualManually()
    }

    @objc private func handleToggleAutoSwitch() {
        coordinator.setAutoSwitchEnabled(!latestState.autoSwitchEnabled)
    }

    @objc private func handleSelectDebounce(_ sender: NSMenuItem) {
        if let seconds = sender.representedObject as? TimeInterval {
            coordinator.setExitDebounceSeconds(seconds)
        }
    }

    @objc private func handleToggleLoginItem() {
        let targetEnabled = !loginItemManager.currentState().isEnabledOrPending
        do {
            let newState = try loginItemManager.setEnabled(targetEnabled)
            if newState == .requiresApproval {
                showAlert(
                    title: "请在系统设置中允许开机自启",
                    message: "系统已登记 ScreenSwitch 登录项，请在「系统设置 → 通用 → 登录项与扩展」中批准启用。"
                )
            }
            rebuildMenu(with: latestState)
        } catch {
            showAlert(
                title: "设置开机自启失败",
                message: error.localizedDescription
            )
        }
    }

    @objc private func handleOpenLoginItemSettings() {
        loginItemManager.openSystemLoginItemsSettings()
    }

    @objc private func handleRefreshNow() {
        coordinator.refreshNow()
        toDeskMonitor.refreshNow()
    }

    @objc private func handleRestoreSavedLayout() {
        coordinator.restoreSavedLayoutManually()
    }

    @objc private func handleResetSavedLayout() {
        coordinator.resetSavedLayoutForCurrentDisplays()
    }

    @objc private func handleCopyDiagnostics() {
        let report = DiagnosticFormatter.buildReport(
            topology: latestState.topology,
            toDeskStatus: latestState.toDeskStatus,
            loginItemState: loginItemManager.currentState(),
            autoSwitchEnabled: latestState.autoSwitchEnabled,
            exitDebounceSeconds: latestState.exitDebounceSeconds,
            recentLogs: latestState.recentLogs,
            appVersion: appVersion
        )
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(report, forType: .string)
    }

    @objc private func handleShowAbout() {
        NSApp.activate(ignoringOtherApps: true)
        showAlert(
            title: "ScreenSwitch v\(appVersion)",
            message: """
            轻量级原生 macOS 菜单栏工具，专为双屏 Mac + ToDesk 远程办公设计。

            • 仅使用 Apple 官方公开 CoreGraphics 镜像 API（CGConfigureDisplayMirrorOfDisplay），零私有 API、零第三方依赖；
            • 自动保存并恢复扩展布局、分辨率与竖屏排列；
            • 精准识别 ToDesk 受控端远程桌面会话（不误伤主控他人或待机状态）；
            • 快捷提示：按住 ⌥ Option 点击菜单栏图标可直接一键切换单屏/双屏。
            """
        )
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - Formatting Helpers

    private func disabledInfoItem(title: String, isBold: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if isBold {
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)]
            )
        }
        return item
    }

    private func modeHeadline(for state: CoordinatorState) -> String {
        switch state.topology.state {
        case .singlePhysical:
            return "当前模式：单显示器"
        case .extendedMulti:
            return "当前模式：扩展双屏（办公模式）"
        case .mirroredSingle:
            if state.autoSwitchedToSingle {
                return "当前模式：镜像单屏（远程模式 · 自动）"
            }
            return "当前模式：镜像单屏（远程模式 · 手动）"
        }
    }

    private func formatDisplayLine(_ display: DisplaySnapshot) -> String {
        var tags: [String] = []
        if display.isMain {
            tags.append("主屏")
        } else if display.isSlaveMirror || display.isMirrored {
            tags.append("已镜像")
        } else {
            tags.append("副屏")
        }
        if display.rotationDegrees != 0 {
            tags.append("\(display.rotationDegrees)°")
        }

        let resText = display.mode?.humanSummary ?? "\(Int(display.bounds.width))×\(Int(display.bounds.height))"
        return "  • \(display.name) — \(resText)（\(tags.joined(separator: " · "))）"
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

/// 生成只读诊断文本（用于 CLI `--diagnose` 与菜单栏一键复制诊断信息）。
enum DiagnosticFormatter {
    static func buildReport(
        topology: DisplayTopology,
        toDeskStatus: ToDeskStatus,
        loginItemState: LoginItemState,
        autoSwitchEnabled: Bool,
        exitDebounceSeconds: TimeInterval,
        recentLogs: [ActivityLogEntry],
        appVersion: String
    ) -> String {
        var lines: [String] = []
        lines.append("=== ScreenSwitch v\(appVersion) 诊断报告 ===")
        lines.append("系统版本: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("显示状态: \(topology.state.rawValue) (在线显示器: \(topology.physicalDisplayCount))")
        lines.append("拓扑签名: \(topology.topologySignature)")
        for d in topology.displays {
            let modeStr = d.mode.map { "\($0.width)x\($0.height) [pixel \($0.pixelWidth)x\($0.pixelHeight)] @ \(String(format: "%.0f", $0.refreshRate))Hz (ioID=\($0.ioDisplayModeID))" } ?? "unknown"
            let mirrorStr = d.mirrorMasterID.map { "mirrorOf=\($0)" } ?? "independent"
            lines.append("  - ID=\(d.displayID) name=\"\(d.name)\" main=\(d.isMain) rot=\(d.rotationDegrees)° origin=(\(d.bounds.originX),\(d.bounds.originY)) \(mirrorStr) mode=\(modeStr) fp=\(d.fingerprint.stableKey)")
        }
        lines.append("ToDesk 状态: \(toDeskStatus.summaryText)")
        if case .remoteControlActive(let sessions) = toDeskStatus {
            for s in sessions {
                lines.append("  - Session PID=\(s.pid) PPID=\(s.ppid) proxyParent=\(s.parentIsSessionProxy) port=\(s.localPort ?? "-") myid=\(s.myID ?? "-") launchId=\(s.launchID ?? "-")")
            }
        }
        lines.append("自动切单屏: \(autoSwitchEnabled ? "开启" : "关闭") (断开防抖: \(Int(exitDebounceSeconds))s)")
        lines.append("开机自启: \(loginItemState)")
        if !recentLogs.isEmpty {
            lines.append("最近日志:")
            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            for entry in recentLogs.prefix(10) {
                lines.append("  [\(df.string(from: entry.timestamp))] \(entry.message)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
