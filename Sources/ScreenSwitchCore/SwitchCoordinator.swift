import Foundation

/// 定时防抖调度抽象，便于单元测试可控推进虚拟时间。
public protocol DebounceScheduler: AnyObject {
    func schedule(after delay: TimeInterval, action: @escaping () -> Void) -> AnyObject
    func cancel(_ token: AnyObject)
}

/// 基于主线程 DispatchWorkItem 的默认防抖调度器。
public final class MainQueueDebounceScheduler: DebounceScheduler {
    private final class Token {
        let workItem: DispatchWorkItem
        init(_ workItem: DispatchWorkItem) {
            self.workItem = workItem
        }
    }

    public init() {}

    public func schedule(after delay: TimeInterval, action: @escaping () -> Void) -> AnyObject {
        let workItem = DispatchWorkItem(block: action)
        let token = Token(workItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: workItem)
        return token
    }

    public func cancel(_ token: AnyObject) {
        if let token = token as? Token {
            token.workItem.cancel()
        }
    }
}

/// 活动日志条目（供菜单栏快速排查）。
public struct ActivityLogEntry: Equatable, Sendable {
    public let timestamp: Date
    public let message: String

    public init(timestamp: Date = Date(), message: String) {
        self.timestamp = timestamp
        self.message = message
    }
}

/// 对外暴露的完整 UI 状态快照。
public struct CoordinatorState: Equatable, Sendable {
    public let topology: DisplayTopology
    public let toDeskStatus: ToDeskStatus
    public let autoSwitchEnabled: Bool
    public let exitDebounceSeconds: TimeInterval
    public let autoSwitchedToSingle: Bool
    public let manualOverrideSessionActive: Bool
    public let pendingAutoTransitionDescription: String?
    public let lastErrorMessage: String?
    public let recentLogs: [ActivityLogEntry]

    public var isCurrentlyMirroredSingle: Bool {
        topology.state == .mirroredSingle
    }

    public var isCurrentlyExtendedMulti: Bool {
        topology.state == .extendedMulti
    }
}

/// 核心状态协调器：统一管理手动切换、ToDesk 自动检测、防抖与手动覆盖边界状态。
public final class SwitchCoordinator {
    public enum DefaultsKey {
        public static let autoSwitchEnabled = "com.mlhiter.ScreenSwitch.autoSwitchEnabled"
        public static let exitDebounceSeconds = "com.mlhiter.ScreenSwitch.exitDebounceSeconds"
    }

    private let backend: DisplayBackend
    private let scheduler: DebounceScheduler
    private let defaults: UserDefaults
    private let enterDebounceSeconds: TimeInterval
    private let maxLogEntries = 30

    private var topology: DisplayTopology
    private var toDeskStatus: ToDeskStatus = .notRunning
    private var autoSwitchEnabled: Bool
    private var exitDebounceSeconds: TimeInterval

    /// 标记当前镜像单屏是否是由 ToDesk 自动检测触发的。
    private var autoSwitchedToSingle: Bool = false
    /// 标记当前这一轮 ToDesk 远程会话中用户是否已手动干预过，防止自动逻辑和手动操作打架。
    private var manualOverrideSessionActive: Bool = false
    /// 当前是否正在执行显示切换（防重入）。
    private var isSwitching: Bool = false

    private var pendingAutoToken: AnyObject?
    private var pendingAutoTransitionDescription: String?
    private var lastErrorMessage: String?
    private var recentLogs: [ActivityLogEntry] = []

    public var onStateChanged: ((CoordinatorState) -> Void)?

    public init(
        backend: DisplayBackend,
        scheduler: DebounceScheduler = MainQueueDebounceScheduler(),
        defaults: UserDefaults = .standard,
        enterDebounceSeconds: TimeInterval = 1.5,
        defaultExitDebounceSeconds: TimeInterval = 4.0
    ) {
        self.backend = backend
        self.scheduler = scheduler
        self.defaults = defaults
        self.enterDebounceSeconds = enterDebounceSeconds

        if defaults.object(forKey: DefaultsKey.autoSwitchEnabled) == nil {
            self.autoSwitchEnabled = true
        } else {
            self.autoSwitchEnabled = defaults.bool(forKey: DefaultsKey.autoSwitchEnabled)
        }

        let storedExit = defaults.double(forKey: DefaultsKey.exitDebounceSeconds)
        self.exitDebounceSeconds = storedExit > 0 ? storedExit : defaultExitDebounceSeconds

        self.topology = backend.currentTopology()
        if self.topology.state == .extendedMulti {
            _ = backend.captureHealthyExtendedLayoutIfAppropriate()
        }
        appendLog("已初始化：\(topologySummary(topology))")
    }

    public var state: CoordinatorState {
        CoordinatorState(
            topology: topology,
            toDeskStatus: toDeskStatus,
            autoSwitchEnabled: autoSwitchEnabled,
            exitDebounceSeconds: exitDebounceSeconds,
            autoSwitchedToSingle: autoSwitchedToSingle,
            manualOverrideSessionActive: manualOverrideSessionActive,
            pendingAutoTransitionDescription: pendingAutoTransitionDescription,
            lastErrorMessage: lastErrorMessage,
            recentLogs: recentLogs
        )
    }

    // MARK: - User Actions

    /// 手动一键切换（扩展双屏 <-> 镜像单屏）。
    @discardableResult
    public func toggleDisplayModeManually() -> DisplaySwitchOutcome {
        refreshTopologyInternal(logIfChanged: false)
        switch topology.state {
        case .singlePhysical:
            lastErrorMessage = "当前仅检测到 1 块显示器，无需切换"
            appendLog("手动切换已跳过：当前仅检测到 1 块显示器")
            notifyStateChanged()
            return .skippedSinglePhysicalDisplay
        case .extendedMulti:
            return switchToSingleManually()
        case .mirroredSingle:
            return switchToDualManually()
        }
    }

    /// 手动切换为单屏模式（镜像合并）。
    @discardableResult
    public func switchToSingleManually() -> DisplaySwitchOutcome {
        cancelPendingAutoTransition()
        guard !isSwitching else { return .alreadyInDesiredState }

        refreshTopologyInternal(logIfChanged: false)
        guard topology.hasMultiplePhysicalDisplays else {
            lastErrorMessage = "当前仅检测到 1 块显示器，无法切换为镜像单屏"
            appendLog("手动切单屏已跳过：仅 1 块显示器")
            notifyStateChanged()
            return .skippedSinglePhysicalDisplay
        }

        isSwitching = true
        defer { isSwitching = false }

        do {
            let outcome = try backend.switchToMirroredSingle()
            lastErrorMessage = nil
            // 用户手动切单屏后，清除自动触发标记，确保远程结束时不会擅自替用户恢复双屏
            autoSwitchedToSingle = false
            if toDeskStatus.isBeingRemotelyControlled {
                manualOverrideSessionActive = true
            }
            topology = backend.currentTopology()
            switch outcome {
            case .switchedToMirroredSingle(let count):
                appendLog("手动切单屏成功：已将 \(count) 块副屏镜像到主屏")
            case .alreadyInDesiredState:
                appendLog("当前已处于镜像单屏模式")
            case .skippedSinglePhysicalDisplay:
                appendLog("仅 1 块显示器，已跳过切单屏")
            case .switchedToExtendedMulti:
                break
            }
            notifyStateChanged()
            return outcome
        } catch {
            lastErrorMessage = error.localizedDescription
            appendLog("手动切单屏失败：\(error.localizedDescription)")
            notifyStateChanged()
            return .alreadyInDesiredState
        }
    }

    /// 手动切换为双屏模式（解除镜像恢复扩展）。
    @discardableResult
    public func switchToDualManually() -> DisplaySwitchOutcome {
        cancelPendingAutoTransition()
        guard !isSwitching else { return .alreadyInDesiredState }

        refreshTopologyInternal(logIfChanged: false)
        guard topology.hasMultiplePhysicalDisplays else {
            lastErrorMessage = "当前仅检测到 1 块显示器，无需恢复双屏"
            appendLog("手动切双屏已跳过：仅 1 块显示器")
            notifyStateChanged()
            return .skippedSinglePhysicalDisplay
        }

        isSwitching = true
        defer { isSwitching = false }

        do {
            let outcome = try backend.switchToExtendedMulti()
            lastErrorMessage = nil
            autoSwitchedToSingle = false
            // 如果在远程过程中用户主动切回双屏，本轮会话不再自动切回单屏
            if toDeskStatus.isBeingRemotelyControlled {
                manualOverrideSessionActive = true
            }
            topology = backend.currentTopology()
            switch outcome {
            case .switchedToExtendedMulti(let count, let usedSaved):
                let suffix = usedSaved ? "（已恢复原布局）" : "（使用系统默认布局）"
                appendLog("手动切双屏成功：已解除 \(count) 块副屏镜像\(suffix)")
            case .alreadyInDesiredState:
                appendLog("当前已处于扩展双屏模式")
            case .skippedSinglePhysicalDisplay:
                appendLog("仅 1 块显示器，已跳过切双屏")
            case .switchedToMirroredSingle:
                break
            }
            notifyStateChanged()
            return outcome
        } catch {
            lastErrorMessage = error.localizedDescription
            appendLog("手动切双屏失败：\(error.localizedDescription)")
            notifyStateChanged()
            return .alreadyInDesiredState
        }
    }

    /// 开关「ToDesk 远程时自动切单屏」。
    public func setAutoSwitchEnabled(_ enabled: Bool) {
        guard autoSwitchEnabled != enabled else { return }
        autoSwitchEnabled = enabled
        defaults.set(enabled, forKey: DefaultsKey.autoSwitchEnabled)
        cancelPendingAutoTransition()

        if !enabled {
            // 关闭自动功能后，清空自动标记，避免后续断开远程时意外触发切屏
            autoSwitchedToSingle = false
            manualOverrideSessionActive = false
            appendLog("已关闭「ToDesk 远程时自动切单屏」")
            notifyStateChanged()
            return
        }

        appendLog("已开启「ToDesk 远程时自动切单屏」")
        // 如果开启时刚好正在被远程控制，按正常自动流程评估（带防抖）
        if toDeskStatus.isBeingRemotelyControlled {
            evaluateAutoSwitchForCurrentToDeskStatus()
        } else {
            notifyStateChanged()
        }
    }

    /// 调整断开远程后的防抖延迟秒数。
    public func setExitDebounceSeconds(_ seconds: TimeInterval) {
        let clamped = max(1.0, min(30.0, seconds))
        exitDebounceSeconds = clamped
        defaults.set(clamped, forKey: DefaultsKey.exitDebounceSeconds)
        appendLog(String(format: "断开防抖延迟已设为 %.0f 秒", clamped))
        notifyStateChanged()
    }

    /// 在扩展多屏模式下，主动重新应用已保存的双屏分辨率与排列（或在无快照时修复异常低分）。
    @discardableResult
    public func restoreSavedLayoutManually() -> Bool {
        refreshTopologyInternal(logIfChanged: false)
        guard topology.state == .extendedMulti else { return false }
        do {
            let applied = try backend.restoreSavedExtendedLayoutNow()
            topology = backend.currentTopology()
            lastErrorMessage = nil
            appendLog(applied ? "已重新应用已保存的双屏分辨率与排列" : "当前双屏分辨率与排列已与快照一致")
            notifyStateChanged()
            return applied
        } catch {
            lastErrorMessage = error.localizedDescription
            appendLog("恢复双屏布局失败：\(error.localizedDescription)")
            notifyStateChanged()
            return false
        }
    }

    /// 清除当前显示器组合保存的布局快照。
    public func resetSavedLayoutForCurrentDisplays() {
        backend.clearSavedLayout(for: topology)
        appendLog("已重置当前显示器组合的扩展布局快照")
        notifyStateChanged()
    }

    public func hasSavedLayoutForCurrentDisplays() -> Bool {
        backend.hasSavedLayout(for: topology)
    }

    // MARK: - External Event Handlers

    /// 当 ToDesk 监控器上报最新状态时调用。
    public func handleToDeskStatusUpdate(_ newStatus: ToDeskStatus) {
        let wasActive = toDeskStatus.isBeingRemotelyControlled
        let isNowActive = newStatus.isBeingRemotelyControlled
        let statusChanged = (toDeskStatus != newStatus)
        toDeskStatus = newStatus

        if statusChanged {
            appendLog("ToDesk 状态更新：\(newStatus.summaryText)")
        }

        // 只要活动状态变化，或者尚未处理待定转换，就根据最新状态评估防抖任务
        if wasActive != isNowActive {
            evaluateAutoSwitchForCurrentToDeskStatus()
        } else if isNowActive && autoSwitchEnabled && pendingAutoToken == nil && !autoSwitchedToSingle && !manualOverrideSessionActive {
            // 处理启动时恰好已经在远程会话中的情况
            evaluateAutoSwitchForCurrentToDeskStatus()
        } else if statusChanged {
            notifyStateChanged()
        }
    }

    /// 当系统显示器发生变化（拔插、休眠唤醒、系统设置手动修改）时调用。
    public func handleDisplayTopologyChanged() {
        refreshTopologyInternal(logIfChanged: true)

        // 若外部变化导致只剩 1 块显示器或已被用户在系统设置中改为扩展双屏，清理自动状态防止残留
        if !topology.hasMultiplePhysicalDisplays {
            cancelPendingAutoTransition()
            autoSwitchedToSingle = false
        } else if topology.state == .extendedMulti && autoSwitchedToSingle {
            // 用户可能在系统设置中手动解除了镜像
            autoSwitchedToSingle = false
            if toDeskStatus.isBeingRemotelyControlled {
                manualOverrideSessionActive = true
                appendLog("检测到系统外部已恢复双屏，本轮远程会话暂停自动切单屏")
            }
        }

        notifyStateChanged()
    }

    /// 主动刷新拓扑状态。
    public func refreshNow() {
        refreshTopologyInternal(logIfChanged: true)
        notifyStateChanged()
    }

    // MARK: - Auto Switch State Machine

    private func evaluateAutoSwitchForCurrentToDeskStatus() {
        cancelPendingAutoTransition()

        guard autoSwitchEnabled else {
            notifyStateChanged()
            return
        }

        if toDeskStatus.isBeingRemotelyControlled {
            // 正在被远程控制 -> 准备进入镜像单屏
            if manualOverrideSessionActive {
                appendLog("本轮远程会话已手动覆盖，跳过自动切单屏")
                notifyStateChanged()
                return
            }

            refreshTopologyInternal(logIfChanged: false)
            guard topology.hasMultiplePhysicalDisplays else {
                appendLog("检测到 ToDesk 远程，但当前仅 1 块显示器，无需切换")
                notifyStateChanged()
                return
            }

            if topology.state == .mirroredSingle {
                // 原本就已经是镜像单屏（例如用户事先手动切过），不接管恢复权
                appendLog("检测到 ToDesk 远程，当前已是单屏模式，保持现状")
                notifyStateChanged()
                return
            }

            pendingAutoTransitionDescription = "即将自动切单屏..."
            notifyStateChanged()

            pendingAutoToken = scheduler.schedule(after: enterDebounceSeconds) { [weak self] in
                self?.performAutoSwitchToSingle()
            }
        } else {
            // 远程会话已结束 -> 防抖后复位覆盖标记，并仅在自动切单屏时恢复双屏
            let needsRestore = autoSwitchedToSingle
            let needsClearOverride = manualOverrideSessionActive

            guard needsRestore || needsClearOverride else {
                notifyStateChanged()
                return
            }

            if needsRestore {
                pendingAutoTransitionDescription = String(format: "%.0f 秒后自动恢复双屏...", exitDebounceSeconds)
                notifyStateChanged()
            } else {
                notifyStateChanged()
            }

            pendingAutoToken = scheduler.schedule(after: exitDebounceSeconds) { [weak self] in
                self?.performAutoExitSession()
            }
        }
    }

    private func performAutoSwitchToSingle() {
        pendingAutoToken = nil
        pendingAutoTransitionDescription = nil

        guard autoSwitchEnabled,
              toDeskStatus.isBeingRemotelyControlled,
              !manualOverrideSessionActive,
              !isSwitching else {
            notifyStateChanged()
            return
        }

        refreshTopologyInternal(logIfChanged: false)
        guard topology.hasMultiplePhysicalDisplays else {
            appendLog("自动切单屏取消：当前仅检测到 1 块显示器")
            notifyStateChanged()
            return
        }
        guard topology.state == .extendedMulti else {
            notifyStateChanged()
            return
        }

        isSwitching = true
        defer { isSwitching = false }

        do {
            let outcome = try backend.switchToMirroredSingle()
            lastErrorMessage = nil
            topology = backend.currentTopology()
            if case .switchedToMirroredSingle(let count) = outcome {
                autoSwitchedToSingle = true
                appendLog("ToDesk 远程触发：已自动将 \(count) 块副屏镜像到主屏")
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            appendLog("自动切单屏失败：\(error.localizedDescription)")
        }

        notifyStateChanged()
    }

    private func performAutoExitSession() {
        pendingAutoToken = nil
        pendingAutoTransitionDescription = nil

        // 若防抖窗口内远程又重连了，直接中止退出逻辑
        guard !toDeskStatus.isBeingRemotelyControlled else {
            notifyStateChanged()
            return
        }

        if manualOverrideSessionActive {
            manualOverrideSessionActive = false
            appendLog("远程会话已结束，手动覆盖状态已复位")
        }

        guard autoSwitchedToSingle else {
            notifyStateChanged()
            return
        }

        autoSwitchedToSingle = false

        guard autoSwitchEnabled, !isSwitching else {
            notifyStateChanged()
            return
        }

        refreshTopologyInternal(logIfChanged: false)
        guard topology.hasMultiplePhysicalDisplays, topology.state == .mirroredSingle else {
            notifyStateChanged()
            return
        }

        isSwitching = true
        defer { isSwitching = false }

        do {
            let outcome = try backend.switchToExtendedMulti()
            lastErrorMessage = nil
            topology = backend.currentTopology()
            if case .switchedToExtendedMulti(let count, let usedSaved) = outcome {
                let suffix = usedSaved ? "（已恢复原布局）" : ""
                appendLog("ToDesk 远程结束：已自动恢复双屏（解除 \(count) 块副屏镜像）\(suffix)")
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            appendLog("自动恢复双屏失败：\(error.localizedDescription)")
        }

        notifyStateChanged()
    }

    private func cancelPendingAutoTransition() {
        if let token = pendingAutoToken {
            scheduler.cancel(token)
            pendingAutoToken = nil
        }
        pendingAutoTransitionDescription = nil
    }

    private func refreshTopologyInternal(logIfChanged: Bool) {
        let updated = backend.currentTopology()
        if updated != topology {
            topology = updated
            if logIfChanged {
                appendLog("显示器拓扑已更新：\(topologySummary(updated))")
            }
        }
        // 在健康扩展多屏状态下持续学习最新分辨率与排列（内部会自动拒绝异常低分模式）
        if updated.state == .extendedMulti {
            _ = backend.captureHealthyExtendedLayoutIfAppropriate()
        }
    }

    private func appendLog(_ message: String) {
        recentLogs.insert(ActivityLogEntry(timestamp: Date(), message: message), at: 0)
        if recentLogs.count > maxLogEntries {
            recentLogs.removeLast(recentLogs.count - maxLogEntries)
        }
    }

    private func notifyStateChanged() {
        onStateChanged?(state)
    }

    private func topologySummary(_ topology: DisplayTopology) -> String {
        switch topology.state {
        case .singlePhysical:
            if let only = topology.mainDisplay {
                return "单显示器（\(only.name)）"
            }
            return "无在线显示器"
        case .extendedMulti:
            return "扩展多屏（\(topology.physicalDisplayCount) 块）"
        case .mirroredSingle:
            return "镜像单屏（\(topology.physicalDisplayCount) 块物理屏）"
        }
    }
}
