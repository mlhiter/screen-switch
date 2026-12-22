import AppKit
import Foundation
import ScreenSwitchCore

private let kAppVersion = "1.0.0"

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var displayBackend: CoreGraphicsDisplayBackend!
    private var coordinator: SwitchCoordinator!
    private var toDeskMonitor: ToDeskMonitor!
    private var loginItemManager: LoginItemManager!
    private var menuController: StatusMenuController!
    private var workspaceObservers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例保护：防止双击 .app 产生多个菜单栏图标
        if enforceSingleInstance() {
            NSApp.terminate(nil)
            return
        }

        let layoutStore = ExtendedLayoutStore()
        displayBackend = CoreGraphicsDisplayBackend(layoutStore: layoutStore)
        coordinator = SwitchCoordinator(backend: displayBackend)
        toDeskMonitor = ToDeskMonitor(pollInterval: 2.0)
        loginItemManager = LoginItemManager()

        menuController = StatusMenuController(
            coordinator: coordinator,
            toDeskMonitor: toDeskMonitor,
            loginItemManager: loginItemManager,
            appVersion: kAppVersion
        )

        // 监听 CoreGraphics 显示器重配置事件（拔插、分辨率变化、外部系统设置修改）
        displayBackend.startObservingReconfigurations { [weak self] in
            self?.coordinator.handleDisplayTopologyChanged()
        }

        // 监听系统休眠唤醒通知，唤醒后刷新显示器拓扑与 ToDesk 状态
        let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self?.coordinator.handleDisplayTopologyChanged()
                self?.toDeskMonitor.refreshNow()
            }
        }
        workspaceObservers.append(wakeObserver)

        // 监听 AppKit 屏幕参数变化作为补充保障
        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.coordinator.handleDisplayTopologyChanged()
        }
        workspaceObservers.append(screenObserver)

        // 启动 ToDesk 远程状态监听
        toDeskMonitor.start { [weak self] status in
            self?.coordinator.handleToDeskStatusUpdate(status)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        toDeskMonitor?.stop()
        displayBackend?.stopObservingReconfigurations()
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            NotificationCenter.default.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    /// 如果已存在相同 Bundle ID 的其它实例正在运行，返回 true。
    private func enforceSingleInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return false
        }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return running.contains { $0.processIdentifier != currentPID }
    }
}

// MARK: - CLI Entry Point

private func runReadOnlyDiagnostics() {
    let backend = CoreGraphicsDisplayBackend()
    let topology = backend.currentTopology()
    let inspector = DarwinProcessInspector()
    let processes = inspector.listToDeskProcesses()
    let toDeskStatus = ToDeskSessionClassifier.classify(processes: processes)
    let loginManager = LoginItemManager()

    let autoEnabled: Bool = {
        if UserDefaults.standard.object(forKey: SwitchCoordinator.DefaultsKey.autoSwitchEnabled) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: SwitchCoordinator.DefaultsKey.autoSwitchEnabled)
    }()
    let storedExit = UserDefaults.standard.double(forKey: SwitchCoordinator.DefaultsKey.exitDebounceSeconds)
    let exitDebounce = storedExit > 0 ? storedExit : 4.0

    let report = DiagnosticFormatter.buildReport(
        topology: topology,
        toDeskStatus: toDeskStatus,
        loginItemState: loginManager.currentState(),
        autoSwitchEnabled: autoEnabled,
        exitDebounceSeconds: exitDebounce,
        recentLogs: [],
        appVersion: kAppVersion
    )
    print(report)
    print("")
    print("检测到的 ToDesk 进程 (\(processes.count)):")
    for p in processes {
        print("  PID=\(p.pid) PPID=\(p.ppid) UID=\(p.uid) \(p.executablePath)")
        if !p.arguments.isEmpty {
            print("    args: \(p.arguments.joined(separator: " "))")
        }
    }
}

let arguments = CommandLine.arguments
if arguments.contains("--version") || arguments.contains("-v") {
    print("ScreenSwitch \(kAppVersion)")
    exit(0)
}
if arguments.contains("--help") || arguments.contains("-h") {
    print("""
    ScreenSwitch v\(kAppVersion) — macOS 双屏 / 单屏快捷与 ToDesk 自动切换工具

    用法:
      ScreenSwitch              启动菜单栏常驻 App
      ScreenSwitch --diagnose   只读输出当前显示器拓扑与 ToDesk 远程状态（不修改屏幕）
      ScreenSwitch --version    显示版本号
    """)
    exit(0)
}
if arguments.contains("--diagnose") {
    runReadOnlyDiagnostics()
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
