import Foundation
import CoreGraphics

/// 用于跨镜像切换与重启稳定识别一块物理显示器的指纹。
public struct DisplayFingerprint: Codable, Hashable, Sendable {
    public let vendorNumber: UInt32
    public let modelNumber: UInt32
    public let serialNumber: UInt32
    public let unitNumber: UInt32

    public init(
        vendorNumber: UInt32,
        modelNumber: UInt32,
        serialNumber: UInt32,
        unitNumber: UInt32
    ) {
        self.vendorNumber = vendorNumber
        self.modelNumber = modelNumber
        self.serialNumber = serialNumber
        self.unitNumber = unitNumber
    }

    /// 当 serialNumber 非 0 时，vendor + model + serial 即可唯一识别；
    /// 否则回退到包含 unitNumber 的稳定签名。
    public var stableKey: String {
        if serialNumber != 0 {
            return String(format: "%04x:%04x:%u", vendorNumber, modelNumber, serialNumber)
        }
        return String(format: "%04x:%04x:u%u", vendorNumber, modelNumber, unitNumber)
    }

    /// 不依赖 unitNumber 的硬件指纹（防止休眠唤醒或扩展坞重枚举导致无序列号显示器 unitNumber 变化后丢失快照）。
    public var hardwareKey: String {
        if serialNumber != 0 {
            return String(format: "%04x:%04x:%u", vendorNumber, modelNumber, serialNumber)
        }
        return String(format: "%04x:%04x", vendorNumber, modelNumber)
    }
}

/// 可序列化的显示模式快照（分辨率、物理像素、刷新率与 IO 模式 ID）。
public struct DisplayModeSnapshot: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let ioDisplayModeID: Int32
    public let ioFlags: UInt32

    public init(
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        ioDisplayModeID: Int32,
        ioFlags: UInt32 = 0
    ) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.ioDisplayModeID = ioDisplayModeID
        self.ioFlags = ioFlags
    }

    public var isHiDPI: Bool {
        pixelWidth > width || pixelHeight > height
    }

    public var humanSummary: String {
        let hz = refreshRate > 0 ? String(format: " @ %.0fHz", refreshRate) : ""
        return "\(width)×\(height)\(hz)"
    }

    /// 判断两个显示模式是否在逻辑分辨率、物理像素与刷新率上等效。
    public func matchesEquivalent(_ other: DisplayModeSnapshot) -> Bool {
        width == other.width &&
        height == other.height &&
        pixelWidth == other.pixelWidth &&
        pixelHeight == other.pixelHeight &&
        abs(refreshRate - other.refreshRate) < 0.6
    }

    /// 判断当前模式是否像是 macOS 解除镜像/休眠唤醒后异常回退的安全低分模式（例如 ioID=0 的 600×800）。
    ///
    /// 只有在已知该显示器支持更高桌面分辨率（`maxSupportedShortEdge >= 1000`）时，
    /// 才把 `ioDisplayModeID == 0` 且短边 `<= 800`，或短边 `<= 720` 的模式视为异常低分。
    public func isSuspiciousFallbackMode(maxSupportedShortEdge: Int) -> Bool {
        guard maxSupportedShortEdge >= 1000 else {
            return false
        }
        let shortEdge = min(width, height)
        if ioDisplayModeID == 0 && shortEdge <= 800 {
            return true
        }
        return shortEdge <= 720
    }
}

/// 可序列化的矩形结构（避免依赖特定平台 Codable 差异）。
public struct DisplayRect: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ cgRect: CGRect) {
        self.x = Double(cgRect.origin.x)
        self.y = Double(cgRect.origin.y)
        self.width = Double(cgRect.size.width)
        self.height = Double(cgRect.size.height)
    }

    public var originX: Int32 { Int32(x.rounded()) }
    public var originY: Int32 { Int32(y.rounded()) }
}

/// 单块显示器的当前状态快照。
public struct DisplaySnapshot: Codable, Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let name: String
    public let isMain: Bool
    public let isBuiltin: Bool
    public let isMirrored: Bool
    public let mirrorMasterID: CGDirectDisplayID?
    public let bounds: DisplayRect
    public let rotation: Double
    public let mode: DisplayModeSnapshot?
    public let fingerprint: DisplayFingerprint

    public init(
        displayID: CGDirectDisplayID,
        name: String,
        isMain: Bool,
        isBuiltin: Bool,
        isMirrored: Bool,
        mirrorMasterID: CGDirectDisplayID?,
        bounds: DisplayRect,
        rotation: Double,
        mode: DisplayModeSnapshot?,
        fingerprint: DisplayFingerprint
    ) {
        self.displayID = displayID
        self.name = name
        self.isMain = isMain
        self.isBuiltin = isBuiltin
        self.isMirrored = isMirrored
        self.mirrorMasterID = mirrorMasterID
        self.bounds = bounds
        self.rotation = rotation
        self.mode = mode
        self.fingerprint = fingerprint
    }

    public var isSlaveMirror: Bool {
        mirrorMasterID != nil && mirrorMasterID != kCGNullDirectDisplay && mirrorMasterID != displayID
    }

    public var rotationDegrees: Int {
        Int(rotation.rounded()) % 360
    }
}

/// 当前系统的显示器拓扑模式。
public enum DisplayModeState: String, Equatable, Sendable {
    /// 仅检测到 0 或 1 块在线物理显示器。
    case singlePhysical
    /// 多块显示器处于扩展模式（无副屏镜像到主屏）。
    case extendedMulti
    /// 多块显示器已镜像合并为逻辑单屏。
    case mirroredSingle
}

/// 完整的系统显示器拓扑。
public struct DisplayTopology: Equatable, Sendable {
    public let displays: [DisplaySnapshot]

    public init(displays: [DisplaySnapshot]) {
        self.displays = displays
    }

    public var mainDisplay: DisplaySnapshot? {
        displays.first(where: { $0.isMain }) ?? displays.first
    }

    public var secondaryDisplays: [DisplaySnapshot] {
        guard let mainID = mainDisplay?.displayID else { return [] }
        return displays.filter { $0.displayID != mainID }
    }

    public var physicalDisplayCount: Int {
        displays.count
    }

    public var hasMultiplePhysicalDisplays: Bool {
        displays.count >= 2
    }

    public var state: DisplayModeState {
        guard displays.count >= 2 else {
            return .singlePhysical
        }
        let secondaries = secondaryDisplays
        if !secondaries.isEmpty && secondaries.allSatisfy({ $0.isSlaveMirror || $0.isMirrored }) {
            return .mirroredSingle
        }
        return .extendedMulti
    }

    /// 供持久化布局快照索引的显示器集合签名（按各块显示器指纹排序）。
    public var topologySignature: String {
        displays
            .map { $0.fingerprint.stableKey }
            .sorted()
            .joined(separator: "|")
    }

    /// 忽略 unitNumber 漂移的宽松拓扑签名（用于在无 serial 显示器唤醒后 unitNumber 变动时仍能找回快照）。
    public var looseTopologySignature: String {
        displays
            .map { $0.fingerprint.hardwareKey }
            .sorted()
            .joined(separator: "|")
    }
}

/// 扩展多屏模式下的布局快照，用于解除镜像时精准恢复位置、模式与名称。
public struct ExtendedLayoutSnapshot: Codable, Equatable, Sendable {
    public let topologySignature: String
    public let savedAt: Date
    public let mainDisplayFingerprint: DisplayFingerprint
    public let displays: [DisplaySnapshot]

    public init(
        topologySignature: String,
        savedAt: Date = Date(),
        mainDisplayFingerprint: DisplayFingerprint,
        displays: [DisplaySnapshot]
    ) {
        self.topologySignature = topologySignature
        self.savedAt = savedAt
        self.mainDisplayFingerprint = mainDisplayFingerprint
        self.displays = displays
    }

    public var looseTopologySignature: String {
        displays
            .map { $0.fingerprint.hardwareKey }
            .sorted()
            .joined(separator: "|")
    }

    public func snapshot(for display: DisplaySnapshot) -> DisplaySnapshot? {
        if let byExact = displays.first(where: { $0.fingerprint.stableKey == display.fingerprint.stableKey }) {
            return byExact
        }
        let hardwareMatches = displays.filter { $0.fingerprint.hardwareKey == display.fingerprint.hardwareKey }
        if hardwareMatches.count == 1 {
            return hardwareMatches[0]
        }
        if let bySameRole = hardwareMatches.first(where: { $0.isMain == display.isMain }) {
            return bySameRole
        }
        return displays.first(where: { $0.displayID == display.displayID })
    }
}

/// 显示切换执行结果。
public enum DisplaySwitchOutcome: Equatable, Sendable {
    case switchedToMirroredSingle(mirroredCount: Int)
    case switchedToExtendedMulti(restoredCount: Int, usedSavedLayout: Bool)
    case alreadyInDesiredState
    case skippedSinglePhysicalDisplay
}

/// 显示切换相关错误。
public enum DisplaySwitchError: Error, LocalizedError, Equatable, Sendable {
    case noMainDisplay
    case configurationFailed(stage: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case .noMainDisplay:
            return "未检测到主显示器"
        case .configurationFailed(let stage, let code):
            return "显示器配置失败（\(stage)，错误码 \(code)）"
        }
    }
}

/// 持久化存储扩展布局快照的仓库。
public final class ExtendedLayoutStore {
    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()
    private var cache: [String: ExtendedLayoutSnapshot] = [:]

    public init(
        defaults: UserDefaults = .standard,
        storageKey: String = "com.mlhiter.ScreenSwitch.extendedLayoutSnapshots.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.cache = Self.loadFromDefaults(defaults, key: storageKey)
    }

    public func save(_ snapshot: ExtendedLayoutSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        cache[snapshot.topologySignature] = snapshot
        persistLocked()
    }

    public func load(forSignature signature: String, looseSignature: String? = nil) -> ExtendedLayoutSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        if let exact = cache[signature] {
            return exact
        }
        if let loose = looseSignature, !loose.isEmpty {
            return cache.values
                .filter { $0.looseTopologySignature == loose }
                .sorted { $0.savedAt > $1.savedAt }
                .first
        }
        return nil
    }

    public func remove(forSignature signature: String, looseSignature: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        cache.removeValue(forKey: signature)
        if let loose = looseSignature, !loose.isEmpty {
            let keysToRemove = cache.compactMap { key, value in
                value.looseTopologySignature == loose ? key : nil
            }
            for key in keysToRemove {
                cache.removeValue(forKey: key)
            }
        }
        persistLocked()
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        cache.removeAll()
        defaults.removeObject(forKey: storageKey)
    }

    public func allSnapshots() -> [ExtendedLayoutSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return Array(cache.values)
    }

    private func persistLocked() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(cache) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private static func loadFromDefaults(_ defaults: UserDefaults, key: String) -> [String: ExtendedLayoutSnapshot] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        let decoder = JSONDecoder()
        return (try? decoder.decode([String: ExtendedLayoutSnapshot].self, from: data)) ?? [:]
    }
}
