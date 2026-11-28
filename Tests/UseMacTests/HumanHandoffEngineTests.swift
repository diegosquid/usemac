import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacProtocol

final class HumanHandoffEngineTests: XCTestCase {
    private let pause = ActionStep(action: .waitForHuman, text: "Confirm the change")
    private let prefix = ActionStep(action: .click, selector: "#before")
    private let suffix = ActionStep(action: .click, selector: "#after")

    private func browserRequest(
        id: String = UUID().uuidString, taskId: String? = nil, steps: [ActionStep]? = nil
    ) -> RPCRequest {
        RPCRequest(id: id, method: .browserAct,
                   browserAct: .init(profile: "Wave2", tabId: Wave2MockBrowser.tabId, steps: steps ?? [prefix, pause, suffix]),
                   taskId: taskId, humanHandoff: .init(waitSliceMs: 50))
    }

    private func query(_ id: String, taskId: String? = nil, operation: HumanHandoffAction = .await) -> RPCRequest {
        RPCRequest(method: .humanHandoff, taskId: taskId, humanHandoff: .init(operation: operation, handoffId: id, waitSliceMs: 2_500))
    }

    private func prompt(_ engine: UseMacEngineService) async throws -> HumanHandoffPrompt {
        for _ in 0..<150 {
            if let prompt = await engine.humanHandoffs.currentPrompt() { return prompt }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(nil as HumanHandoffPrompt?, "A trusted HUD did not receive the prompt.")
    }

    @discardableResult
    private func continueHandoff(_ engine: UseMacEngineService, prompt: HumanHandoffPrompt) async throws -> Bool {
        let context = ApprovalInputCheck.PhysicalClickContext(
            promptId: prompt.id, generation: prompt.generation, buttonId: "continue",
            frame: CGRect(x: 20, y: 20, width: 80, height: 50)
        )
        let click = try XCTUnwrap(ApprovalInputCheck.verifyBoundTiming(
            sourcePid: 0, downTime: 2, upTime: 2.1, armedAt: 1.75, downContext: context, upContext: context
        ))
        return await engine.humanHandoffs.decide(handoffId: prompt.id, generation: prompt.generation, decision: .continue, click: click)
    }

    func testHeadlessRefusesBeforeTaskStartOrBrowserPrefix() async throws {
        try await withWave2MockBrowser(trusted: false) { engine, browser in
            var request = browserRequest()
            request.taskStart = TaskStartParams()
            let response = await engine.handle(request)
            XCTAssertEqual(response.error?.code, "DAEMON_REQUIRED")
            XCTAssertFalse(engine.taskTabs.hasRunningTasks)
            XCTAssertTrue(browser.commands.isEmpty)
        }
    }

    func testBrowserSegmentsSurviveSliceAndPreserveGlobalIndices() async throws {
        try await withWave2MockBrowser { engine, browser in
            let response = await engine.handle(browserRequest())
            XCTAssertEqual(response.humanHandoff?.status, .pending)
            XCTAssertNil(response.actionResult)
            let waiting = try await prompt(engine)
            XCTAssertEqual(browser.actionSelectors, ["#before"])
            XCTAssertEqual(waiting.target.browserTabId, Wave2MockBrowser.tabId)
            let allowed = try await continueHandoff(engine, prompt: waiting)
            XCTAssertTrue(allowed)
            let final = await engine.handle(query(waiting.id))
            XCTAssertEqual(final.humanHandoff?.status, .completed)
            XCTAssertEqual(final.actionResult?.stepResults.map(\.index), [0, 1, 2])
            XCTAssertEqual(final.actionResult?.stepResults.map(\.action), [.click, .waitForHuman, .click])
            XCTAssertEqual(browser.actionSelectors, ["#before", "#after"])
            XCTAssertTrue(engine.targetReservations.activeReservations.isEmpty)
        }
    }

    func testNativeWaitBatchResumesWithoutKeepingAnExecutorBurst() async throws {
        let fixture = AppDescriptor(pid: Int32.max - 41, name: "Handoff fixture", bundleId: "test.handoff", windowId: 81)
        let engine = UseMacEngineService(
            observeTargetResolver: { _ in .app(fixture) },
            hasTrustedHandoffPresenter: true,
            confirmExactHandoffWindow: { $0.windowId == fixture.windowId ? $0 : nil },
            currentHandoffWindowId: { $0 == fixture.pid ? fixture.windowId : nil }
        )
        let request = RPCRequest(
            method: .act,
            act: .init(app: fixture.name, steps: [.init(action: .wait, durationMs: 1), pause, .init(action: .wait, durationMs: 1)],
                       returnObservation: false),
            humanHandoff: .init(waitSliceMs: 20)
        )
        let pending = await engine.handle(request)
        XCTAssertEqual(pending.humanHandoff?.status, .pending)
        let waiting = try await prompt(engine)
        XCTAssertEqual(waiting.target.pid, fixture.pid)
        XCTAssertEqual(waiting.target.windowId, fixture.windowId)
        let allowed = try await continueHandoff(engine, prompt: waiting)
        XCTAssertTrue(allowed)
        let final = await engine.handle(query(waiting.id))
        XCTAssertEqual(final.humanHandoff?.status, .completed)
        XCTAssertEqual(final.actionResult?.stepResults.map(\.index), [0, 1, 2])
        XCTAssertEqual(final.actionResult?.stepResults.map(\.mechanism), ["sleep", "human-handoff", "sleep"])
    }

    func testReplayIsDeduplicatedAndModifiedPayloadIsRejected() async throws {
        try await withWave2MockBrowser { engine, browser in
            let request = browserRequest(id: "unique-replay")
            let first = await engine.handle(request)
            let waiting = try await prompt(engine)
            var replay = request
            replay.humanHandoff?.waitSliceMs = 0
            let second = await engine.handle(replay)
            XCTAssertEqual(first.humanHandoff?.handoffId, second.humanHandoff?.handoffId)
            replay.browserAct?.steps[0].selector = "#different"
            let conflict = await engine.handle(replay)
            XCTAssertEqual(conflict.error?.code, "INVALID_REQUEST")
            let allowed = try await continueHandoff(engine, prompt: waiting)
            XCTAssertTrue(allowed)
            let result = await engine.handle(query(waiting.id))
            XCTAssertTrue(result.ok)
            let terminalReplay = await engine.handle(request)
            XCTAssertEqual(terminalReplay.actionResult, result.actionResult)
            XCTAssertEqual(browser.actionSelectors, ["#before", "#after"])
        }
    }

    func testSkillFreezesExpandedStepsAndDefersTaskCompleteAndRecordRun() async throws {
        try await withWave2MockBrowser { engine, browser in
            let taskId = engine.taskTabs.start(taskId: "handoff-skill-task")
            let initial = SkillSaveParams(name: "Resume workflow", target: "browser", steps: [
                prefix, pause, .init(action: .click, selector: "#{{destination}}")
            ])
            try engine.skillStore.save(initial)
            let request = RPCRequest(id: "skill-run", method: .skillRun,
                                     skillRun: .init(name: initial.name, params: ["destination": "after"],
                                                     profile: "Wave2", tabId: Wave2MockBrowser.tabId),
                                     taskComplete: .init(keepTabs: true), taskId: taskId, humanHandoff: .init(waitSliceMs: 50))
            let pending = await engine.handle(request)
            XCTAssertNil(pending.taskSummary)
            XCTAssertEqual(engine.skillStore.get(name: initial.name)?.runCount, 0)
            XCTAssertTrue(engine.taskTabs.hasRunningTasks)
            let waiting = try await prompt(engine)
            try engine.skillStore.save(.init(name: initial.name, target: "browser", steps: [.init(action: .click, selector: "#new")]))
            let continued = try await continueHandoff(engine, prompt: waiting)
            XCTAssertTrue(continued)
            let result = await engine.handle(query(waiting.id, taskId: taskId))
            XCTAssertTrue(result.skillResult?.success == true)
            XCTAssertEqual(result.taskSummary?.taskId, taskId)
            XCTAssertEqual(result.taskSummary?.requests, 1)
            XCTAssertEqual(engine.skillStore.get(name: initial.name)?.runCount, 1)
            XCTAssertEqual(browser.actionSelectors, ["#before", "#after"])
            let replay = await engine.handle(request)
            XCTAssertEqual(replay.skillResult, result.skillResult)
            XCTAssertEqual(engine.skillStore.get(name: initial.name)?.runCount, 1)
        }
    }

    func testReservedBrowserBlocksAnonymousAndOwningTaskReadsAndWrites() async throws {
        try await withWave2MockBrowser { engine, browser in
            let task = engine.taskTabs.start(taskId: "owning-task")
            let pending = await engine.handle(browserRequest(taskId: task))
            let waiting = try await prompt(engine)
            let tab = Wave2MockBrowser.tabId
            let requests: [RPCRequest] = [
                .init(method: .browserObserve, browserObserve: .init(tabId: tab)),
                .init(method: .browserScreenshot, browserScreenshot: .init(tabId: tab), taskId: task),
                .init(method: .browserExtract, browserExtract: .init(tabId: tab, mode: "text")),
                .init(method: .browserAct, browserAct: .init(tabId: tab, steps: [suffix]), taskId: task),
                .init(method: .browserOpen, browserOpen: .init(url: "https://next.example/", tabId: tab)),
                .init(method: .visionQuery, visionQuery: .init(tabId: tab))
            ]
            for request in requests {
                let refused = await engine.handle(request)
                XCTAssertEqual(refused.error?.code, "TARGET_BUSY", request.method.rawValue)
                XCTAssertNil(refused.snapshot)
                XCTAssertNil(refused.screenshot)
            }
            let wrongScope = await engine.handle(query(waiting.id, operation: .cancel))
            XCTAssertEqual(wrongScope.error?.code, "INVALID_REQUEST")
            XCTAssertEqual(browser.actionSelectors, ["#before"])
            let cancel = await engine.handle(query(try XCTUnwrap(pending.humanHandoff?.handoffId), taskId: task, operation: .cancel))
            XCTAssertEqual(cancel.error?.code, "HANDOFF_CANCELLED")
        }
    }

    func testKillSwitchWinsAgainstContinueAndDoesNotRunSuffix() async throws {
        try await withWave2MockBrowser { engine, browser in
            _ = await engine.handle(browserRequest())
            let waiting = try await prompt(engine)
            engine.tripKillSwitch(true)
            _ = try await continueHandoff(engine, prompt: waiting)
            let result = await engine.handle(query(waiting.id))
            XCTAssertEqual(result.error?.code, "POLICY_BLOCKED")
            XCTAssertEqual(browser.actionSelectors, ["#before"])
            XCTAssertTrue(engine.targetReservations.activeReservations.isEmpty)
        }
    }

    func testPauseRPCRemovesPromptAndCancelsContinuation() async throws {
        try await withWave2MockBrowser { engine, browser in
            _ = await engine.handle(browserRequest())
            let waiting = try await prompt(engine)
            let paused = await engine.handle(.init(method: .setPolicy, policy: .paused))
            XCTAssertTrue(paused.ok)
            let allowed = try await continueHandoff(engine, prompt: waiting)
            XCTAssertFalse(allowed)
            let result = await engine.handle(query(waiting.id))
            XCTAssertEqual(result.error?.code, "POLICY_BLOCKED")
            XCTAssertEqual(browser.actionSelectors, ["#before"])
        }
    }

    func testTabRemovalWinsAgainstContinue() async throws {
        try await withWave2MockBrowser { engine, browser in
            _ = await engine.handle(browserRequest())
            let waiting = try await prompt(engine)
            try await browser.removeTab()
            for _ in 0..<100 {
                if await engine.humanHandoffs.currentPrompt() == nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let allowed = try await continueHandoff(engine, prompt: waiting)
            XCTAssertFalse(allowed)
            let result = await engine.handle(query(waiting.id))
            XCTAssertEqual(result.error?.code, "HANDOFF_CANCELLED")
            XCTAssertEqual(browser.actionSelectors, ["#before"])
        }
    }

    func testPostHandoffBlockedRedirectNeverDispatchesOrReturnsArtifacts() async throws {
        try await withWave2MockBrowser(rules: TargetRules(deniedSites: ["blocked.example"])) { engine, browser in
            _ = await engine.handle(browserRequest())
            let waiting = try await prompt(engine)
            browser.url = "https://blocked.example/private"
            let allowed = try await continueHandoff(engine, prompt: waiting)
            XCTAssertTrue(allowed)
            let result = await engine.handle(query(waiting.id))
            XCTAssertEqual(result.error?.code, "TARGET_BLOCKED")
            XCTAssertNil(result.snapshot)
            XCTAssertNil(result.screenshot)
            XCTAssertEqual(browser.actionSelectors, ["#before"])
        }
    }

    func testLegacyInlineOpenFallbackRunsPrefixOnlyOnceAndDoesNotReopen() async throws {
        try await withWave2MockBrowser(capabilities: []) { engine, browser in
            browser.ignoreInlineSteps = true
            let request = RPCRequest(method: .browserOpen, browserOpen: .init(url: browser.url, newTab: true,
                                                                             steps: [prefix, pause, suffix]),
                                     humanHandoff: .init(waitSliceMs: 50))
            _ = await engine.handle(request)
            let waiting = try await prompt(engine)
            let allowed = try await continueHandoff(engine, prompt: waiting)
            XCTAssertTrue(allowed)
            let result = await engine.handle(query(waiting.id))
            XCTAssertTrue(result.ok)
            XCTAssertEqual(result.actionResult?.stepResults.map(\.index), [0, 1, 2])
            XCTAssertEqual(browser.commands.filter { $0 == "open" }.count, 1)
            XCTAssertEqual(browser.actionSelectors, ["#before", "#after"])
        }
    }

    func testPrivateBrowserDOMPredicateRemainsManualWithoutDispatchingDOMReads() async throws {
        try await withWave2MockBrowser { engine, browser in
            let request = RPCRequest(method: .humanHandoff, humanHandoff: .init(
                reason: "Review the form", tabId: Wave2MockBrowser.tabId, expectUrl: "approved.example",
                selector: "#confirmation", waitSliceMs: 50
            ))
            _ = await engine.handle(request)
            let waiting = try await prompt(engine)
            XCTAssertFalse(waiting.hasAutoResumePredicate)
            let metadataBeforePolling = browser.commands
            XCTAssertFalse(metadataBeforePolling.isEmpty)
            XCTAssertTrue(metadataBeforePolling.allSatisfy { $0 == "tabs" })
            try await Task.sleep(for: .milliseconds(850))
            XCTAssertEqual(browser.commands, metadataBeforePolling)
            let cancelled = await engine.handle(query(waiting.id, operation: .cancel))
            XCTAssertEqual(cancelled.error?.code, "HANDOFF_CANCELLED")
        }
    }

    func testStandaloneMetadataPredicateReturnsOnlyMatchAndNoPrivateTrace() async throws {
        try await withWave2MockBrowser { engine, browser in
            let reason = "Use private value twelve"
            let privateValue = "a-request-secret"
            let start = RPCRequest(method: .humanHandoff, humanHandoff: .init(
                reason: reason, profile: "Wave2", tabId: Wave2MockBrowser.tabId,
                expectUrl: "https://approved.example/?token=\(privateValue)", waitSliceMs: 50
            ))
            let pending = await engine.handle(start)
            let waiting = try await prompt(engine)
            browser.url = "https://approved.example/?token=\(privateValue)"
            let result = await engine.handle(query(waiting.id))
            XCTAssertEqual(result.humanHandoff?.status, .autoResumed)
            XCTAssertEqual(result.humanHandoff?.matchedCondition, "Explicit condition matched")
            XCTAssertNil(result.humanHandoff?.snapshot)
            XCTAssertEqual(pending.humanHandoff?.handoffId, waiting.id)
            let entries = engine.recentAuditEntries()
            XCTAssertTrue(entries.contains { $0.method == RPCMethod.humanHandoff.rawValue })
            XCTAssertFalse(entries.contains { $0.summary.contains(reason) || $0.summary.contains(privateValue) })
            XCTAssertTrue(engine.sessionTraces.records(forAuditEntryIds: Set(entries.map(\.id)), taskId: nil).isEmpty)
            XCTAssertTrue(start.auditSecrets.contains(reason))
            XCTAssertTrue(start.auditSecrets.contains(try XCTUnwrap(start.humanHandoff?.expectUrl)))
        }
    }
}
