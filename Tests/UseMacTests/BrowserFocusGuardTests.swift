import Foundation
import XCTest
@testable import UseMacEngine

final class BrowserFocusGuardTests: XCTestCase {
    private let editor: Int32 = 100
    private let chrome: Int32 = 200

    private func restoration() -> BrowserFocusRestoration {
        BrowserFocusRestoration(browserName: "Google Chrome", restoredAppName: "Editor", succeeded: true, taskId: nil, agent: nil)
    }

    func testBrowserThatTakesFocusDuringARequestGoesBackBehindTheUsersApp() {
        var ledger = BrowserFocusLedger()
        let id = UUID()
        ledger.arm(id, previousPid: editor, previousName: "Editor", now: 10)
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 11),
                       .restore(session: id, pid: editor, name: "Editor"))
    }

    func testOnlyBrowsersAreGuarded() {
        var ledger = BrowserFocusLedger()
        ledger.arm(UUID(), previousPid: editor, previousName: "Editor", now: 10)
        XCTAssertEqual(ledger.decide(activatedPid: 300, activatedIsBrowser: false, userCaused: false, now: 11), .ignore)
    }

    func testGraceAfterTheRequestEndsCoversWorkTheClickSetOff() {
        var ledger = BrowserFocusLedger()
        let id = UUID()
        ledger.arm(id, previousPid: editor, previousName: "Editor", now: 10)
        _ = ledger.end(id, now: 12)
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 14),
                       .restore(session: id, pid: editor, name: "Editor"))
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false,
                                     now: 12 + BrowserFocusLedger.graceSeconds + 0.1), .ignore)
        XCTAssertFalse(ledger.isGuarding)
    }

    func testUserBringingTheBrowserForwardStopsTheGuardForThoseRequests() {
        var ledger = BrowserFocusLedger()
        let id = UUID()
        ledger.arm(id, previousPid: editor, previousName: "Editor", now: 10)
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: true, now: 11), .userTookOver)
        // Later activations in the same request are the user's business too.
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 12), .ignore)
        // A new request, started after the user went back to the editor, guards again.
        let next = UUID()
        ledger.arm(next, previousPid: editor, previousName: "Editor", now: 13)
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 14),
                       .restore(session: next, pid: editor, name: "Editor"))
    }

    func testSuspendedWhileNativeWorkMayActivateTheBrowserOnPurpose() {
        var ledger = BrowserFocusLedger()
        ledger.arm(UUID(), previousPid: editor, previousName: "Editor", now: 10)
        ledger.suspend()
        ledger.suspend()
        ledger.resume()
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 11), .ignore)
        ledger.resume()
        XCTAssertNotEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 11), .ignore)
    }

    func testABrowserThatKeepsTakingFocusIsLeftAloneAfterAFewRestores() {
        var ledger = BrowserFocusLedger()
        let id = UUID()
        ledger.arm(id, previousPid: editor, previousName: "Editor", now: 10)
        for _ in 0..<BrowserFocusLedger.maxRestoresPerSession {
            XCTAssertNotEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 11), .ignore)
            ledger.record(restoration(), in: id)
        }
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 11), .ignore)
        XCTAssertEqual(ledger.end(id, now: 12).count, BrowserFocusLedger.maxRestoresPerSession)
    }

    func testNewestRequestNamesTheAppToReturnTo() {
        var ledger = BrowserFocusLedger()
        ledger.arm(UUID(), previousPid: editor, previousName: "Editor", now: 10)
        let newer = UUID()
        ledger.arm(newer, previousPid: 400, previousName: "Terminal", now: 20)
        XCTAssertEqual(ledger.decide(activatedPid: chrome, activatedIsBrowser: true, userCaused: false, now: 21),
                       .restore(session: newer, pid: 400, name: "Terminal"))
    }

    func testPlainTypingIsNotTheUserAskingForTheBrowser() {
        let typing = UserActivationInput(secondsSinceMouseDown: 30, secondsSinceShortcutModifier: 30)
        XCTAssertFalse(typing.userCaused)
        let click = UserActivationInput(secondsSinceMouseDown: 0.2, secondsSinceShortcutModifier: 30)
        XCTAssertTrue(click.userCaused, "a click on the Dock or a Chrome window")
        let commandTab = UserActivationInput(secondsSinceMouseDown: 30, secondsSinceShortcutModifier: 0.05)
        XCTAssertTrue(commandTab.userCaused, "⌘-Tab activates on release of ⌘")
        let launcher = UserActivationInput(secondsSinceMouseDown: 30, secondsSinceShortcutModifier: 1.5)
        XCTAssertTrue(launcher.userCaused, "⌘-Space, a name, Return")
    }
}
