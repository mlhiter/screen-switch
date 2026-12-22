import Foundation
import CoreGraphics
import ColorSync
import AppKit

/// 底层显示切换后端协议，便于在单元测试中 Mock CoreGraphics。
public protocol DisplayBackend: AnyObject {
    func currentTopology() -> DisplayTopology
    func switchToMirroredSingle() throws -> DisplaySwitchOutcome
    func switchToExtendedMulti() throws -> DisplaySwitchOutcome
    /// 当系统处于健康的扩展多屏状态时，自动学习并持久化当前布局快照；若检测到异常低分回退模式则拒绝覆盖旧快照。
    @discardableResult
    func captureHealthyExtendedLayoutIfAppropriate() -> Bool
    /// 在当前已处于扩展多屏模式下，主动重新应用已保存的分辨率与排列（无快照时也会自动修复异常低分模式）。
    @discardableResult
    func restoreSavedExtendedLayoutNow() throws -> Bool
    func clearSavedLayout(for topology: DisplayTopology)
    func hasSavedLayout(for topology: DisplayTopology) -> Bool
    func startObservingReconfigurations(_ handler: @escaping () -> Void)
    func stopObservingReconfigurations()
}

/// 仅使用官方公开 CoreGraphics API 的显示控制实现（方案 A：镜像合并）。
///
/// 关键保护措施：
/// 1. 使用 `.forSession` 而非 `.permanently`，避免污染系统永久扩展布局及 90° 旋转配置，重启后必然还原；
/// 2. 切单屏前完整快照主屏与副屏的 `CGDisplayMode` 与 `bounds.origin` 并持久化，镜像时显式锁定主屏模式；
/// 3. 切双屏时采用「解除镜像 + 主/副屏恢复」与「短延迟模式/坐标补偿校验」两阶段策略，兼容竖屏旋转矩阵恢复时延。
public final class CoreGraphicsDisplayBackend: DisplayBackend {
    private let layoutStore: ExtendedLayoutStore
    private let nameCacheLock = NSLock()
    private var cachedNamesByFingerprint: [String: String] = [:]
    private var cachedNamesByDisplayID: [CGDirectDisplayID: String] = [:]

    private var reconfigurationHandler: (() -> Void)?
    private var isObservingReconfiguration = false
    private var pendingReconfigurationWorkItem: DispatchWorkItem?
    private let callbackQueue = DispatchQueue.main

    /// 用于抑制自身发起的显示切换在短时间内触发的噪声回调。
    private let internalChangeLock = NSLock()
    private var ignoreReconfigurationUntil: Date = .distantPast
    /// 切回双屏的补偿窗口期内禁止自动覆写已保存的快照，防止过渡分辨率覆盖真实快照。
    private var suppressAutoCaptureUntil: Date = .distantPast
    /// 递增代号，用于取消过期的延迟补偿任务（防止连续切换互相覆盖）。
    private var switchGeneration: UInt64 = 0

    public init(layoutStore: ExtendedLayoutStore = ExtendedLayoutStore()) {
        self.layoutStore = layoutStore
    }

    deinit {
        stopObservingReconfigurations()
    }

    // MARK: - Topology Inspection (Read-Only)

    public func currentTopology() -> DisplayTopology {
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return DisplayTopology(displays: [])
        }

        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetOnlineDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return DisplayTopology(displays: [])
        }
        displayIDs = Array(displayIDs.prefix(Int(displayCount)))

        let screenNames = currentNSScreenNames()
        let mainID = CGMainDisplayID()

        var snapshots: [DisplaySnapshot] = []
        snapshots.reserveCapacity(displayIDs.count)

        for id in displayIDs {
            let fingerprint = DisplayFingerprint(
                vendorNumber: CGDisplayVendorNumber(id),
                modelNumber: CGDisplayModelNumber(id),
                serialNumber: CGDisplaySerialNumber(id),
                unitNumber: CGDisplayUnitNumber(id)
            )

            let name = resolveDisplayName(
                displayID: id,
                fingerprint: fingerprint,
                liveScreenNames: screenNames,
                isBuiltin: CGDisplayIsBuiltin(id) != 0
            )

            let mirrorTarget = CGDisplayMirrorsDisplay(id)
            let isInMirrorSet = CGDisplayIsInMirrorSet(id) != 0
            let mirrorMasterID: CGDirectDisplayID? = (mirrorTarget != kCGNullDirectDisplay) ? mirrorTarget : nil

            let cgMode = CGDisplayCopyDisplayMode(id)
            let modeSnapshot = cgMode.map { Self.makeModeSnapshot($0) }

            let snapshot = DisplaySnapshot(
                displayID: id,
                name: name,
                isMain: id == mainID || CGDisplayIsMain(id) != 0,
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isMirrored: isInMirrorSet,
                mirrorMasterID: mirrorMasterID,
                bounds: DisplayRect(CGDisplayBounds(id)),
                rotation: CGDisplayRotation(id),
                mode: modeSnapshot,
                fingerprint: fingerprint
            )
            snapshots.append(snapshot)
        }

        // 主屏排在最前面，副屏按 displayID 升序稳定排序。
        snapshots.sort { lhs, rhs in
            if lhs.isMain != rhs.isMain {
                return lhs.isMain
            }
            return lhs.displayID < rhs.displayID
        }

        let topology = DisplayTopology(displays: snapshots)

        // 若当前处于扩展多屏模式，且还没有保存该组合的快照，顺便缓存名称；
        // 注意：不在只读查询时覆盖用户保存的快照，而是在切单屏前显式捕获最新扩展布局。
        return topology
    }

    // MARK: - Switch to Mirrored Single Screen

    public func switchToMirroredSingle() throws -> DisplaySwitchOutcome {
        let topology = currentTopology()
        guard topology.hasMultiplePhysicalDisplays else {
            return .skippedSinglePhysicalDisplay
        }
        guard let mainDisplay = topology.mainDisplay else {
            throw DisplaySwitchError.noMainDisplay
        }
        if topology.state == .mirroredSingle {
            return .alreadyInDesiredState
        }

        // 1. 仅当当前扩展布局健康（不存在 600x800 / ioID=0 等异常回退模式）时，更新持久化快照，
        // 防止异常分辨率污染之前保存好的健康双屏布局。
        saveExtendedLayoutIfHealthy(topology: topology)

        let savedMainCGMode = CGDisplayCopyDisplayMode(mainDisplay.displayID)
        let secondaries = topology.secondaryDisplays

        // 2. 在单个 CoreGraphics 事务中将所有副屏镜像到主屏，并显式锁定主屏原有模式
        switchGeneration &+= 1
        let generation = switchGeneration
        suppressReconfigurationCallbacks(for: 1.2)

        var configRef: CGDisplayConfigRef?
        let beginStatus = CGBeginDisplayConfiguration(&configRef)
        guard beginStatus == .success, let config = configRef else {
            throw DisplaySwitchError.configurationFailed(stage: "begin-mirror", code: beginStatus.rawValue)
        }

        for secondary in secondaries {
            let status = CGConfigureDisplayMirrorOfDisplay(config, secondary.displayID, mainDisplay.displayID)
            if status != .success {
                CGCancelDisplayConfiguration(config)
                throw DisplaySwitchError.configurationFailed(stage: "mirror-display-\(secondary.displayID)", code: status.rawValue)
            }
        }

        // 显式保留主屏当前模式，避免被竖屏或低分辨率副屏拖偏主屏缩放/比例
        if let mainMode = savedMainCGMode {
            _ = CGConfigureDisplayWithDisplayMode(config, mainDisplay.displayID, mainMode, nil)
        }

        let completeStatus = CGCompleteDisplayConfiguration(config, .forSession)
        guard completeStatus == .success else {
            throw DisplaySwitchError.configurationFailed(stage: "complete-mirror", code: completeStatus.rawValue)
        }

        // 3. 切后校验主屏模式是否被 WindowServer 意外改写，若有偏差则做一次保护性还原
        if let expectedMainMode = mainDisplay.mode {
            let mainID = mainDisplay.displayID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self, self.switchGeneration == generation else { return }
                self.verifyAndRestoreMainModeIfNeeded(displayID: mainID, expected: expectedMainMode)
            }
        }

        return .switchedToMirroredSingle(mirroredCount: secondaries.count)
    }

    // MARK: - Switch to Extended Multi Screen

    public func switchToExtendedMulti() throws -> DisplaySwitchOutcome {
        let topology = currentTopology()
        guard topology.hasMultiplePhysicalDisplays else {
            return .skippedSinglePhysicalDisplay
        }
        guard let mainDisplay = topology.mainDisplay else {
            throw DisplaySwitchError.noMainDisplay
        }

        let mirroredSecondaries = topology.secondaryDisplays.filter { $0.isSlaveMirror || $0.isMirrored }
        if mirroredSecondaries.isEmpty {
            return .alreadyInDesiredState
        }

        let savedLayout = layoutStore.load(
            forSignature: topology.topologySignature,
            looseSignature: topology.looseTopologySignature
        )

        // 阶段 1：干净地解除所有副屏镜像（不在副屏仍处于镜像态时提前读取不完整的副屏 mode 列表），
        // 同时保持/恢复主屏原点与模式。
        switchGeneration &+= 1
        let generation = switchGeneration
        suppressReconfigurationCallbacks(for: 2.0)
        suppressAutoCapture(for: 2.6)

        var configRef: CGDisplayConfigRef?
        let beginStatus = CGBeginDisplayConfiguration(&configRef)
        guard beginStatus == .success, let config = configRef else {
            throw DisplaySwitchError.configurationFailed(stage: "begin-unmirror", code: beginStatus.rawValue)
        }

        for secondary in mirroredSecondaries {
            let status = CGConfigureDisplayMirrorOfDisplay(config, secondary.displayID, kCGNullDirectDisplay)
            if status != .success {
                CGCancelDisplayConfiguration(config)
                throw DisplaySwitchError.configurationFailed(stage: "unmirror-display-\(secondary.displayID)", code: status.rawValue)
            }
        }

        // 若有主屏快照，先确保主屏原点与模式正确
        if let savedMain = savedLayout?.snapshot(for: mainDisplay) {
            _ = CGConfigureDisplayOrigin(config, mainDisplay.displayID, savedMain.bounds.originX, savedMain.bounds.originY)
            if let expectedMainMode = savedMain.mode,
               let matchedMain = Self.findMatchingCGDisplayMode(for: mainDisplay.displayID, matching: expectedMainMode) {
                _ = CGConfigureDisplayWithDisplayMode(config, mainDisplay.displayID, matchedMain, nil)
            }
        }

        // 先恢复副屏排列原点（不在此事务内对仍处于镜像态的副屏强设 mode，交由解除镜像后的补偿阶段精准应用）
        if let savedLayout = savedLayout {
            for secondary in mirroredSecondaries {
                guard let savedSecondary = savedLayout.snapshot(for: secondary) else { continue }
                _ = CGConfigureDisplayOrigin(
                    config,
                    secondary.displayID,
                    savedSecondary.bounds.originX,
                    savedSecondary.bounds.originY
                )
            }
        }

        let completeStatus = CGCompleteDisplayConfiguration(config, .forSession)
        guard completeStatus == .success else {
            throw DisplaySwitchError.configurationFailed(stage: "complete-unmirror", code: completeStatus.rawValue)
        }

        // 阶段 2：多时间点幂等校验与恢复（0.30s / 0.90s / 1.80s）。
        // - 有健康快照时：在 WindowServer 退出镜像并重建副屏完整模式表后，精准恢复原分辨率、HiDPI 与坐标；
        // - 无快照时：若 WindowServer 跨休眠唤醒将副屏异常回落到 ioID=0 (如 600×800)，自动兜底切回系统默认/原生高分模式！
        for delay in [0.30, 0.90, 1.80] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.switchGeneration == generation else { return }
                self.reconcileExtendedLayoutIfNeeded(savedLayout: savedLayout)
            }
        }

        return .switchedToExtendedMulti(
            restoredCount: mirroredSecondaries.count,
            usedSavedLayout: savedLayout != nil
        )
    }

    @discardableResult
    public func captureHealthyExtendedLayoutIfAppropriate() -> Bool {
        internalChangeLock.lock()
        let suppressed = Date() < suppressAutoCaptureUntil
        internalChangeLock.unlock()
        guard !suppressed else { return false }

        let topology = currentTopology()
        return saveExtendedLayoutIfHealthy(topology: topology)
    }

    @discardableResult
    public func restoreSavedExtendedLayoutNow() throws -> Bool {
        let topology = currentTopology()
        guard topology.state == .extendedMulti else { return false }
        let savedLayout = layoutStore.load(
            forSignature: topology.topologySignature,
            looseSignature: topology.looseTopologySignature
        )
        return reconcileExtendedLayoutIfNeeded(savedLayout: savedLayout)
    }

    public func clearSavedLayout(for topology: DisplayTopology) {
        layoutStore.remove(
            forSignature: topology.topologySignature,
            looseSignature: topology.looseTopologySignature
        )
    }

    public func hasSavedLayout(for topology: DisplayTopology) -> Bool {
        layoutStore.load(
            forSignature: topology.topologySignature,
            looseSignature: topology.looseTopologySignature
        ) != nil
    }

    // MARK: - Reconfiguration Observation

    public func startObservingReconfigurations(_ handler: @escaping () -> Void) {
        reconfigurationHandler = handler
        guard !isObservingReconfiguration else { return }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let status = CGDisplayRegisterReconfigurationCallback(Self.reconfigurationCallback, userInfo)
        if status == .success {
            isObservingReconfiguration = true
        }
    }

    public func stopObservingReconfigurations() {
        pendingReconfigurationWorkItem?.cancel()
        pendingReconfigurationWorkItem = nil
        if isObservingReconfiguration {
            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            CGDisplayRemoveReconfigurationCallback(Self.reconfigurationCallback, userInfo)
            isObservingReconfiguration = false
        }
        reconfigurationHandler = nil
    }

    private static let reconfigurationCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        // 仅在配置完成阶段响应，忽略 beginConfigurationFlag 阶段。
        if flags.contains(.beginConfigurationFlag) {
            return
        }
        guard let userInfo = userInfo else { return }
        let backend = Unmanaged<CoreGraphicsDisplayBackend>.fromOpaque(userInfo).takeUnretainedValue()
        backend.handleReconfigurationNotification()
    }

    private func handleReconfigurationNotification() {
        internalChangeLock.lock()
        let shouldIgnore = Date() < ignoreReconfigurationUntil
        internalChangeLock.unlock()

        callbackQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingReconfigurationWorkItem?.cancel()
            // 即使在内部切换窗口期内，也做一次稍后刷新以保证 UI 显示准确状态，只是合并短时间内的连续事件。
            let delay: TimeInterval = shouldIgnore ? 0.6 : 0.25
            let work = DispatchWorkItem { [weak self] in
                self?.reconfigurationHandler?()
            }
            self.pendingReconfigurationWorkItem = work
            self.callbackQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func suppressReconfigurationCallbacks(for duration: TimeInterval) {
        internalChangeLock.lock()
        ignoreReconfigurationUntil = Date().addingTimeInterval(duration)
        internalChangeLock.unlock()
    }

    private func suppressAutoCapture(for duration: TimeInterval) {
        internalChangeLock.lock()
        suppressAutoCaptureUntil = Date().addingTimeInterval(duration)
        internalChangeLock.unlock()
    }

    // MARK: - Post-Switch Verification & Compensation

    private func verifyAndRestoreMainModeIfNeeded(displayID: CGDirectDisplayID, expected: DisplayModeSnapshot) {
        guard let currentCGMode = CGDisplayCopyDisplayMode(displayID) else { return }
        let currentSnapshot = Self.makeModeSnapshot(currentCGMode)
        if currentSnapshot.matchesEquivalent(expected) {
            return
        }
        guard let targetMode = Self.findMatchingCGDisplayMode(for: displayID, matching: expected) else {
            return
        }

        suppressReconfigurationCallbacks(for: 0.8)
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else { return }
        _ = CGConfigureDisplayWithDisplayMode(config, displayID, targetMode, nil)
        _ = CGCompleteDisplayConfiguration(config, .forSession)
    }

    @discardableResult
    private func reconcileExtendedLayoutIfNeeded(savedLayout: ExtendedLayoutSnapshot?) -> Bool {
        let current = currentTopology()
        guard current.state == .extendedMulti else { return false }

        var pendingOriginUpdates: [(CGDirectDisplayID, Int32, Int32)] = []
        var pendingModeUpdates: [(CGDirectDisplayID, CGDisplayMode)] = []

        for display in current.displays {
            if let expected = savedLayout?.snapshot(for: display) {
                let originDiffX = abs(display.bounds.originX - expected.bounds.originX)
                let originDiffY = abs(display.bounds.originY - expected.bounds.originY)
                if originDiffX > 2 || originDiffY > 2 {
                    pendingOriginUpdates.append((display.displayID, expected.bounds.originX, expected.bounds.originY))
                }

                if let expectedMode = expected.mode {
                    let modeMatches = display.mode?.matchesEquivalent(expectedMode) ?? false
                    if !modeMatches,
                       let targetMode = Self.findMatchingCGDisplayMode(for: display.displayID, matching: expectedMode) {
                        pendingModeUpdates.append((display.displayID, targetMode))
                    }
                }
            } else if let currentMode = display.mode {
                // 无快照兜底：如果 WindowServer 将副屏异常回落到了 ioID=0 (600×800) 等低分安全模式，
                // 自动切回系统默认/原生高分模式，避免副屏分辨率崩坏。
                let maxShortEdge = Self.maxSupportedDesktopShortEdge(for: display.displayID)
                if currentMode.isSuspiciousFallbackMode(maxSupportedShortEdge: maxShortEdge),
                   let fallbackMode = Self.findBestDefaultDesktopMode(for: display.displayID) {
                    pendingModeUpdates.append((display.displayID, fallbackMode))
                }
            }
        }

        guard !pendingOriginUpdates.isEmpty || !pendingModeUpdates.isEmpty else { return false }

        suppressReconfigurationCallbacks(for: 0.9)
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else { return false }

        for (id, mode) in pendingModeUpdates {
            _ = CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
        }
        for (id, x, y) in pendingOriginUpdates {
            _ = CGConfigureDisplayOrigin(config, id, x, y)
        }
        let status = CGCompleteDisplayConfiguration(config, .forSession)
        return status == .success
    }

    @discardableResult
    private func saveExtendedLayoutIfHealthy(topology: DisplayTopology) -> Bool {
        guard topology.state == .extendedMulti, let mainDisplay = topology.mainDisplay else {
            return false
        }
        // 健康度校验：只要存在任何一块处于异常低分回退状态（如 ioID=0 / 600×800）的显示器，就拒绝覆盖保存快照。
        for display in topology.displays {
            guard let mode = display.mode else { return false }
            let maxShortEdge = Self.maxSupportedDesktopShortEdge(for: display.displayID)
            if mode.isSuspiciousFallbackMode(maxSupportedShortEdge: maxShortEdge) {
                return false
            }
        }

        let snapshot = ExtendedLayoutSnapshot(
            topologySignature: topology.topologySignature,
            savedAt: Date(),
            mainDisplayFingerprint: mainDisplay.fingerprint,
            displays: topology.displays
        )
        layoutStore.save(snapshot)
        return true
    }

    private static func maxSupportedDesktopShortEdge(for displayID: CGDirectDisplayID) -> Int {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else {
            return 0
        }
        var maxShort = 0
        for m in modes where m.isUsableForDesktopGUI() {
            let shortEdge = min(m.width, m.height)
            if shortEdge > maxShort {
                maxShort = shortEdge
            }
        }
        return maxShort
    }

    /// 无快照时的安全兜底模式选择：优先选系统标记为 Default/Native 的最高刷新率 HiDPI 桌面模式。
    private static func findBestDefaultDesktopMode(for displayID: CGDirectDisplayID) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else {
            return nil
        }
        let usable = modes.filter { $0.isUsableForDesktopGUI() }
        guard !usable.isEmpty else { return nil }

        let kDefaultFlag: UInt32 = 0x00000004 // kDisplayModeDefaultFlag
        let kNativeFlag: UInt32 = 0x02000000  // kDisplayModeNativeFlag

        // 1. 系统默认模式（DefaultFlag，如 1080×1920 HiDPI @ 60Hz）
        let defaults = usable.filter { ($0.ioFlags & kDefaultFlag) != 0 }
        if let bestDefault = defaults.max(by: { lhs, rhs in
            if lhs.refreshRate != rhs.refreshRate { return lhs.refreshRate < rhs.refreshRate }
            return (lhs.pixelWidth * lhs.pixelHeight) < (rhs.pixelWidth * rhs.pixelHeight)
        }) {
            return bestDefault
        }

        // 2. 原生 HiDPI 模式（NativeFlag + HiDPI）
        let nativeHiDPI = usable.filter { ($0.ioFlags & kNativeFlag) != 0 && ($0.pixelWidth > $0.width || $0.pixelHeight > $0.height) }
        if let bestNative = nativeHiDPI.max(by: { lhs, rhs in
            if lhs.refreshRate != rhs.refreshRate { return lhs.refreshRate < rhs.refreshRate }
            return (lhs.width * lhs.height) < (rhs.width * rhs.height)
        }) {
            return bestNative
        }

        // 3. 回退到最高像素的 HiDPI 桌面模式
        return usable.max(by: { lhs, rhs in
            let lHiDPI = (lhs.pixelWidth > lhs.width || lhs.pixelHeight > lhs.height) ? 1 : 0
            let rHiDPI = (rhs.pixelWidth > rhs.width || rhs.pixelHeight > rhs.height) ? 1 : 0
            if lHiDPI != rHiDPI { return lHiDPI < rHiDPI }
            if lhs.refreshRate != rhs.refreshRate { return lhs.refreshRate < rhs.refreshRate }
            return (lhs.width * lhs.height) < (rhs.width * rhs.height)
        })
    }

    // MARK: - Helpers

    private func currentNSScreenNames() -> [CGDirectDisplayID: String] {
        var result: [CGDirectDisplayID: String] = [:]
        // NSScreen.screens 应在主线程读取；若在后台线程调用则仅使用缓存。
        let readScreens: () -> Void = {
            for screen in NSScreen.screens {
                if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    result[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
                }
            }
        }
        if Thread.isMainThread {
            readScreens()
        } else {
            DispatchQueue.main.sync(execute: readScreens)
        }
        return result
    }

    private func resolveDisplayName(
        displayID: CGDirectDisplayID,
        fingerprint: DisplayFingerprint,
        liveScreenNames: [CGDirectDisplayID: String],
        isBuiltin: Bool
    ) -> String {
        nameCacheLock.lock()
        defer { nameCacheLock.unlock() }

        if let live = liveScreenNames[displayID], !live.isEmpty {
            cachedNamesByFingerprint[fingerprint.stableKey] = live
            cachedNamesByDisplayID[displayID] = live
            return live
        }

        if let colorSyncName = Self.colorSyncDisplayName(for: displayID), !colorSyncName.isEmpty {
            cachedNamesByFingerprint[fingerprint.stableKey] = colorSyncName
            cachedNamesByDisplayID[displayID] = colorSyncName
            return colorSyncName
        }

        if let cached = cachedNamesByFingerprint[fingerprint.stableKey] {
            return cached
        }
        if let cached = cachedNamesByDisplayID[displayID] {
            return cached
        }

        // 尝试从已持久化的布局快照中恢复名称（App 在镜像状态下启动时尤其有用）
        for snapshot in layoutStore.allSnapshots() {
            if let matched = snapshot.displays.first(where: { $0.fingerprint.stableKey == fingerprint.stableKey }) {
                cachedNamesByFingerprint[fingerprint.stableKey] = matched.name
                return matched.name
            }
        }

        if isBuiltin {
            return "内置显示器"
        }
        return "外接显示器 #\(displayID)"
    }

    /// 使用官方公开 ColorSync API 读取显示器型号名称（即使在副屏被镜像、不在 NSScreen.screens 中时也有效）。
    private static func colorSyncDisplayName(for displayID: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
              let info = ColorSyncDeviceCopyDeviceInfo(
                kColorSyncDisplayDeviceClass.takeUnretainedValue(),
                uuid
              )?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        if let desc = info["DeviceDescription"] as? String, !desc.isEmpty {
            return desc
        }
        if let descs = info["DeviceDescriptions"] as? [String: String] {
            if let preferred = descs["en_US"] ?? descs["zh_CN"] ?? descs.values.first, !preferred.isEmpty {
                return preferred
            }
        }
        return nil
    }

    private static func makeModeSnapshot(_ mode: CGDisplayMode) -> DisplayModeSnapshot {
        DisplayModeSnapshot(
            width: mode.width,
            height: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            refreshRate: mode.refreshRate,
            ioDisplayModeID: mode.ioDisplayModeID,
            ioFlags: mode.ioFlags
        )
    }

    private static func findMatchingCGDisplayMode(
        for displayID: CGDirectDisplayID,
        matching expected: DisplayModeSnapshot
    ) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              !modes.isEmpty else {
            return nil
        }

        // 优先精确匹配 ioDisplayModeID + 尺寸
        if let exactByID = modes.first(where: {
            $0.ioDisplayModeID == expected.ioDisplayModeID &&
            $0.width == expected.width &&
            $0.height == expected.height &&
            $0.pixelWidth == expected.pixelWidth &&
            $0.pixelHeight == expected.pixelHeight
        }) {
            return exactByID
        }

        // 其次匹配逻辑分辨率 + 物理像素 + 刷新率
        if let exactByMetrics = modes.first(where: {
            $0.width == expected.width &&
            $0.height == expected.height &&
            $0.pixelWidth == expected.pixelWidth &&
            $0.pixelHeight == expected.pixelHeight &&
            abs($0.refreshRate - expected.refreshRate) < 0.6
        }) {
            return exactByMetrics
        }

        // 再次回退到相同逻辑分辨率与像素尺寸（兼容刷新率细微漂移）
        return modes.first(where: {
            $0.width == expected.width &&
            $0.height == expected.height &&
            $0.pixelWidth == expected.pixelWidth &&
            $0.pixelHeight == expected.pixelHeight
        })
    }
}
