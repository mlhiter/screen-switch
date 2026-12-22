import Foundation
import Darwin
import AppKit

/// 单个进程快照（用于测试与分类）。
public struct ProcessSnapshot: Equatable, Sendable {
    public let pid: pid_t
    public let ppid: pid_t
    public let uid: uid_t
    public let executablePath: String
    public let arguments: [String]

    public init(
        pid: pid_t,
        ppid: pid_t,
        uid: uid_t,
        executablePath: String,
        arguments: [String]
    ) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.executablePath = executablePath
        self.arguments = arguments
    }

    public var processName: String {
        URL(fileURLWithPath: executablePath).lastPathComponent
    }
}

/// 进程枚举协议，便于单元测试 Mock。
public protocol ProcessInspector: Sendable {
    func listToDeskProcesses() -> [ProcessSnapshot]
}

/// 纯 Darwin API 实现的进程探测器（零子进程 fork，仅针对 ToDesk 进程解析 argv）。
public struct DarwinProcessInspector: ProcessInspector {
    public init() {}

    public func listToDeskProcesses() -> [ProcessSnapshot] {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }

        let capacity = Int(estimatedCount) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let bufferBytes = Int32(capacity * MemoryLayout<pid_t>.size)
        let actualCount = proc_listallpids(&pids, bufferBytes)
        guard actualCount > 0 else { return [] }

        let count = min(Int(actualCount), capacity)
        var results: [ProcessSnapshot] = []

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }

            guard let path = Self.executablePath(for: pid) else { continue }
            guard path.localizedCaseInsensitiveContains("todesk") else { continue }

            let (ppid, uid) = Self.bsdInfo(for: pid)
            let args = Self.commandLineArguments(for: pid) ?? []

            results.append(
                ProcessSnapshot(
                    pid: pid,
                    ppid: ppid,
                    uid: uid,
                    executablePath: path,
                    arguments: args
                )
            )
        }

        return results
    }

    private static func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096) // PROC_PIDPATHINFO_MAXSIZE
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func bsdInfo(for pid: pid_t) -> (ppid: pid_t, uid: uid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard ret == size else {
            return (0, 0)
        }
        return (pid_t(info.pbi_ppid), info.pbi_uid)
    }

    /// 通过 `CTL_KERN / KERN_PROCARGS2` 原生读取同用户进程完整命令行参数。
    private static func commandLineArguments(for pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return nil
        }

        let argc = buffer.withUnsafeBytes { rawBuffer -> Int32 in
            rawBuffer.load(as: Int32.self)
        }
        guard argc > 0, argc < 4096 else { return [] }

        var index = MemoryLayout<Int32>.size
        // 1. 跳过 exec_path
        while index < size && buffer[index] != 0 {
            index += 1
        }
        // 2. 跳过 exec_path 后面的所有填充 \0
        while index < size && buffer[index] == 0 {
            index += 1
        }

        // 3. 逐个读取 argv[0 ..< argc]
        var args: [String] = []
        args.reserveCapacity(Int(argc))

        for _ in 0..<argc {
            guard index < size else { break }
            let start = index
            while index < size && buffer[index] != 0 {
                index += 1
            }
            if let arg = String(bytes: buffer[start..<index], encoding: .utf8) {
                args.append(arg)
            }
            index += 1
        }

        return args
    }
}

/// 活跃的 ToDesk 受控端远程桌面会话信息。
public struct ToDeskRemoteSession: Equatable, Sendable {
    public let pid: pid_t
    public let ppid: pid_t
    public let localPort: String?
    public let myID: String?
    public let launchID: String?
    public let parentIsSessionProxy: Bool

    public init(
        pid: pid_t,
        ppid: pid_t,
        localPort: String?,
        myID: String?,
        launchID: String?,
        parentIsSessionProxy: Bool
    ) {
        self.pid = pid
        self.ppid = ppid
        self.localPort = localPort
        self.myID = myID
        self.launchID = launchID
        self.parentIsSessionProxy = parentIsSessionProxy
    }
}

/// ToDesk 当前的被远程控制状态。
public enum ToDeskStatus: Equatable, Sendable {
    /// 未检测到任何 ToDesk 进程。
    case notRunning
    /// ToDesk 正在运行（待机、文件传输或正在主控其他设备），当前未被远程桌面控制。
    case idle(daemonCount: Int)
    /// 检测到活跃的受控端远程桌面控制会话（由 ToDesk_Session_Proxy 拉起的视频会话）。
    case remoteControlActive(sessions: [ToDeskRemoteSession])

    public var isBeingRemotelyControlled: Bool {
        if case .remoteControlActive(let sessions) = self {
            return !sessions.isEmpty
        }
        return false
    }

    public var summaryText: String {
        switch self {
        case .notRunning:
            return "未运行"
        case .idle:
            return "待机中（未被远程控制）"
        case .remoteControlActive(let sessions):
            if let first = sessions.first {
                let extra = sessions.count > 1 ? " 等 \(sessions.count) 个会话" : ""
                return "正在被远程控制（PID \(first.pid)\(extra)）"
            }
            return "正在被远程控制"
        }
    }
}

/// ToDesk 受控端远程会话精准分类器。
///
/// 经本机逆向与实测确认的 ToDesk macOS 架构：
/// - `ToDesk_Service`（root daemon）+ `ToDesk_Session_Proxy`（用户会话 XPC 代理）负责承接「被远程控制」请求；
/// - 主控别人由 `ToDesk` 主客户端窗口完成，不会拉起受控端 `ToDesk_Session`；
/// - 被远程控制时，`ToDesk_Session_Proxy` 启动 `ToDesk_Session.app/Contents/MacOS/ToDesk_Session`：
///   - 远程桌面控制：带 `--isVideoSession=true`（且带 `--localPort=...`、`--allowRun=true`、`--myid=...`）
///   - 非桌面全屏控制（应排除，避免误切屏）：`--isCameraSession=true`、`--isScreenWallSession=true`、
///     `--isSharedWindowMode=true`、`--isGameCenterSession=true`、`--isGameCenterUnlockSession=true`
public enum ToDeskSessionClassifier {
    private static let excludedFlags: Set<String> = [
        "--isCameraSession=true",
        "--isScreenWallSession=true",
        "--isSharedWindowMode=true",
        "--isGameCenterSession=true",
        "--isGameCenterUnlockSession=true"
    ]

    public static func classify(
        processes: [ProcessSnapshot],
        currentUID: uid_t? = getuid()
    ) -> ToDeskStatus {
        guard !processes.isEmpty else {
            return .notRunning
        }

        let proxyPIDs: Set<pid_t> = Set(
            processes
                .filter { $0.processName == "ToDesk_Session_Proxy" }
                .map { $0.pid }
        )

        var activeSessions: [ToDeskRemoteSession] = []

        for proc in processes {
            // 精确匹配辅助进程 ToDesk_Session（排除 ToDesk_Session_Proxy / ToDesk_Screenwall_Helper）
            guard proc.processName == "ToDesk_Session" else { continue }

            // 忽略其他登录用户的会话（如果 uid 有效且与当前用户不同）
            if let currentUID = currentUID, proc.uid != 0, proc.uid != currentUID {
                continue
            }

            let normalizedArgs = proc.arguments
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            let argSet = Set(normalizedArgs)

            // 必须明确包含视频桌面会话标记
            guard argSet.contains("--isVideoSession=true") else { continue }

            // 排除摄像头、屏幕墙、单窗口共享、游戏中心等非全屏远程桌面模式
            if !argSet.isDisjoint(with: excludedFlags) {
                continue
            }

            let session = ToDeskRemoteSession(
                pid: proc.pid,
                ppid: proc.ppid,
                localPort: extractFlagValue(prefix: "--localPort=", from: normalizedArgs),
                myID: extractFlagValue(prefix: "--myid=", from: normalizedArgs),
                launchID: extractFlagValue(prefix: "--launchId=", from: normalizedArgs),
                parentIsSessionProxy: proxyPIDs.contains(proc.ppid)
            )
            activeSessions.append(session)
        }

        if !activeSessions.isEmpty {
            activeSessions.sort { $0.pid < $1.pid }
            return .remoteControlActive(sessions: activeSessions)
        }

        return .idle(daemonCount: processes.count)
    }

    private static func extractFlagValue(prefix: String, from args: [String]) -> String? {
        for arg in args where arg.hasPrefix(prefix) {
            let value = String(arg.dropFirst(prefix.count))
            if !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

/// 定时 + 事件驱动的 ToDesk 远程状态监听器。
public final class ToDeskMonitor {
    private let inspector: ProcessInspector
    private let pollInterval: TimeInterval
    private let currentUID: uid_t?
    private let pollQueue = DispatchQueue(label: "com.mlhiter.ScreenSwitch.ToDeskMonitor", qos: .utility)

    private var timer: DispatchSourceTimer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lastStatus: ToDeskStatus?
    private var onStatusChange: ((ToDeskStatus) -> Void)?

    public init(
        inspector: ProcessInspector = DarwinProcessInspector(),
        pollInterval: TimeInterval = 2.0,
        currentUID: uid_t? = getuid()
    ) {
        self.inspector = inspector
        self.pollInterval = pollInterval
        self.currentUID = currentUID
    }

    deinit {
        stop()
    }

    public func probeNow() -> ToDeskStatus {
        let processes = inspector.listToDeskProcesses()
        return ToDeskSessionClassifier.classify(processes: processes, currentUID: currentUID)
    }

    public func start(onStatusChange: @escaping (ToDeskStatus) -> Void) {
        stop()
        self.onStatusChange = onStatusChange

        // 立即探测一次初始状态
        triggerPoll(forceNotify: true)

        // 轻量级周期轮询（2s + 200ms leeway 兼顾响应速度与极低能耗）
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(
            deadline: .now() + pollInterval,
            repeating: pollInterval,
            leeway: .milliseconds(200)
        )
        timer.setEventHandler { [weak self] in
            self?.triggerPoll(forceNotify: false)
        }
        timer.resume()
        self.timer = timer

        // 结合 NSWorkspace 进程启动/退出通知，实现更快感知
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didWakeNotification
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                if name == NSWorkspace.didWakeNotification {
                    self?.triggerPoll(forceNotify: true)
                    return
                }
                if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   let nameStr = app.localizedName,
                   nameStr.localizedCaseInsensitiveContains("todesk") {
                    self?.triggerPoll(forceNotify: false)
                }
            }
            workspaceObservers.append(token)
        }
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            nc.removeObserver(token)
        }
        workspaceObservers.removeAll()
        onStatusChange = nil
        lastStatus = nil
    }

    public func refreshNow() {
        triggerPoll(forceNotify: true)
    }

    private func triggerPoll(forceNotify: Bool) {
        pollQueue.async { [weak self] in
            guard let self = self else { return }
            let status = self.probeNow()
            let changed = self.lastStatus != status
            self.lastStatus = status
            guard changed || forceNotify else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onStatusChange?(status)
            }
        }
    }
}
