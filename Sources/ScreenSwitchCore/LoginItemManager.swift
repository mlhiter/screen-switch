import Foundation
import ServiceManagement
import AppKit

/// 开机自启状态。
public enum LoginItemState: Equatable, Sendable {
    case enabled(mechanism: String)
    case requiresApproval
    case disabled

    public var isEnabledOrPending: Bool {
        switch self {
        case .enabled, .requiresApproval:
            return true
        case .disabled:
            return false
        }
    }
}

/// 开机自启管理器：优先使用 macOS 13+ 原生 `SMAppService.mainApp`，
/// 若处于未打包或受限环境导致 `SMAppService` 失败，自动回退到用户级 `LaunchAgent`。
public final class LoginItemManager {
    private let bundleIdentifier: String
    private let launchAgentDirectory: URL

    public init(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.mlhiter.ScreenSwitch",
        launchAgentDirectory: URL? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        if let dir = launchAgentDirectory {
            self.launchAgentDirectory = dir
        } else {
            self.launchAgentDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        }
    }

    private var launchAgentURL: URL {
        launchAgentDirectory.appendingPathComponent("\(bundleIdentifier).plist")
    }

    private var isRunningFromAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    public func currentState() -> LoginItemState {
        if isRunningFromAppBundle {
            switch SMAppService.mainApp.status {
            case .enabled:
                return .enabled(mechanism: "SMAppService")
            case .requiresApproval:
                return .requiresApproval
            case .notRegistered, .notFound:
                break
            @unknown default:
                break
            }
        }

        if FileManager.default.fileExists(atPath: launchAgentURL.path) {
            return .enabled(mechanism: "LaunchAgent")
        }

        return .disabled
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) throws -> LoginItemState {
        if enabled {
            return try enable()
        } else {
            try disable()
            return .disabled
        }
    }

    public func openSystemLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func enable() throws -> LoginItemState {
        if isRunningFromAppBundle {
            do {
                try SMAppService.mainApp.register()
                // 若此前存在回退的 LaunchAgent，清理掉避免重复拉起
                try? FileManager.default.removeItem(at: launchAgentURL)
                let status = SMAppService.mainApp.status
                if status == .requiresApproval {
                    return .requiresApproval
                }
                return .enabled(mechanism: "SMAppService")
            } catch {
                // SMAppService 对本地 ad-hoc 签名或特定目录可能被拒，自动回退到用户 LaunchAgent
                try installLaunchAgent()
                return .enabled(mechanism: "LaunchAgent")
            }
        }

        try installLaunchAgent()
        return .enabled(mechanism: "LaunchAgent")
    }

    private func disable() throws {
        var unregisterError: Error?

        if isRunningFromAppBundle {
            let status = SMAppService.mainApp.status
            if status == .enabled || status == .requiresApproval {
                do {
                    try SMAppService.mainApp.unregister()
                } catch {
                    unregisterError = error
                }
            }
        }

        if FileManager.default.fileExists(atPath: launchAgentURL.path) {
            try FileManager.default.removeItem(at: launchAgentURL)
        }

        if let error = unregisterError, currentState().isEnabledOrPending {
            throw error
        }
    }

    private func installLaunchAgent() throws {
        guard let executablePath = Bundle.main.executableURL?.path ?? CommandLine.arguments.first else {
            throw NSError(
                domain: "com.mlhiter.ScreenSwitch.LoginItem",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法定位当前可执行文件路径"]
            )
        }

        try FileManager.default.createDirectory(
            at: launchAgentDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )

        let plist: [String: Any] = [
            "Label": bundleIdentifier,
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive"
        ]

        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try data.write(to: launchAgentURL, options: .atomic)
    }
}
