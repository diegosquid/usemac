import XCTest
@testable import UseMacEngine

final class PreviewCardLifecycleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var justNow: Date { now.addingTimeInterval(-2) }

    // MARK: The sweep

    func testGhostCardLeaves() {
        let ghost = PreviewCardLifecycle.Card(
            isBrowser: false, isBusy: true, lastActivity: now.addingTimeInterval(-30)
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(ghost, now: now), .remove)
    }

    func testPinnedCardStaysButLosesTheBusyDotWhenItTimesOut() {
        var card = PreviewCardLifecycle.Card(
            isBrowser: false, isFront: true, hasPreview: true, isBusy: true,
            lastActivity: now.addingTimeInterval(-90), hasExplicitTask: true, isPinned: true
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(card, now: now), .settle)
        card.isBusy = false
        XCTAssertEqual(PreviewCardLifecycle.sweep(card, now: now), .keep)
    }

    func testRecentlyActiveCardsStay() {
        let working = PreviewCardLifecycle.Card(isBrowser: false, hasPreview: false, isBusy: true, lastActivity: justNow)
        XCTAssertEqual(PreviewCardLifecycle.sweep(working, now: now), .keep)
        let tab = PreviewCardLifecycle.Card(isBrowser: true, hasPreview: true, isBusy: true, lastActivity: justNow)
        XCTAssertEqual(PreviewCardLifecycle.sweep(tab, now: now), .keep)
    }

    func testAdHocFrontCardTimesOutAtThirtySecondsEvenWithAPreview() {
        let front = PreviewCardLifecycle.Card(
            isBrowser: false, isFront: true, hasPreview: true, isBusy: true, lastActivity: now
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(front, now: now.addingTimeInterval(29)), .keep)
        XCTAssertEqual(PreviewCardLifecycle.sweep(front, now: now.addingTimeInterval(30)), .remove)
    }

    func testExplicitTaskStaysAtSixtySecondsAndTimesOutAtNinety() {
        let front = PreviewCardLifecycle.Card(
            isBrowser: true, isFront: true, hasPreview: true, isBusy: true, lastActivity: now, hasExplicitTask: true
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(front, now: now.addingTimeInterval(60)), .keep)
        XCTAssertEqual(PreviewCardLifecycle.sweep(front, now: now.addingTimeInterval(90)), .remove)
        XCTAssertEqual(PreviewCardLifecycle.sweep(front, now: now.addingTimeInterval(91)), .remove)
    }

    func testInFlightRequestPreventsIdleTimeout() {
        let running = PreviewCardLifecycle.Card(
            isBrowser: false, isFront: true, hasPreview: true, isBusy: true,
            lastActivity: now.addingTimeInterval(-120), hasExplicitTask: false, hasInFlightRequest: true
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(running, now: now), .keep)
    }

    func testCardOfAnAppThatQuitLeavesEvenInFrontAndPinned() {
        var card = PreviewCardLifecycle.Card(
            isBrowser: false, isFront: true, hasPreview: true, isCompleted: true,
            appRunning: false, lastActivity: justNow, isPinned: true
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(card, now: now), .remove)
        card.isBrowser = true
        XCTAssertEqual(PreviewCardLifecycle.sweep(card, now: now), .keep)
    }

    func testQuietBrowserPlaceholderLeaves() {
        let placeholder = PreviewCardLifecycle.Card(
            isBrowser: true, isBusy: true, lastActivity: now.addingTimeInterval(-90), hasExplicitTask: true
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(placeholder, now: now), .remove)
    }

    func testCompletedCardHasFifteenSecondsForCleanupEvenWhenPinned() {
        let finished = PreviewCardLifecycle.Card(
            isBrowser: false, isFront: true, isCompleted: true,
            lastActivity: now.addingTimeInterval(-14), hasExplicitTask: true, isPinned: true
        )
        XCTAssertEqual(PreviewCardLifecycle.sweep(finished, now: now), .keep)
        XCTAssertEqual(PreviewCardLifecycle.sweep(finished, now: now.addingTimeInterval(1)), .remove)
    }

    func testIdleTimeoutHelpersUseTheLastAgentActivityAndTaskType() {
        XCTAssertEqual(PreviewCardLifecycle.quietSettleSeconds, 90)
        XCTAssertEqual(PreviewCardLifecycle.idleTimeoutSeconds(hasExplicitTask: false), 30)
        XCTAssertEqual(PreviewCardLifecycle.idleTimeoutSeconds(hasExplicitTask: true), 90)
        XCTAssertFalse(PreviewCardLifecycle.isIdleTimedOut(lastAgentActivity: now, hasExplicitTask: false, now: now.addingTimeInterval(29)))
        XCTAssertTrue(PreviewCardLifecycle.isIdleTimedOut(lastAgentActivity: now, hasExplicitTask: false, now: now.addingTimeInterval(30)))
        XCTAssertFalse(PreviewCardLifecycle.isIdleTimedOut(lastAgentActivity: now, hasExplicitTask: true, now: now.addingTimeInterval(89)))
        XCTAssertTrue(PreviewCardLifecycle.isIdleTimedOut(lastAgentActivity: now, hasExplicitTask: true, now: now.addingTimeInterval(90)))
    }

    // MARK: task_complete

    private func finishes(
        isBrowser: Bool, tab: Int? = nil, pid: Int32? = nil,
        finishedTabs: Set<Int>, finishedTab: Int? = nil, finishedApp: Int32? = nil
    ) -> Bool {
        PreviewCardLifecycle.taskCompleteFinishes(
            isBrowser: isBrowser, browserTabId: tab, appPid: pid,
            finishedTabIds: finishedTabs, finishedTabId: finishedTab, finishedAppPid: finishedApp
        )
    }

    func testDoneWithOnlyATaskIdFinishesTheNativeAppCard() {
        // `usemac done --task X` after TextEdit work: the task owned no tab and named no app. Before, the card stayed
        // busy forever (and, in front, brought the Stop button and spinner back after the completion check).
        XCTAssertTrue(finishes(isBrowser: false, pid: 300, finishedTabs: []))
    }

    func testBrowserTaskDoneLeavesNativeCardsAlone() {
        XCTAssertFalse(finishes(isBrowser: false, pid: 300, finishedTabs: [11]))
    }

    func testNamedAppFinishesOnlyThatApp() {
        XCTAssertTrue(finishes(isBrowser: false, pid: 300, finishedTabs: [], finishedApp: 300))
        XCTAssertFalse(finishes(isBrowser: false, pid: 301, finishedTabs: [], finishedApp: 300))
    }

    func testTabsFinishOnlyForTheirTask() {
        XCTAssertTrue(finishes(isBrowser: true, tab: 11, finishedTabs: [11, 12]))
        XCTAssertFalse(finishes(isBrowser: true, tab: 13, finishedTabs: [11, 12]))
        XCTAssertTrue(finishes(isBrowser: true, tab: 13, finishedTabs: [], finishedTab: 13))
    }

    func testBrowserPlaceholderFinishes() {
        XCTAssertTrue(finishes(isBrowser: true, tab: nil, finishedTabs: [11]))
    }

    func testOwnedAppPidsFinishOnlyNativeCardsOfTheCompletedTask() {
        let finishedAppPids: Set<Int32> = [300, 302]
        for pid: Int32? in [300, 301, 302, nil] {
            XCTAssertEqual(
                PreviewCardLifecycle.taskCompleteFinishes(
                    isBrowser: false, browserTabId: nil, appPid: pid,
                    finishedTabIds: [11], finishedTabId: nil, finishedAppPid: nil,
                    finishedAppPids: finishedAppPids
                ),
                pid == 300 || pid == 302
            )
        }
    }

    func testEmptyAppOwnershipDoesNotFallBackToFinishingEveryNativeCard() {
        XCTAssertFalse(PreviewCardLifecycle.taskCompleteFinishes(
            isBrowser: false, browserTabId: nil, appPid: 300,
            finishedTabIds: [], finishedTabId: nil, finishedAppPid: nil, finishedAppPids: []
        ))
        XCTAssertTrue(PreviewCardLifecycle.taskCompleteFinishes(
            isBrowser: false, browserTabId: nil, appPid: 300,
            finishedTabIds: [], finishedTabId: nil, finishedAppPid: nil, finishedAppPids: nil
        ))
    }

    func testExplicitAppTakesPrecedenceOverAppOwnershipWithoutAffectingTabs() {
        XCTAssertTrue(PreviewCardLifecycle.taskCompleteFinishes(
            isBrowser: false, browserTabId: nil, appPid: 300,
            finishedTabIds: [11], finishedTabId: nil, finishedAppPid: 300, finishedAppPids: [301]
        ))
        XCTAssertFalse(PreviewCardLifecycle.taskCompleteFinishes(
            isBrowser: false, browserTabId: nil, appPid: 301,
            finishedTabIds: [11], finishedTabId: nil, finishedAppPid: 300, finishedAppPids: [301]
        ))
        XCTAssertTrue(PreviewCardLifecycle.taskCompleteFinishes(
            isBrowser: true, browserTabId: 11, appPid: 301,
            finishedTabIds: [11], finishedTabId: nil, finishedAppPid: 300, finishedAppPids: []
        ))
    }

    // MARK: Browser work session lifecycle

    func testBrowserSessionStaysOnWhileExecutingAndWhileAgentThinksBetweenCommands() {
        // Executing never times out even after a long wait.
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: true, isCompleted: false, hasExplicitTask: false,
                shownAt: now.addingTimeInterval(-200), lastActivityAt: now.addingTimeInterval(-200),
                completedAt: nil, now: now
            ),
            .executing
        )
        // Ad-hoc session stays busy during LLM thinking pauses up to 30s, then expires idle.
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: false, hasExplicitTask: false,
                shownAt: now.addingTimeInterval(-15), lastActivityAt: now.addingTimeInterval(-12),
                completedAt: nil, now: now
            ),
            .hold(after: 18, isBusy: true)
        )
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: false, hasExplicitTask: false,
                shownAt: now.addingTimeInterval(-35), lastActivityAt: now.addingTimeInterval(-30),
                completedAt: nil, now: now
            ),
            .expireIdle
        )
        // Explicit task stays busy across longer pauses (up to 90s) and indefinitely while another request of the task is in flight.
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: false, hasExplicitTask: true,
                shownAt: now.addingTimeInterval(-60), lastActivityAt: now.addingTimeInterval(-45),
                completedAt: nil, now: now
            ),
            .hold(after: 45, isBusy: true)
        )
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: false, hasExplicitTask: true, hasInFlightTaskRequest: true,
                shownAt: now.addingTimeInterval(-200), lastActivityAt: now.addingTimeInterval(-200),
                completedAt: nil, now: now
            ),
            .executing
        )
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: false, hasExplicitTask: true,
                shownAt: now.addingTimeInterval(-100), lastActivityAt: now.addingTimeInterval(-90),
                completedAt: nil, now: now
            ),
            .expireIdle
        )
    }

    func testCompletedBrowserSessionExitsCalmlyAndPromptly() {
        // Long session finishes via task_complete: holds only the brief completed hold (0.8s), then expires completed.
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: true, hasExplicitTask: true,
                shownAt: now.addingTimeInterval(-30), lastActivityAt: now,
                completedAt: now, now: now
            ),
            .hold(after: PreviewCardLifecycle.browserCardCompletedHoldSeconds, isBusy: false)
        )
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: true, hasExplicitTask: true,
                shownAt: now.addingTimeInterval(-30), lastActivityAt: now.addingTimeInterval(-1),
                completedAt: now.addingTimeInterval(-1), now: now
            ),
            .expireCompleted
        )
        // Sub-second one-shot task still honors minimum visible time (1.6s) so it never flashes.
        XCTAssertEqual(
            PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: false, isCompleted: true, hasExplicitTask: true,
                shownAt: now, lastActivityAt: now,
                completedAt: now, now: now
            ),
            .hold(after: PreviewCardLifecycle.browserCardMinimumVisibleSeconds, isBusy: false)
        )
    }

    // MARK: A browser card whose operation ended

    func testQuickBrowserActionKeepsItsCardForTheFullHold() {
        // Shown and ended in the same instant: the card must not leave before both minimums have passed.
        let remaining = PreviewCardLifecycle.browserCardLingerRemaining(shownAt: now, endedAt: now, now: now)
        XCTAssertEqual(remaining, PreviewCardLifecycle.browserCardMinimumVisibleSeconds, accuracy: 0.001)
        XCTAssertGreaterThan(PreviewCardLifecycle.browserCardMinimumVisibleSeconds,
                             PreviewCardLifecycle.browserCardHoldAfterEndSeconds)
    }

    func testBrowserCardLeavesOnceSeenLongEnoughAndHeldAfterTheEnd() {
        let shown = now.addingTimeInterval(-10)
        let ended = now.addingTimeInterval(-PreviewCardLifecycle.browserCardHoldAfterEndSeconds)
        XCTAssertEqual(PreviewCardLifecycle.browserCardLingerRemaining(shownAt: shown, endedAt: ended, now: now), 0)
    }

    func testLongWorkStillGetsAHoldAfterItsLastAction() {
        // On screen for a long time, but the last operation only just ended: it holds, it does not vanish.
        let remaining = PreviewCardLifecycle.browserCardLingerRemaining(
            shownAt: now.addingTimeInterval(-30), endedAt: now, now: now
        )
        XCTAssertEqual(remaining, PreviewCardLifecycle.browserCardHoldAfterEndSeconds, accuracy: 0.001)
    }

    func testBrowserCardLingerShrinksAsTimePasses() {
        let early = PreviewCardLifecycle.browserCardLingerRemaining(shownAt: now, endedAt: now, now: now.addingTimeInterval(0.5))
        let late = PreviewCardLifecycle.browserCardLingerRemaining(shownAt: now, endedAt: now, now: now.addingTimeInterval(1.5))
        XCTAssertGreaterThan(early, late)
        XCTAssertEqual(PreviewCardLifecycle.browserCardLingerRemaining(shownAt: now, endedAt: now, now: now.addingTimeInterval(5)), 0)
    }

    // MARK: Stills

    func testBackgroundNativeCardGetsAStill() {
        XCTAssertTrue(PreviewCardLifecycle.wantsStill(isBrowser: false, isChromium: false, isFront: false, hasPreview: false, lastAttempt: nil, now: now))
        // Refreshed while its agent works, but not on every step.
        XCTAssertFalse(PreviewCardLifecycle.wantsStill(isBrowser: false, isChromium: false, isFront: false, hasPreview: true, lastAttempt: now.addingTimeInterval(-1), now: now))
        XCTAssertTrue(PreviewCardLifecycle.wantsStill(isBrowser: false, isChromium: false, isFront: false, hasPreview: true, lastAttempt: now.addingTimeInterval(-5), now: now))
    }

    func testNoStillsForTabsChromiumOrTheStreamedFrontCard() {
        XCTAssertFalse(PreviewCardLifecycle.wantsStill(isBrowser: true, isChromium: false, isFront: false, hasPreview: false, lastAttempt: nil, now: now))
        XCTAssertFalse(PreviewCardLifecycle.wantsStill(isBrowser: false, isChromium: true, isFront: false, hasPreview: false, lastAttempt: nil, now: now))
        XCTAssertFalse(PreviewCardLifecycle.wantsStill(isBrowser: false, isChromium: false, isFront: true, hasPreview: true, lastAttempt: nil, now: now))
        // A front card with no picture yet may get one (its stream has not delivered a frame).
        XCTAssertTrue(PreviewCardLifecycle.wantsStill(isBrowser: false, isChromium: false, isFront: true, hasPreview: false, lastAttempt: nil, now: now))
    }

    func testStageKeepsTheFrontCardsStillWhenTheStreamGoesIdle() {
        XCTAssertTrue(PreviewCardLifecycle.stageKeepsStill(frontIsBrowser: false, frontIsChromium: false, frontHasPreview: true))
        XCTAssertFalse(PreviewCardLifecycle.stageKeepsStill(frontIsBrowser: false, frontIsChromium: false, frontHasPreview: false))
        XCTAssertFalse(PreviewCardLifecycle.stageKeepsStill(frontIsBrowser: false, frontIsChromium: true, frontHasPreview: true))
    }
}
