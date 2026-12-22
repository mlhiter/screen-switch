import XCTest
@testable import ScreenSwitchCore

final class SwitchCoordinatorTests: XCTestCase {
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!
    private var backend: MockDisplayBackend!
    private var scheduler: FakeDebounceScheduler!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "com.mlhiter.ScreenSwitch.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        backend = MockDisplayBackend(topology: Self.makeDualExtendedTopology())
        scheduler = FakeDebounceScheduler()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        super.tearDown()
    }

    private func makeCoordinator() -> SwitchCoordinator {
        SwitchCoordinator(
            backend: backend,
            scheduler: scheduler,
            defaults: defaults,
            enterDebounceSeconds: 1.5,
            defaultExitDebounceSeconds: 4.0
        )
    }

    private func activeSessionStatus(pid: pid_t = 83432) -> ToDeskStatus {
        .remoteControlActive(sessions: [
            ToDeskRemoteSession(
                pid: pid,
                ppid: 2007,
                localPort: "35600",
                myID: "220580888",
                launchID: "1",
                parentIsSessionProxy: true
            )
        ])
    }

    // MARK: - Core Auto Switch & Debounce

    func testAutoSwitchToSingleAndRestoreDualWithDebounce() {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.state.topology.state, .extendedMulti)

        // 1. 检测到被远程控制 -> 进入防抖（尚未切换）
        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        XCTAssertEqual(backend.switchToSingleCalls, 0)
        XCTAssertNotNil(coordinator.state.pendingAutoTransitionDescription)

        // 2. 推进 1.5 秒 -> 自动切单屏
        scheduler.advance(by: 1.5)
        XCTAssertEqual(backend.switchToSingleCalls, 1)
        XCTAssertEqual(coordinator.state.topology.state, .mirroredSingle)
        XCTAssertTrue(coordinator.state.autoSwitchedToSingle)

        // 3. 远程断开 -> 进入 4 秒退出防抖（尚未恢复）
        coordinator.handleToDeskStatusUpdate(.idle(daemonCount: 3))
        XCTAssertEqual(backend.switchToDualCalls, 0)

        // 4. 推进 4.0 秒 -> 自动恢复双屏
        scheduler.advance(by: 4.0)
        XCTAssertEqual(backend.switchToDualCalls, 1)
        XCTAssertEqual(coordinator.state.topology.state, .extendedMulti)
        XCTAssertFalse(coordinator.state.autoSwitchedToSingle)
    }

    func testReconnectDuringExitDebouncePreventsScreenFlicker() {
        let coordinator = makeCoordinator()

        // 自动切单屏
        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 1.5)
        XCTAssertEqual(coordinator.state.topology.state, .mirroredSingle)
        XCTAssertTrue(coordinator.state.autoSwitchedToSingle)

        // 闪断 2 秒（小于 4 秒退出防抖）
        coordinator.handleToDeskStatusUpdate(.idle(daemonCount: 3))
        scheduler.advance(by: 2.0)
        XCTAssertEqual(backend.switchToDualCalls, 0)

        // 2 秒后重新连上 -> 取消恢复双屏，继续保持单屏
        coordinator.handleToDeskStatusUpdate(activeSessionStatus(pid: 83499))
        scheduler.advance(by: 5.0)
        XCTAssertEqual(backend.switchToDualCalls, 0)
        XCTAssertEqual(coordinator.state.topology.state, .mirroredSingle)
        XCTAssertTrue(coordinator.state.autoSwitchedToSingle)

        // 真正彻底断开 4 秒后 -> 正常恢复双屏
        coordinator.handleToDeskStatusUpdate(.idle(daemonCount: 3))
        scheduler.advance(by: 4.0)
        XCTAssertEqual(backend.switchToDualCalls, 1)
        XCTAssertEqual(coordinator.state.topology.state, .extendedMulti)
    }

    // MARK: - Manual Override & Anti-Fighting

    func testManualRestoreDuringRemoteSessionOverridesAutoUntilSessionEnds() {
        let coordinator = makeCoordinator()

        // 1. 自动切单屏
        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 1.5)
        XCTAssertEqual(coordinator.state.topology.state, .mirroredSingle)

        // 2. 远程期间用户主动切回双屏 -> 标记手动覆盖
        coordinator.switchToDualManually()
        XCTAssertEqual(coordinator.state.topology.state, .extendedMulti)
        XCTAssertFalse(coordinator.state.autoSwitchedToSingle)
        XCTAssertTrue(coordinator.state.manualOverrideSessionActive)

        // 3. 同一轮远程持续上报状态 -> 不再强行切单屏
        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 5.0)
        XCTAssertEqual(backend.switchToSingleCalls, 1)
        XCTAssertEqual(coordinator.state.topology.state, .extendedMulti)

        // 4. 本轮远程彻底结束并超过防抖时间 -> 手动覆盖复位
        coordinator.handleToDeskStatusUpdate(.idle(daemonCount: 3))
        scheduler.advance(by: 4.0)
        XCTAssertFalse(coordinator.state.manualOverrideSessionActive)

        // 5. 新一轮远程连接进来 -> 恢复正常自动切单屏
        coordinator.handleToDeskStatusUpdate(activeSessionStatus(pid: 91000))
        scheduler.advance(by: 1.5)
        XCTAssertEqual(backend.switchToSingleCalls, 2)
        XCTAssertEqual(coordinator.state.topology.state, .mirroredSingle)
    }

    func testPreExistingManualSingleScreenIsNotAutoRestoredWhenRemoteEnds() {
        let coordinator = makeCoordinator()

        // 1. 用户在未远程前就手动切了单屏
        coordinator.switchToSingleManually()
        XCTAssertEqual(coordinator.state.topology.state, .mirroredSingle)
        XCTAssertFalse(coordinator.state.autoSwitchedToSingle)

        // 2. ToDesk 远程进入并随后结束
        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 2.0)
        XCTAssertFalse(coordinator.state.autoSwitchedToSingle)

        coordinator.handleToDeskStatusUpdate(.idle(daemonCount: 3))
        scheduler.advance(by: 5.0)

        // 3. 因为单屏并非自动触发，远程结束后不应擅自改回双屏
        XCTAssertEqual(backend.switchToDualCalls, 0)
        XCTAssertEqual(coordinator.state.topology.state, .mirroredSingle)
    }

    func testDisablingAutoSwitchStopsAutomaticTransitions() {
        let coordinator = makeCoordinator()
        coordinator.setAutoSwitchEnabled(false)

        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 5.0)

        XCTAssertEqual(backend.switchToSingleCalls, 0)
        XCTAssertEqual(coordinator.state.topology.state, .extendedMulti)
    }

    // MARK: - Single Display Graceful Degradation

    func testSinglePhysicalDisplayDegradesGracefully() {
        backend.topology = Self.makeSinglePhysicalTopology()
        let coordinator = makeCoordinator()

        let manualResult = coordinator.toggleDisplayModeManually()
        XCTAssertEqual(manualResult, .skippedSinglePhysicalDisplay)
        XCTAssertEqual(backend.switchToSingleCalls, 0)
        XCTAssertEqual(backend.switchToDualCalls, 0)

        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 3.0)
        XCTAssertEqual(backend.switchToSingleCalls, 0)
        XCTAssertFalse(coordinator.state.autoSwitchedToSingle)
    }

    func testExternalUnmirrorDuringRemoteSetsManualOverride() {
        let coordinator = makeCoordinator()

        // 自动切单屏
        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 1.5)
        XCTAssertTrue(coordinator.state.autoSwitchedToSingle)

        // 模拟用户在 macOS 系统设置里外部解除了镜像
        backend.topology = Self.makeDualExtendedTopology()
        coordinator.handleDisplayTopologyChanged()

        XCTAssertFalse(coordinator.state.autoSwitchedToSingle)
        XCTAssertTrue(coordinator.state.manualOverrideSessionActive)

        // 后续远程继续存活时不再打架
        coordinator.handleToDeskStatusUpdate(activeSessionStatus())
        scheduler.advance(by: 5.0)
        XCTAssertEqual(backend.switchToSingleCalls, 1)
    }

    // MARK: - Fixtures

    static func makeDualExtendedTopology() -> DisplayTopology {
        DisplayTopology(displays: [
            DisplaySnapshot(
                displayID: 2,
                name: "P272U PRO",
                isMain: true,
                isBuiltin: false,
                isMirrored: false,
                mirrorMasterID: nil,
                bounds: DisplayRect(x: 0, y: 0, width: 1920, height: 1080),
                rotation: 0,
                mode: DisplayModeSnapshot(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, ioDisplayModeID: 54),
                fingerprint: DisplayFingerprint(vendorNumber: 0x2163, modelNumber: 0x2752, serialNumber: 0, unitNumber: 0)
            ),
            DisplaySnapshot(
                displayID: 3,
                name: "Mi Monitor",
                isMain: false,
                isBuiltin: false,
                isMirrored: false,
                mirrorMasterID: nil,
                bounds: DisplayRect(x: 1920, y: -374, width: 1440, height: 2560),
                rotation: 90,
                mode: DisplayModeSnapshot(width: 1440, height: 2560, pixelWidth: 2880, pixelHeight: 5120, refreshRate: 60, ioDisplayModeID: 72),
                fingerprint: DisplayFingerprint(vendorNumber: 0x61a9, modelNumber: 0x27a1, serialNumber: 3, unitNumber: 1)
            )
        ])
    }

    static func makeDualMirroredTopology() -> DisplayTopology {
        DisplayTopology(displays: [
            DisplaySnapshot(
                displayID: 2,
                name: "P272U PRO",
                isMain: true,
                isBuiltin: false,
                isMirrored: true,
                mirrorMasterID: nil,
                bounds: DisplayRect(x: 0, y: 0, width: 1920, height: 1080),
                rotation: 0,
                mode: DisplayModeSnapshot(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, ioDisplayModeID: 54),
                fingerprint: DisplayFingerprint(vendorNumber: 0x2163, modelNumber: 0x2752, serialNumber: 0, unitNumber: 0)
            ),
            DisplaySnapshot(
                displayID: 3,
                name: "Mi Monitor",
                isMain: false,
                isBuiltin: false,
                isMirrored: true,
                mirrorMasterID: 2,
                bounds: DisplayRect(x: 0, y: 0, width: 1920, height: 1080),
                rotation: 0,
                mode: DisplayModeSnapshot(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60, ioDisplayModeID: 10),
                fingerprint: DisplayFingerprint(vendorNumber: 0x61a9, modelNumber: 0x27a1, serialNumber: 3, unitNumber: 1)
            )
        ])
    }

    static func makeSinglePhysicalTopology() -> DisplayTopology {
        DisplayTopology(displays: [
            DisplaySnapshot(
                displayID: 2,
                name: "P272U PRO",
                isMain: true,
                isBuiltin: false,
                isMirrored: false,
                mirrorMasterID: nil,
                bounds: DisplayRect(x: 0, y: 0, width: 1920, height: 1080),
                rotation: 0,
                mode: DisplayModeSnapshot(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60, ioDisplayModeID: 54),
                fingerprint: DisplayFingerprint(vendorNumber: 0x2163, modelNumber: 0x2752, serialNumber: 0, unitNumber: 0)
            )
        ])
    }
}

// MARK: - Test Doubles

private final class MockDisplayBackend: DisplayBackend {
    var topology: DisplayTopology
    var switchToSingleCalls = 0
    var switchToDualCalls = 0
    var captureCalls = 0
    var restoreNowCalls = 0
    var savedLayouts: Set<String> = []

    init(topology: DisplayTopology) {
        self.topology = topology
    }

    func currentTopology() -> DisplayTopology {
        topology
    }

    @discardableResult
    func captureHealthyExtendedLayoutIfAppropriate() -> Bool {
        captureCalls += 1
        guard topology.state == .extendedMulti else { return false }
        savedLayouts.insert(topology.topologySignature)
        return true
    }

    @discardableResult
    func restoreSavedExtendedLayoutNow() throws -> Bool {
        restoreNowCalls += 1
        return savedLayouts.contains(topology.topologySignature)
    }

    func switchToMirroredSingle() throws -> DisplaySwitchOutcome {
        guard topology.hasMultiplePhysicalDisplays else {
            return .skippedSinglePhysicalDisplay
        }
        if topology.state == .mirroredSingle {
            return .alreadyInDesiredState
        }
        switchToSingleCalls += 1
        savedLayouts.insert(topology.topologySignature)
        topology = SwitchCoordinatorTests.makeDualMirroredTopology()
        return .switchedToMirroredSingle(mirroredCount: 1)
    }

    func switchToExtendedMulti() throws -> DisplaySwitchOutcome {
        guard topology.hasMultiplePhysicalDisplays else {
            return .skippedSinglePhysicalDisplay
        }
        if topology.state == .extendedMulti {
            return .alreadyInDesiredState
        }
        switchToDualCalls += 1
        let usedSaved = savedLayouts.contains(topology.topologySignature)
        topology = SwitchCoordinatorTests.makeDualExtendedTopology()
        return .switchedToExtendedMulti(restoredCount: 1, usedSavedLayout: usedSaved)
    }

    func clearSavedLayout(for topology: DisplayTopology) {
        savedLayouts.remove(topology.topologySignature)
    }

    func hasSavedLayout(for topology: DisplayTopology) -> Bool {
        savedLayouts.contains(topology.topologySignature)
    }

    func startObservingReconfigurations(_ handler: @escaping () -> Void) {}
    func stopObservingReconfigurations() {}
}

private final class FakeDebounceScheduler: DebounceScheduler {
    private final class Task {
        let fireTime: TimeInterval
        let action: () -> Void
        var cancelled = false

        init(fireTime: TimeInterval, action: @escaping () -> Void) {
            self.fireTime = fireTime
            self.action = action
        }
    }

    private var now: TimeInterval = 0
    private var tasks: [Task] = []

    func schedule(after delay: TimeInterval, action: @escaping () -> Void) -> AnyObject {
        let task = Task(fireTime: now + delay, action: action)
        tasks.append(task)
        return task
    }

    func cancel(_ token: AnyObject) {
        if let task = token as? Task {
            task.cancelled = true
        }
    }

    func advance(by delta: TimeInterval) {
        now += delta
        while true {
            let ready = tasks
                .filter { !$0.cancelled && $0.fireTime <= now + 0.0001 }
                .sorted { $0.fireTime < $1.fireTime }
            guard let next = ready.first else { break }
            next.cancelled = true
            next.action()
        }
        tasks.removeAll(where: { $0.cancelled })
    }
}
