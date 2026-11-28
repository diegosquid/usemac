import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacIPC
@testable import UseMacProtocol

/// While the Mac's screen is locked, real (HID) input and foreground bursts are refused with SCREEN_LOCKED before
/// anything is sent; background steps keep working. The lock check is injected, so no GUI session is needed.
final class ScreenLockTests: XCTestCase {

    // MARK: The session dictionary

    func testNoSessionInformationMeansNotLocked() {
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: nil))
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: [:]))
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: ["kCGSSessionUserNameKey": "someone"]))
    }

    func testScreenIsLockedFlag() {
        XCTAssertTrue(ScreenLockMonitor.isLocked(session: ["CGSSessionScreenIsLocked": true]))
        XCTAssertTrue(ScreenLockMonitor.isLocked(session: ["CGSSessionScreenIsLocked": NSNumber(value: 1)]))
        XCTAssertTrue(ScreenLockMonitor.isLocked(session: ["CGSSessionScreenIsLocked": NSNumber(value: true), "kCGSSessionOnConsoleKey": true]))
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: ["CGSSessionScreenIsLocked": false, "kCGSSessionOnConsoleKey": true]))
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: ["CGSSessionScreenIsLocked": NSNumber(value: 0), "kCGSSessionOnConsoleKey": NSNumber(value: 1)]))
    }

    func testAnotherUsersSessionOnTheConsoleCountsAsLocked() {
        XCTAssertTrue(ScreenLockMonitor.isLocked(session: ["kCGSSessionOnConsoleKey": false]))
        XCTAssertTrue(ScreenLockMonitor.isLocked(session: ["kCGSSessionOnConsoleKey": NSNumber(value: 0)]))
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: ["kCGSSessionOnConsoleKey": true]))
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: ["kCGSSessionOnConsoleKey": NSNumber(value: 1)]))
    }

    func testValuesOfAnotherTypeAreIgnored() {
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: ["CGSSessionScreenIsLocked": "yes"]))
        XCTAssertFalse(ScreenLockMonitor.isLocked(session: ["kCGSSessionOnConsoleKey": "no"]))
    }

    // MARK: The executor

    private func makeExecutor(locked: Bool) -> ActionExecutor {
        ActionExecutor(
            axIndexer: AXIndexer(),
            workspaceMonitor: WorkspaceMonitor(),
            killSwitch: KillSwitch(),
            isScreenLocked: { locked }
        )
    }

    /// A pid no process has, so a step that got past the checks could not reach anything.
    private let mockTarget = AppDescriptor(pid: 999_981, name: "MockApp", windowTitle: "Draft")

    private let realInputSteps: [ActionStep] = [
        ActionStep(action: .pressKey, key: "a", preferBackground: false),
        ActionStep(action: .type, text: "hello", preferBackground: false),
        ActionStep(action: .click, x: 10, y: 10, preferBackground: false)
    ]

    func testRealInputIsRefusedWhileLocked() async {
        let executor = makeExecutor(locked: true)
        for step in realInputSteps {
            let (result, _) = await executor.executeBatch(
                BatchActionRequest(steps: [step], returnObservation: false),
                preResolvedTarget: mockTarget
            )
            XCTAssertFalse(result.success, "\(step.action)")
            let first = result.stepResults.first
            XCTAssertEqual(first?.errorCode, "SCREEN_LOCKED", "\(step.action): \(first?.message ?? "")")
            XCTAssertEqual(first?.mechanism, "screen-lock", "\(step.action)")
            XCTAssertTrue(first?.message?.contains("type a password") == true, first?.message ?? "")
        }
    }

    func testRealInputIsNotRefusedForTheLockWhenUnlocked() async {
        let executor = makeExecutor(locked: false)
        for step in realInputSteps {
            let (result, _) = await executor.executeBatch(
                BatchActionRequest(steps: [step], returnObservation: false),
                preResolvedTarget: mockTarget
            )
            // The mock app is never in front, so the usual check answers instead.
            XCTAssertEqual(result.stepResults.first?.errorCode, "TARGET_NOT_FRONTMOST", "\(step.action): \(result.stepResults.first?.message ?? "")")
        }
    }

    func testForegroundBurstIsRefusedWhileLocked() async {
        let request = BatchActionRequest(
            steps: [ActionStep(action: .pressKey, key: "a", preferBackground: false)],
            returnObservation: false,
            foreground: true
        )
        let (locked, _) = await makeExecutor(locked: true).executeBatch(request, preResolvedTarget: mockTarget)
        XCTAssertFalse(locked.success)
        XCTAssertEqual(locked.stepResults.count, 1)
        XCTAssertEqual(locked.stepResults.first?.errorCode, "SCREEN_LOCKED")
        XCTAssertEqual(locked.stepResults.first?.mechanism, "foreground-burst")

        // Unlocked, the burst gets as far as looking for the (missing) app.
        let (unlocked, _) = await makeExecutor(locked: false).executeBatch(request, preResolvedTarget: mockTarget)
        XCTAssertEqual(unlocked.stepResults.first?.errorCode, "APP_NOT_FOUND")
    }

    func testBackgroundStepsIgnoreTheLock() async {
        let executor = makeExecutor(locked: true)
        let (result, _) = await executor.executeBatch(
            BatchActionRequest(steps: [
                ActionStep(action: .assert, expectTitle: "Draft"),
                ActionStep(action: .pressKey, key: "a")
            ], stopOnError: false, returnObservation: false),
            preResolvedTarget: mockTarget
        )
        XCTAssertEqual(result.stepResults.count, 2)
        XCTAssertTrue(result.stepResults[0].success, result.stepResults[0].message ?? "")
        // A key posted to the app's pid is background input: never refused for the lock.
        XCTAssertNotEqual(result.stepResults[1].errorCode, "SCREEN_LOCKED", result.stepResults[1].message ?? "")
        XCTAssertNotEqual(result.stepResults[1].mechanism, "screen-lock")
    }

    // MARK: What agents and the user see

    func testHintAndCaption() throws {
        let hint = try XCTUnwrap(UseMacErrorGuide.hint(for: "SCREEN_LOCKED"))
        XCTAssertTrue(hint.contains("browser_*"), hint)
        XCTAssertTrue(hint.contains("Never try to unlock it or type a password"), hint)
        XCTAssertEqual(ActivityCaption.reason(errorCode: "SCREEN_LOCKED"), "the Mac is locked")
    }

    private func status(screenLocked: Bool) -> DaemonStatus {
        DaemonStatus(
            pid: 42,
            socketPath: "/tmp/usemac-test.sock",
            policy: .autonomous,
            killSwitchTripped: false,
            permissions: PermissionStatus(accessibilityGranted: true, screenRecordingGranted: true),
            telemetry: TelemetrySummary(),
            screenLocked: screenLocked
        )
    }

    func testMCPStatusShowsTheLockOnlyWhenLocked() async throws {
        for locked in [true, false] {
            let snapshot = status(screenLocked: locked)
            let stub = StubService { request in
                RPCResponse.success(id: request.id, latencyMs: 0.1, status: snapshot)
            }
            let mcp = MCPStdioServer(socketPath: "/tmp/usemac-lock-\(UUID().uuidString.prefix(8)).sock", fallbackService: stub)
            defer { mcp.close() }
            let line = await mcp.processLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"usemac_session","arguments":{"action":"status"}}}"#)
            let raw = try XCTUnwrap(line)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let content = try XCTUnwrap((object["result"] as? [String: Any])?["content"] as? [[String: Any]])
            let text = try XCTUnwrap(content.first?["text"] as? String)
            XCTAssertEqual(text.contains("Screen: locked"), locked, text)
        }
    }
}
