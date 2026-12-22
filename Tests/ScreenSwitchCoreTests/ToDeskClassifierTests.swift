import XCTest
@testable import ScreenSwitchCore

final class ToDeskClassifierTests: XCTestCase {
    private let currentUID: uid_t = 501

    private func baseDaemonProcesses() -> [ProcessSnapshot] {
        [
            ProcessSnapshot(
                pid: 516,
                ppid: 1,
                uid: 0,
                executablePath: "/Applications/ToDesk.app/Contents/MacOS/ToDesk_Service",
                arguments: ["/Applications/ToDesk.app/Contents/MacOS/ToDesk_Service", "-Module", "service"]
            ),
            ProcessSnapshot(
                pid: 678,
                ppid: 1,
                uid: 501,
                executablePath: "/Applications/ToDesk.app/Contents/MacOS/ToDesk",
                arguments: ["/Applications/ToDesk.app/Contents/MacOS/ToDesk"]
            ),
            ProcessSnapshot(
                pid: 2007,
                ppid: 1,
                uid: 501,
                executablePath: "/Applications/ToDesk.app/Contents/MacOS/ToDesk_Session_Proxy",
                arguments: ["/Applications/ToDesk.app/Contents/MacOS/ToDesk_Session_Proxy"]
            )
        ]
    }

    func testNotRunningWhenProcessListEmpty() {
        let status = ToDeskSessionClassifier.classify(processes: [], currentUID: currentUID)
        XCTAssertEqual(status, .notRunning)
        XCTAssertFalse(status.isBeingRemotelyControlled)
    }

    func testIdleWhenOnlyDaemonsAndMainClientRunning() {
        // 涵盖空闲待机及「主控别人」场景（主控端不拉起 ToDesk_Session）
        let status = ToDeskSessionClassifier.classify(processes: baseDaemonProcesses(), currentUID: currentUID)
        XCTAssertEqual(status, .idle(daemonCount: 3))
        XCTAssertFalse(status.isBeingRemotelyControlled)
    }

    func testDetectsActiveIncomingVideoSession() {
        var procs = baseDaemonProcesses()
        procs.append(
            ProcessSnapshot(
                pid: 83432,
                ppid: 2007,
                uid: 501,
                executablePath: "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                arguments: [
                    "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                    "",
                    "--localPort=35600",
                    "--isVideoSession=true",
                    "--launchId=1",
                    "--allowRun=true",
                    "--myid=220580888",
                    "--isVideoSession=true"
                ]
            )
        )

        let status = ToDeskSessionClassifier.classify(processes: procs, currentUID: currentUID)
        XCTAssertTrue(status.isBeingRemotelyControlled)

        guard case .remoteControlActive(let sessions) = status else {
            return XCTFail("Expected remoteControlActive")
        }
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].pid, 83432)
        XCTAssertEqual(sessions[0].ppid, 2007)
        XCTAssertEqual(sessions[0].localPort, "35600")
        XCTAssertEqual(sessions[0].myID, "220580888")
        XCTAssertEqual(sessions[0].launchID, "1")
        XCTAssertTrue(sessions[0].parentIsSessionProxy)
    }

    func testExcludesNonDesktopSessions() {
        let excludedFlagCases = [
            "--isCameraSession=true",
            "--isScreenWallSession=true",
            "--isSharedWindowMode=true",
            "--isGameCenterSession=true"
        ]

        for flag in excludedFlagCases {
            var procs = baseDaemonProcesses()
            procs.append(
                ProcessSnapshot(
                    pid: 90001,
                    ppid: 2007,
                    uid: 501,
                    executablePath: "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                    arguments: [
                        "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                        "--isVideoSession=true",
                        flag
                    ]
                )
            )
            let status = ToDeskSessionClassifier.classify(processes: procs, currentUID: currentUID)
            XCTAssertFalse(status.isBeingRemotelyControlled, "Flag \(flag) should not trigger single-screen switch")
        }
    }

    func testIgnoresSessionWithoutVideoFlag() {
        var procs = baseDaemonProcesses()
        procs.append(
            ProcessSnapshot(
                pid: 90002,
                ppid: 2007,
                uid: 501,
                executablePath: "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                arguments: [
                    "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                    "--localPort=35600",
                    "--allowRun=true"
                ]
            )
        )

        let status = ToDeskSessionClassifier.classify(processes: procs, currentUID: currentUID)
        XCTAssertFalse(status.isBeingRemotelyControlled)
    }

    func testIgnoresOtherUserSession() {
        var procs = baseDaemonProcesses()
        procs.append(
            ProcessSnapshot(
                pid: 90003,
                ppid: 2007,
                uid: 502,
                executablePath: "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                arguments: [
                    "/Applications/ToDesk.app/Contents/Helpers/ToDesk_Session.app/Contents/MacOS/ToDesk_Session",
                    "--isVideoSession=true"
                ]
            )
        )

        let status = ToDeskSessionClassifier.classify(processes: procs, currentUID: currentUID)
        XCTAssertFalse(status.isBeingRemotelyControlled)
    }
}
