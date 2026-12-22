import XCTest
@testable import ScreenSwitchCore

final class DisplaySnapshotStoreTests: XCTestCase {
    func testSaveLoadAndDeleteExtendedLayoutSnapshot() {
        let suite = "com.mlhiter.ScreenSwitch.storeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let topology = SwitchCoordinatorTests.makeDualExtendedTopology()
        let snapshot = ExtendedLayoutSnapshot(
            topologySignature: topology.topologySignature,
            mainDisplayFingerprint: topology.mainDisplay!.fingerprint,
            displays: topology.displays
        )

        let store1 = ExtendedLayoutStore(defaults: defaults)
        store1.save(snapshot)

        // 模拟 App 重启后重新读取
        let store2 = ExtendedLayoutStore(defaults: defaults)
        let loaded = store2.load(forSignature: topology.topologySignature)
        XCTAssertEqual(loaded?.topologySignature, topology.topologySignature)
        XCTAssertEqual(loaded?.displays.count, 2)

        let secondary = topology.secondaryDisplays[0]
        let restoredSecondary = loaded?.snapshot(for: secondary)
        XCTAssertEqual(restoredSecondary?.name, "Mi Monitor")
        XCTAssertEqual(restoredSecondary?.bounds.originX, 1920)
        XCTAssertEqual(restoredSecondary?.bounds.originY, -374)
        XCTAssertEqual(restoredSecondary?.rotationDegrees, 90)

        store2.remove(forSignature: topology.topologySignature)
        XCTAssertNil(store2.load(forSignature: topology.topologySignature))
    }

    func testTopologySignatureIsOrderIndependent() {
        let dual = SwitchCoordinatorTests.makeDualExtendedTopology()
        let reversed = DisplayTopology(displays: dual.displays.reversed())
        XCTAssertEqual(dual.topologySignature, reversed.topologySignature)
        XCTAssertEqual(dual.looseTopologySignature, reversed.looseTopologySignature)
    }

    func testLooseSignatureFallbackSurvivesUnitNumberDriftAfterWake() {
        let suite = "com.mlhiter.ScreenSwitch.driftTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let originalTopology = SwitchCoordinatorTests.makeDualExtendedTopology()
        let snapshot = ExtendedLayoutSnapshot(
            topologySignature: originalTopology.topologySignature,
            mainDisplayFingerprint: originalTopology.mainDisplay!.fingerprint,
            displays: originalTopology.displays
        )

        let store = ExtendedLayoutStore(defaults: defaults)
        store.save(snapshot)

        // 模拟休眠唤醒后无 serial 的 P272U PRO 的 unitNumber 从 0 漂移为 2
        let driftedDisplays = originalTopology.displays.map { d -> DisplaySnapshot in
            if d.isMain {
                return DisplaySnapshot(
                    displayID: d.displayID,
                    name: d.name,
                    isMain: d.isMain,
                    isBuiltin: d.isBuiltin,
                    isMirrored: d.isMirrored,
                    mirrorMasterID: d.mirrorMasterID,
                    bounds: d.bounds,
                    rotation: d.rotation,
                    mode: d.mode,
                    fingerprint: DisplayFingerprint(
                        vendorNumber: d.fingerprint.vendorNumber,
                        modelNumber: d.fingerprint.modelNumber,
                        serialNumber: 0,
                        unitNumber: 2
                    )
                )
            }
            return d
        }
        let driftedTopology = DisplayTopology(displays: driftedDisplays)

        XCTAssertNotEqual(originalTopology.topologySignature, driftedTopology.topologySignature)
        XCTAssertEqual(originalTopology.looseTopologySignature, driftedTopology.looseTopologySignature)

        let recovered = store.load(
            forSignature: driftedTopology.topologySignature,
            looseSignature: driftedTopology.looseTopologySignature
        )
        XCTAssertNotNil(recovered)
        XCTAssertEqual(recovered?.snapshot(for: driftedDisplays[0])?.name, "P272U PRO")
        XCTAssertEqual(recovered?.snapshot(for: driftedDisplays[1])?.mode?.width, 1440)
        XCTAssertEqual(recovered?.snapshot(for: driftedDisplays[1])?.mode?.height, 2560)
    }

    func testSuspiciousFallbackModeDetection() {
        let broken600x800 = DisplayModeSnapshot(
            width: 600,
            height: 800,
            pixelWidth: 600,
            pixelHeight: 800,
            refreshRate: 60,
            ioDisplayModeID: 0,
            ioFlags: 0x3
        )
        let normal1440x2560 = DisplayModeSnapshot(
            width: 1440,
            height: 2560,
            pixelWidth: 2880,
            pixelHeight: 5120,
            refreshRate: 60,
            ioDisplayModeID: 72,
            ioFlags: 0x3
        )
        let normal1080p = DisplayModeSnapshot(
            width: 1920,
            height: 1080,
            pixelWidth: 3840,
            pixelHeight: 2160,
            refreshRate: 60,
            ioDisplayModeID: 54,
            ioFlags: 0x2000007
        )

        XCTAssertTrue(broken600x800.isSuspiciousFallbackMode(maxSupportedShortEdge: 2160))
        XCTAssertFalse(normal1440x2560.isSuspiciousFallbackMode(maxSupportedShortEdge: 2160))
        XCTAssertFalse(normal1080p.isSuspiciousFallbackMode(maxSupportedShortEdge: 2160))
        // 如果物理屏本身最大短边只有 600，不应误判
        XCTAssertFalse(broken600x800.isSuspiciousFallbackMode(maxSupportedShortEdge: 600))
    }
}
