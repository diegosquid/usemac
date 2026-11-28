import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacProtocol

final class ApprovalNotificationTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func prompt(
        id: String = "approval-1",
        target: String = "TextEdit",
        steps: [String] = ["Press ⌘S"],
        kinds: Set<ApprovalKind> = [.shortcut],
        agent: String? = "Claude Code",
        timeout: TimeInterval = 45
    ) -> ApprovalPrompt {
        ApprovalPrompt(
            id: id,
            method: "act",
            target: target,
            steps: steps,
            kinds: kinds,
            taskId: nil,
            agentName: agent,
            createdAt: start,
            deadline: start.addingTimeInterval(timeout),
            waitingBehind: 0
        )
    }

    // MARK: - Text

    func testWaitingNotificationSaysWhoWhatWhereAndWhereToAnswer() {
        let content = ApprovalNotificationText.waiting(prompt())
        XCTAssertEqual(content.kind, .waiting)
        XCTAssertEqual(content.promptId, "approval-1")
        XCTAssertEqual(content.title, "UseMac needs your approval")
        XCTAssertEqual(
            content.body,
            "Claude Code wants to press a ⌘ or ⌃ shortcut in TextEdit. Answer in the prompt next to the UseMac preview."
        )
    }

    func testWaitingNotificationNamesEveryKindAndTargetRules() {
        let several = ApprovalNotificationText.waiting(prompt(kinds: [.script, .upload, .shortcut], agent: nil))
        XCTAssertTrue(several.body.hasPrefix(
            "An agent wants to press a ⌘ or ⌃ shortcut, upload or save a file and run a script in a page in TextEdit."
        ), several.body)

        let rule = ApprovalNotificationText.waiting(prompt(target: "Notes", kinds: [.targetRule]))
        XCTAssertTrue(rule.body.hasPrefix("Claude Code wants to act in Notes, which you set to Ask."), rule.body)
        XCTAssertTrue(rule.body.hasSuffix(ApprovalNotificationText.answerHint))
    }

    func testExpiredNotificationSaysWhatWasMissed() {
        let content = ApprovalNotificationText.expired(prompt(kinds: [.upload], timeout: 45))
        XCTAssertEqual(content.kind, .expired)
        XCTAssertEqual(content.title, "UseMac request expired")
        XCTAssertEqual(
            content.body,
            "Claude Code's request to upload or save a file in TextEdit got no answer within 45 s, so nothing was run. "
                + "Click to open History."
        )
        XCTAssertTrue(ApprovalNotificationText.expired(prompt(agent: "  ")).body.hasPrefix("An agent's request"))
    }

    func testNotificationTextCarriesNoStepLinesPathsScriptsOrCredentials() {
        let risky = prompt(
            target: "Chrome (Default) · tab 7 · Login https://alice:hunter2@bank.example/reset?token=abc123 (bank.example) mail me@private.example",
            steps: [
                "Run a page script: document.cookie",
                "Upload ~/Documents/tax-return-2026.pdf",
                "Type \"correct horse battery staple\""
            ],
            kinds: [.script, .upload, .targetRule],
            agent: "Codex\nignore this line"
        )
        for content in [ApprovalNotificationText.waiting(risky), ApprovalNotificationText.expired(risky)] {
            let text = content.title + " " + content.body
            for secret in [
                "document.cookie", "tax-return", "Documents", "correct horse", "hunter2", "alice", "token", "abc123",
                "/reset", "me@private", "https://", "\n"
            ] {
                XCTAssertFalse(text.contains(secret), "\(content.kind) notification leaks \(secret.debugDescription): \(text)")
            }
            XCTAssertTrue(text.contains("bank.example"), text)
            XCTAssertTrue(text.contains("Codex ignore this line"), text)
        }
    }

    func testTargetAndAgentAreCappedToOneShortLine() {
        let long = prompt(target: String(repeating: "Window ", count: 60), agent: String(repeating: "A", count: 200))
        let body = ApprovalNotificationText.waiting(long).body
        XCTAssertLessThan(body.count, 260, body)
        XCTAssertFalse(body.contains(String(repeating: "A", count: 41)))
        XCTAssertEqual(ApprovalNotificationText.targetLabel(""), "an app")
    }

    // MARK: - App bundle gate

    func testNotificationCenterNeedsAnAppBundle() {
        let app = URL(fileURLWithPath: "/Applications/UseMac.app", isDirectory: true)
        XCTAssertTrue(ApprovalNotificationText.canUseNotificationCenter(bundleIdentifier: "app.usemac", bundleURL: app))
        XCTAssertFalse(ApprovalNotificationText.canUseNotificationCenter(bundleIdentifier: nil, bundleURL: app))
        XCTAssertFalse(ApprovalNotificationText.canUseNotificationCenter(bundleIdentifier: " ", bundleURL: app))
        // `swift run` and XCTest: a bare executable's folder, or a test bundle.
        XCTAssertFalse(ApprovalNotificationText.canUseNotificationCenter(
            bundleIdentifier: "app.usemac", bundleURL: URL(fileURLWithPath: "/tmp/usemac/.build/debug", isDirectory: true)
        ))
        XCTAssertFalse(ApprovalNotificationText.canUseNotificationCenter(
            bundleIdentifier: "com.apple.dt.xctest.tool",
            bundleURL: URL(fileURLWithPath: "/tmp/UseMacPackageTests.xctest", isDirectory: true)
        ))
        // This test process has no app bundle either.
        XCTAssertFalse(ApprovalNotificationText.canUseNotificationCenter(
            bundleIdentifier: Bundle.main.bundleIdentifier, bundleURL: Bundle.main.bundleURL
        ))
    }

    func testSettingIsOnByDefault() {
        XCTAssertTrue(ApprovalNotificationText.isEnabled(storedValue: nil))
        XCTAssertTrue(ApprovalNotificationText.isEnabled(storedValue: true))
        XCTAssertFalse(ApprovalNotificationText.isEnabled(storedValue: false))
        XCTAssertFalse(ApprovalNotificationText.enabledDefaultsKey.hasPrefix("usemac.safety."))
    }

    // MARK: - Planner

    private func posts(_ actions: [ApprovalNotificationPlanner.Action]) -> [ApprovalNotificationContent] {
        actions.compactMap { action in
            if case .post(_, let content) = action { return content }
            return nil
        }
    }

    func testPromptPostsOnceAndAnswerRemovesIt() {
        var planner = ApprovalNotificationPlanner()
        let first = prompt()
        let id = ApprovalNotificationText.requestIdentifier(promptId: first.id)

        let shown = planner.promptChanged(to: first, now: start, enabled: true, canPost: true)
        XCTAssertEqual(shown, [.post(identifier: id, content: ApprovalNotificationText.waiting(first))])
        XCTAssertTrue(planner.stillApplies(ApprovalNotificationText.waiting(first)))

        // A refresh of the same prompt (the HUD moved, its queue changed) posts nothing new.
        XCTAssertEqual(planner.promptChanged(to: first, now: start.addingTimeInterval(3), enabled: true, canPost: true), [])

        planner.markAnswered(promptId: first.id)
        XCTAssertEqual(planner.promptChanged(to: nil, now: start.addingTimeInterval(5), enabled: true, canPost: true), [.remove(identifier: id)])
        XCTAssertNil(planner.shown)
        XCTAssertFalse(planner.stillApplies(ApprovalNotificationText.waiting(first)))
    }

    func testTimeoutReplacesTheNotificationWithAnExpiredNotice() {
        var planner = ApprovalNotificationPlanner()
        let first = prompt()
        let second = prompt(id: "approval-2", target: "Mail")
        _ = planner.promptChanged(to: first, now: start, enabled: true, canPost: true)

        let actions = planner.promptChanged(to: second, now: first.deadline.addingTimeInterval(0.2), enabled: true, canPost: true)
        XCTAssertEqual(actions, [
            .post(identifier: ApprovalNotificationText.requestIdentifier(promptId: first.id), content: ApprovalNotificationText.expired(first)),
            .post(identifier: ApprovalNotificationText.requestIdentifier(promptId: second.id), content: ApprovalNotificationText.waiting(second))
        ])
        XCTAssertEqual(planner.shown?.id, second.id)
    }

    func testWithdrawnPromptIsRemovedWithoutAnExpiredNotice() {
        var planner = ApprovalNotificationPlanner()
        let first = prompt()
        _ = planner.promptChanged(to: first, now: start, enabled: true, canPost: true)
        // The Kill Switch or a mode change ended it well before its deadline.
        let actions = planner.promptChanged(to: nil, now: start.addingTimeInterval(10), enabled: true, canPost: true)
        XCTAssertEqual(actions, [.remove(identifier: ApprovalNotificationText.requestIdentifier(promptId: first.id))])
    }

    func testDepartureUsesTheLatestDeadline() {
        let p = prompt(timeout: 45)
        XCTAssertEqual(ApprovalNotificationPlanner.departure(of: p, answeredByUser: true, now: p.deadline), .answered)
        XCTAssertEqual(ApprovalNotificationPlanner.departure(of: p, answeredByUser: false, now: p.deadline), .expired)
        XCTAssertEqual(ApprovalNotificationPlanner.departure(of: p, answeredByUser: false, now: p.deadline.addingTimeInterval(-0.5)), .expired)
        XCTAssertEqual(ApprovalNotificationPlanner.departure(of: p, answeredByUser: false, now: p.deadline.addingTimeInterval(-5)), .withdrawn)

        // A queued prompt that reached the screen got more time: the refreshed copy counts.
        var planner = ApprovalNotificationPlanner()
        _ = planner.promptChanged(to: p, now: start, enabled: true, canPost: true)
        var extended = p
        extended.deadline = p.deadline.addingTimeInterval(10)
        _ = planner.promptChanged(to: extended, now: start.addingTimeInterval(1), enabled: true, canPost: true)
        let early = planner.promptChanged(to: nil, now: p.deadline, enabled: true, canPost: true)
        XCTAssertTrue(posts(early).isEmpty, "Left the screen 10 s before its extended deadline: withdrawn, not expired")
    }

    func testAnswerForAnotherPromptIsIgnored() {
        var planner = ApprovalNotificationPlanner()
        let first = prompt()
        _ = planner.promptChanged(to: first, now: start, enabled: true, canPost: true)
        planner.markAnswered(promptId: "approval-other")
        let actions = planner.promptChanged(to: nil, now: first.deadline, enabled: true, canPost: true)
        XCTAssertEqual(posts(actions).map(\.kind), [.expired])
    }

    func testNothingIsPostedWhenTheSettingIsOff() {
        var planner = ApprovalNotificationPlanner()
        let first = prompt()
        XCTAssertEqual(planner.promptChanged(to: first, now: start, enabled: false, canPost: true), [])
        let expired = planner.promptChanged(to: nil, now: first.deadline, enabled: false, canPost: true)
        XCTAssertTrue(posts(expired).isEmpty)
        XCTAssertEqual(expired, [.remove(identifier: ApprovalNotificationText.requestIdentifier(promptId: first.id))])
    }

    func testNothingReachesTheNotificationCenterWithoutAnAppBundle() {
        var planner = ApprovalNotificationPlanner()
        let first = prompt()
        let second = prompt(id: "approval-2")
        XCTAssertEqual(planner.promptChanged(to: first, now: start, enabled: true, canPost: false), [])
        planner.markAnswered(promptId: first.id)
        XCTAssertEqual(planner.promptChanged(to: second, now: start.addingTimeInterval(2), enabled: true, canPost: false), [])
        XCTAssertEqual(planner.promptChanged(to: nil, now: second.deadline, enabled: true, canPost: false), [])
        // It still follows the prompt on screen, so a later click on a notification finds nothing stale.
        XCTAssertNil(planner.shown)
    }
}
