import CoreGraphics
import Foundation
import UseMacProtocol
import XCTest
@testable import UseMacEngine

final class HumanHandoffBrokerTests: XCTestCase {
    private static let key = TargetReservationKey.native(pid: 123, windowId: 10)
    private static let target = HumanHandoffTargetIdentity(
        kind: .native, appName: "Editor", pid: 123, windowId: 10, targetDisplayName: "Editor document"
    )
    private static let otherTarget = HumanHandoffTargetIdentity(
        kind: .native, appName: "Editor", pid: 123, windowId: 11, targetDisplayName: "Other document"
    )

    func testDeduplicateAdmissionReusesOperationAndRejectsPayloadMismatch() async throws {
        let broker = HumanHandoffBroker(maxActiveOperations: 2)
        let first = try await admit(broker)
        let replay = try await admit(broker)
        XCTAssertTrue(first.operationId.hasPrefix("hnd-"))
        XCTAssertEqual(first.operationId.count, 12)
        XCTAssertNotNil(UInt32(first.operationId.dropFirst(4), radix: 16))
        XCTAssertFalse(first.isDeduplicatedReplay)
        XCTAssertEqual(first.generation, 0)
        XCTAssertEqual(replay.operationId, first.operationId)
        XCTAssertTrue(replay.isDeduplicatedReplay)

        let other = try await admit(broker, scope: "other-client")
        XCTAssertNotEqual(other.operationId, first.operationId)
        let replayAtCapacity = try await admit(broker)
        XCTAssertEqual(replayAtCapacity, replay)
        do {
            _ = try await admit(broker, fingerprint: "different content")
            XCTFail("A reused request ID cannot have a different payload.")
        } catch {
            XCTAssertEqual(error as? HumanHandoffAdmissionError, .duplicateRequestIdPayloadMismatch)
        }
        do {
            _ = try await admit(broker, request: "new")
            XCTFail("A new admission cannot exceed the active limit.")
        } catch {
            XCTAssertEqual(error as? HumanHandoffAdmissionError, .capacityExceeded(limit: 2))
        }
    }

    func testSliceTimeoutReturnsPendingWithoutCancellingOperation() async throws {
        let clock = TestClock()
        let reservations = TargetReservationStore()
        let broker = HumanHandoffBroker(now: { clock.now }, reservations: reservations)
        let admission = try await admit(broker, timeoutMs: 5_000)
        let id = admission.operationId
        clock.advance(by: 0.25)
        let runningSlice = await broker.awaitSlice(
            handoffId: id, callerScope: "client", sliceDeadline: clock.now.addingTimeInterval(0.01),
            correlationRequestId: "running-slice"
        )
        guard case .pending(let runningResult) = runningSlice else { return XCTFail("Expected a pending running slice.") }
        XCTAssertEqual(runningResult.status, .pending)
        XCTAssertEqual(runningResult.elapsedMs, 250)
        XCTAssertEqual(runningResult.remainingMs, 4_750)

        let executor = enterWait(broker, id: id)
        let prompt = try await waitForPrompt(broker, id: id)
        clock.advance(by: 1.25)
        let waitingSlice = await broker.awaitSlice(
            handoffId: id, callerScope: "client", sliceDeadline: clock.now.addingTimeInterval(0.01),
            correlationRequestId: "waiting-slice"
        )
        guard case .pending(let result) = waitingSlice else { return XCTFail("Expected a pending human slice.") }
        XCTAssertEqual(result.status, .pending)
        XCTAssertEqual(result.elapsedMs, 1_500)
        XCTAssertEqual(result.remainingMs, 3_500)
        XCTAssertEqual(result.title, prompt.title)
        XCTAssertTrue(reservations.isReserved(key: Self.key))

        let click = try boundClick(prompt, button: "continue")
        let continued = await broker.decide(handoffId: id, generation: prompt.generation, decision: .continue, click: click)
        XCTAssertTrue(continued)
        let event = await executor.value
        XCTAssertEqual(event, .continuedByUser(click: click.click))
        let current = await broker.status(handoffId: id, callerScope: "client", correlationRequestId: "status")
        guard case .pending(let afterContinue) = current else { return XCTFail("The executor has not finished yet.") }
        XCTAssertEqual(afterContinue.status, .running)
        XCTAssertTrue(reservations.isReserved(key: Self.key))
        await complete(broker, id: id)
        XCTAssertFalse(reservations.isReserved(key: Self.key))
    }

    func testClientWaiterTaskCancellationDoesNotCancelOperation() async throws {
        let broker = HumanHandoffBroker()
        let id = try await admit(broker).operationId
        let executor = enterWait(broker, id: id)
        let prompt = try await waitForPrompt(broker, id: id)
        let cancelledWaiter = slice(broker, id: id, correlation: "gone")
        let survivingWaiter = slice(broker, id: id, correlation: "still-here")
        await Task.yield()
        cancelledWaiter.cancel()
        guard case .pending(let result) = await cancelledWaiter.value else {
            return XCTFail("A transport cancellation must detach just that waiter.")
        }
        XCTAssertEqual(result.status, .pending)
        let visible = await broker.currentPrompt()
        XCTAssertEqual(visible, prompt)

        let click = try boundClick(prompt, button: "continue")
        let continued = await broker.decide(handoffId: id, generation: prompt.generation, decision: .continue, click: click)
        XCTAssertTrue(continued)
        let resumed = await executor.value
        XCTAssertEqual(resumed, .continuedByUser(click: click.click))
        await complete(broker, id: id)

        guard case .terminal(let kind, _, let response) = await survivingWaiter.value else {
            return XCTFail("The other waiter must get the real result.")
        }
        XCTAssertEqual(kind, .completed)
        XCTAssertEqual(response?.id, "still-here")
    }

    func testBoundPhysicalClickContinueWakesExecutorOnceAndRejectsMovedFrameOrStaleGeneration() async throws {
        let broker = HumanHandoffBroker()
        let id = try await admit(broker).operationId
        let firstExecutor = enterWait(broker, id: id)
        let first = try await waitForPrompt(broker, id: id)
        let originalContext = clickContext(first, button: "continue")
        var moved = originalContext
        moved.frame.origin.x += 1
        XCTAssertNil(verifyClick(down: originalContext, up: moved))
        var changedGeneration = originalContext
        changedGeneration.generation += 1
        XCTAssertNil(verifyClick(down: originalContext, up: changedGeneration))
        var changedButton = originalContext
        changedButton.buttonId = "take_over"
        XCTAssertNil(verifyClick(down: originalContext, up: changedButton))
        var changedPrompt = originalContext
        changedPrompt.promptId += "-different"
        XCTAssertNil(verifyClick(down: originalContext, up: changedPrompt))
        XCTAssertNil(verifyClick(down: originalContext, up: originalContext, sourcePid: -1))

        let wrongButton = try boundClick(first, button: "take_over")
        let wrongDecision = await broker.decide(
            handoffId: id, generation: first.generation, decision: .continue, click: wrongButton
        )
        XCTAssertFalse(wrongDecision)
        let click = try boundClick(first, button: "continue")
        let continued = await broker.decide(handoffId: id, generation: first.generation, decision: .continue, click: click)
        let duplicate = await broker.decide(handoffId: id, generation: first.generation, decision: .continue, click: click)
        XCTAssertTrue(continued)
        XCTAssertFalse(duplicate)
        let resumed = await firstExecutor.value
        XCTAssertEqual(resumed, .continuedByUser(click: click.click))

        let secondExecutor = enterWait(broker, id: id)
        let second = try await waitForPrompt(broker, id: id)
        XCTAssertGreaterThan(second.generation, first.generation)
        let stale = await broker.decide(handoffId: id, generation: second.generation, decision: .continue, click: click)
        XCTAssertFalse(stale)
        let nextClick = try boundClick(second, button: "continue")
        let next = await broker.decide(handoffId: id, generation: second.generation, decision: .continue, click: nextClick)
        XCTAssertTrue(next)
        let secondResult = await secondExecutor.value
        XCTAssertEqual(secondResult, .continuedByUser(click: nextClick.click))
        await complete(broker, id: id)
    }

    func testTakeOverUpdatesPromptWithoutResolvingWait() async throws {
        let broker = HumanHandoffBroker()
        let id = try await admit(broker).operationId
        let observer = PromptObserver()
        await broker.setOnPromptChanged { observer.record($0) }

        let executor = enterWait(broker, id: id)
        let prompt = try await waitForPrompt(broker, id: id)
        XCTAssertEqual(observer.last, prompt)
        XCTAssertFalse(prompt.userTookOver)
        let takeOver = try boundClick(prompt, button: "take_over")
        let accepted = await broker.decide(handoffId: id, generation: prompt.generation, decision: .takeOver, click: takeOver)
        XCTAssertTrue(accepted)
        let updatedPrompt = observer.last
        XCTAssertEqual(updatedPrompt?.userTookOver, true)
        XCTAssertEqual(updatedPrompt?.generation, prompt.generation)
        let current = await broker.status(handoffId: id, callerScope: "client", correlationRequestId: "status")
        guard case .pending(let result) = current else { return XCTFail("Take Over must not resolve the wait.") }
        XCTAssertEqual(result.status, .waitingForHuman)

        let click = try boundClick(prompt, button: "continue")
        let continued = await broker.decide(handoffId: id, generation: prompt.generation, decision: .continue, click: click)
        XCTAssertTrue(continued)
        let resumed = await executor.value
        XCTAssertEqual(resumed, .continuedByUser(click: click.click))
        XCTAssertNil(observer.last)
        await complete(broker, id: id)
    }

    func testDoneInTheTabResumesOnlyTheCurrentHandoffOnItsOwnTabAndExtension() async throws {
        let tab = HumanHandoffTargetIdentity(
            kind: .browser, browserProfile: "Chrome", extensionInstanceId: "ext-1", browserTabId: 42,
            targetDisplayName: "Portal"
        )
        let key = TargetReservationKey.browser(extensionInstanceId: "ext-1", tabId: 42)
        let broker = HumanHandoffBroker()
        let id = try await admit(broker, target: tab).operationId
        let executor = enterWait(broker, id: id, target: tab, key: key)
        _ = try await waitForPrompt(broker, id: id)

        let wrongTab = await broker.decideFromTab(instanceId: "ext-1", tabId: 43, decision: .continue)
        let wrongExtension = await broker.decideFromTab(instanceId: "ext-2", tabId: 42, decision: .continue)
        let takeOver = await broker.decideFromTab(instanceId: "ext-1", tabId: 42, decision: .takeOver)
        XCTAssertFalse(wrongTab)
        XCTAssertFalse(wrongExtension)
        XCTAssertFalse(takeOver, "Take over has no meaning from inside the tab.")
        let pending = await broker.status(handoffId: id, callerScope: "client", correlationRequestId: "status")
        guard case .pending = pending else { return XCTFail("A refused tab decision must leave the handoff waiting.") }

        let done = await broker.decideFromTab(instanceId: "ext-1", tabId: 42, decision: .continue)
        XCTAssertTrue(done)
        let resumed = await executor.value
        XCTAssertEqual(resumed, HumanHandoffResumeEvent.continuedInTab)
        await complete(broker, id: id)
    }

    func testDoneInTheTabIsRefusedForANativeHandoff() async throws {
        let broker = HumanHandoffBroker()
        let id = try await admit(broker).operationId
        let executor = enterWait(broker, id: id)
        _ = try await waitForPrompt(broker, id: id)
        let refused = await broker.decideFromTab(instanceId: "ext-1", tabId: 42, decision: .continue)
        XCTAssertFalse(refused)
        let cancelled = await broker.cancelFromUI(handoffId: id, generation: (await broker.currentPrompt())?.generation ?? 0,
                                                  reason: "test")
        XCTAssertTrue(cancelled)
        _ = await executor.value
    }

    func testCancelAllWinsOverLateContinueAndPredicate() async throws {
        let reservations = TargetReservationStore()
        let broker = HumanHandoffBroker(reservations: reservations)
        let id = try await admit(broker).operationId
        let executor = enterWait(broker, id: id, hasPredicate: true)
        let prompt = try await waitForPrompt(broker, id: id)
        let click = try boundClick(prompt, button: "continue")
        let waiter = slice(broker, id: id, correlation: "waiting")
        await broker.cancelAll(reason: "Automation paused.", isPolicyBlock: true)
        let resumed = await executor.value
        XCTAssertEqual(resumed, .cancelled(reason: "Automation paused.", isPolicyBlock: true))
        let continued = await broker.decide(handoffId: id, generation: prompt.generation, decision: .continue, click: click)
        let predicate = await broker.resolveByPredicate(handoffId: id, generation: prompt.generation, matchedCondition: "late")
        XCTAssertFalse(continued)
        XCTAssertFalse(predicate)
        XCTAssertTrue(reservations.activeReservations.isEmpty)
        guard case .terminal(let kind, let result, _) = await waiter.value else {
            return XCTFail("A global cancel must publish a terminal result.")
        }
        XCTAssertEqual(kind, .policyBlocked)
        XCTAssertEqual(result.status, .cancelled)
        XCTAssertEqual(result.message, "Automation paused.")
    }

    func testRepeatedAwaitReturnsCachedTerminalResponseWithCurrentCorrelationId() async throws {
        let broker = HumanHandoffBroker()
        let id = try await admit(broker).operationId
        let first = slice(broker, id: id, correlation: "first")
        let second = slice(broker, id: id, correlation: "second")
        let expected = await complete(broker, id: id)
        await broker.completeOperation(
            handoffId: id, kind: .failed, result: expected, response: RPCResponse(id: "late", ok: false, serverLatencyMs: 0)
        )
        let replay = try await admit(broker)
        XCTAssertEqual(replay.operationId, id)
        XCTAssertTrue(replay.isDeduplicatedReplay)
        let late = slice(broker, id: id, correlation: "third")
        for (correlation, reply) in [("first", first), ("second", second), ("third", late)] {
            guard case .terminal(let kind, let result, let response) = await reply.value else {
                return XCTFail("Each waiter, including a replay, needs the terminal result.")
            }
            XCTAssertEqual(kind, .completed)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(response?.id, correlation)
            XCTAssertEqual(response?.ok, true)
            XCTAssertEqual(response?.pong, "original result")
        }
    }

    func testAwaitAndStatusRejectMismatchedCallerScope() async throws {
        let broker = HumanHandoffBroker()
        let id = try await admit(broker).operationId
        for alreadyTerminal in [false, true] {
            if alreadyTerminal { await complete(broker, id: id) }
            let waited = await broker.awaitSlice(
                handoffId: id, callerScope: "other-client", sliceDeadline: Date().addingTimeInterval(1),
                correlationRequestId: "poll"
            )
            let status = await broker.status(handoffId: id, callerScope: "other-client", correlationRequestId: "status")
            guard case .scopeMismatch = waited, case .scopeMismatch = status else {
                return XCTFail("A handoff ID isn't authorization to view its state.")
            }
            let cancelled = await broker.cancelOperation(
                handoffId: id, callerScope: "other-client", reason: "not yours", isPolicyBlock: false
            )
            XCTAssertFalse(cancelled)
        }
    }

    func testTargetReservationBlocksAnonymousAndSameTaskCallersAndSeparatesInstances() {
        let store = TargetReservationStore()
        let tab = TargetReservationKey.browser(extensionInstanceId: "first-profile", tabId: 18)
        let sameNumber = TargetReservationKey.browser(extensionInstanceId: "second-profile", tabId: 18)
        let wholeApp = TargetReservationKey.native(pid: 123, windowId: nil)
        let reservation = TargetReservation(
            operationId: "owner", primaryKey: tab, linkedNativeKey: Self.key,
            taskId: "same-task", label: "Private tab", reservedAt: Date()
        )
        XCTAssertNil(store.reserve(reservation))
        XCTAssertNil(store.reserve(reservation))
        XCTAssertEqual(store.conflict(for: tab)?.operationId, "owner")
        XCTAssertEqual(store.conflict(for: tab, excludingOperationId: "other-request")?.taskId, "same-task")
        XCTAssertNil(store.conflict(for: tab, excludingOperationId: "owner"))
        XCTAssertNil(store.conflict(for: sameNumber))
        XCTAssertTrue(store.isReserved(browserExtensionInstanceId: nil, tabId: 18))
        XCTAssertFalse(store.isReserved(browserExtensionInstanceId: "second-profile", tabId: 18))
        XCTAssertTrue(store.isReserved(pid: 123, windowId: nil))
        XCTAssertFalse(store.isReserved(pid: 123, windowId: 11))

        let linkedConflict = TargetReservation(
            operationId: "other-request", primaryKey: sameNumber, linkedNativeKey: wholeApp,
            taskId: "same-task", label: "Another tab", reservedAt: Date()
        )
        XCTAssertEqual(store.reserve(linkedConflict)?.operationId, "owner")
        XCTAssertNil(store.reserve(TargetReservation(
            operationId: "separate", primaryKey: sameNumber, label: "Independent tab", reservedAt: Date()
        )))
        XCTAssertEqual(store.operationIds(matching: wholeApp), ["owner"])
        XCTAssertEqual(store.operationIds(forTaskId: "same-task"), ["owner"])
        store.release(operationId: "owner")
        XCTAssertFalse(store.isReserved(key: wholeApp))
        XCTAssertTrue(store.isReserved(key: sameNumber))
        store.releaseAll()
        XCTAssertTrue(store.activeReservations.isEmpty)
    }

    func testKillSwitchKeyedProtectedFramesDoNotUnprotectConcurrentPrompts() {
        let killSwitch = KillSwitch()
        let approval = CGRect(x: 0, y: 0, width: 30, height: 30)
        let handoff = CGRect(x: 200, y: 200, width: 30, height: 30)
        killSwitch.approvalPromptFrame = approval
        killSwitch.setProtectedPromptFrame(handoff, id: "handoff")
        XCTAssertEqual(killSwitch.protectedPromptFrames(), ["approval": approval, "handoff": handoff])
        XCTAssertNotNil(killSwitch.approvalPromptRefusal(at: CGPoint(x: 49, y: 0)))
        XCTAssertNotNil(killSwitch.approvalPromptRefusal(at: CGPoint(x: 219, y: 246)))
        XCTAssertNil(killSwitch.approvalPromptRefusal(at: CGPoint(x: 100, y: 100)))

        killSwitch.approvalPromptFrame = nil
        XCTAssertNil(killSwitch.approvalPromptRefusal(at: CGPoint(x: 15, y: 15)))
        XCTAssertNotNil(killSwitch.approvalPromptRefusal(at: CGPoint(x: 219, y: 219)))
        killSwitch.approvalPromptFrame = approval
        killSwitch.setProtectedPromptFrame(nil, id: "handoff")
        XCTAssertEqual(killSwitch.approvalPromptFrame, approval)
        XCTAssertNil(killSwitch.approvalPromptRefusal(at: CGPoint(x: 219, y: 219)))
    }

    func testTaskTabRegistryTouchPreventsExpiry() {
        let registry = TaskTabRegistry()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let expiry = TaskTabRegistry.idleExpiry
        let id = registry.start(taskId: "heartbeat", now: start)
        let untouched = registry.start(taskId: "untouched", now: start)
        registry.recordOpenedTab(18, taskId: id, now: start)
        registry.recordOpenedTab(19, taskId: untouched, now: start)
        registry.touch(taskId: id, now: start.addingTimeInterval(expiry - 1))
        registry.touch(taskId: nil, now: start.addingTimeInterval(expiry - 1))
        registry.touch(taskId: "missing", now: start.addingTimeInterval(expiry - 1))

        XCTAssertEqual(registry.protectedTabIds(now: start.addingTimeInterval(expiry + 1)), [18])
        XCTAssertEqual(registry.runningTaskCount, 1)
        XCTAssertEqual(registry.ownedTabIds(for: id), [18])
        XCTAssertTrue(registry.isTabOwnedByAnyTask(18))
        XCTAssertFalse(registry.isTabOwnedByAnyTask(19))
        XCTAssertEqual(registry.protectedTabIds(now: start.addingTimeInterval(2 * expiry)), [])
        XCTAssertFalse(registry.isTabOwnedByAnyTask(18))
    }

    func testPreviewCardLifecycleAndDeckFocusPreserveWaitingForHumanAndBlockNativeStills() {
        let now = Date()
        let old = now.addingTimeInterval(-2 * PreviewCardLifecycle.taskIdleTimeoutSeconds)
        var card = PreviewCardLifecycle.Card(isBrowser: false, isBusy: true, lastActivity: old, isWaitingForHuman: true)
        XCTAssertEqual(PreviewCardLifecycle.sweep(card, now: now), .keep)
        card.isCompleted = true
        XCTAssertEqual(PreviewCardLifecycle.sweep(card, now: now), .remove)
        card.isCompleted = false
        card.appRunning = false
        XCTAssertEqual(PreviewCardLifecycle.sweep(card, now: now), .remove)
        XCTAssertFalse(PreviewCardLifecycle.wantsStill(
            isBrowser: false, isChromium: false, isFront: false, hasPreview: false, lastAttempt: nil,
            now: now, isWaitingForHuman: true
        ))
        XCTAssertTrue(PreviewCardLifecycle.wantsStill(
            isBrowser: false, isChromium: false, isFront: false, hasPreview: false, lastAttempt: nil, now: now
        ))

        XCTAssertFalse(PreviewDeckFocus.frontYieldsToActivity(.init(isBrowser: true, isWaitingForHuman: true)))
        XCTAssertTrue(PreviewDeckFocus.frontYieldsToActivity(.init(isBrowser: true)))
        let behind = [PreviewDeckFocus.ShuffleCard(id: "new", lastStep: now)]
        XCTAssertNil(PreviewDeckFocus.shuffleTarget(
            front: .init(id: "private", isWaitingForHuman: true), behind: behind, frontSince: old, now: now, paused: false
        ))
        XCTAssertEqual(PreviewDeckFocus.shuffleTarget(
            front: .init(id: "normal"), behind: behind, frontSince: old, now: now, paused: false
        ), "new")
    }

    func testWaitingDeadlineEndsOperationAndReleasesReservation() async throws {
        let reservations = TargetReservationStore()
        let broker = HumanHandoffBroker(reservations: reservations)
        let id = try await admit(broker).operationId
        let executor = enterWait(broker, id: id, deadline: Date().addingTimeInterval(0.1))
        let finishedWaiting = await executor.value
        XCTAssertEqual(finishedWaiting, .timedOut)
        XCTAssertFalse(reservations.isReserved(key: Self.key))
        let current = await broker.status(handoffId: id, callerScope: "client", correlationRequestId: "timeout")
        guard case .terminal(let kind, let result, _) = current else { return XCTFail("Expected a terminal timeout.") }
        XCTAssertEqual(kind, .timedOut)
        XCTAssertEqual(result.status, .timedOut)
        XCTAssertEqual(result.remainingMs, 0)
    }

    func testQueuedPromptsFollowFIFOAndTargetedCancellation() async throws {
        let broker = HumanHandoffBroker()
        let firstId = try await admit(broker, request: "first", taskId: "one").operationId
        let secondId = try await admit(broker, request: "second", taskId: "two", target: Self.otherTarget).operationId
        let first = enterWait(broker, id: firstId)
        _ = try await waitForPrompt(broker, id: firstId)
        let second = enterWait(broker, id: secondId, target: Self.otherTarget, key: .native(pid: 123, windowId: 11))
        let head = try await waitForPrompt(broker, id: firstId, waitingBehind: 1)
        XCTAssertEqual(head.waitingBehind, 1)
        await broker.cancelOperations(forTaskId: "one", reason: "Task finished.")
        let newHead = try await waitForPrompt(broker, id: secondId)
        XCTAssertEqual(newHead.waitingBehind, 0)
        await broker.cancelOperations(matchingTarget: .native(pid: 123, windowId: 11), reason: "Window closed.")
        let firstEvent = await first.value
        let secondEvent = await second.value
        XCTAssertEqual(firstEvent, .cancelled(reason: "Task finished.", isPolicyBlock: false))
        XCTAssertEqual(secondEvent, .cancelled(reason: "Window closed.", isPolicyBlock: false))
        let noPrompt = await broker.currentPrompt()
        XCTAssertNil(noPrompt)
    }

    func testOnlyEnabledPredicateResumesAndKeepsTargetReserved() async throws {
        let reservations = TargetReservationStore()
        let broker = HumanHandoffBroker(reservations: reservations)
        let id = try await admit(broker).operationId
        let executor = enterWait(broker, id: id, hasPredicate: true)
        let prompt = try await waitForPrompt(broker, id: id)
        let stale = await broker.resolveByPredicate(handoffId: id, generation: prompt.generation - 1, matchedCondition: "title")
        let matched = await broker.resolveByPredicate(handoffId: id, generation: prompt.generation, matchedCondition: "title")
        XCTAssertFalse(stale)
        XCTAssertTrue(matched)
        let event = await executor.value
        XCTAssertEqual(event, .autoResumed(matchedCondition: "title"))
        XCTAssertTrue(reservations.isReserved(key: Self.key))

        let second = enterWait(broker, id: id)
        let nextPrompt = try await waitForPrompt(broker, id: id)
        let disabled = await broker.resolveByPredicate(
            handoffId: id, generation: nextPrompt.generation, matchedCondition: "title"
        )
        XCTAssertFalse(disabled)
        let cancelled = await broker.cancelFromUI(handoffId: id, generation: nextPrompt.generation, reason: "Not needed.")
        XCTAssertTrue(cancelled)
        let cancelledEvent = await second.value
        XCTAssertEqual(cancelledEvent, .cancelled(reason: "Not needed.", isPolicyBlock: false))
        XCTAssertFalse(reservations.isReserved(key: Self.key))
    }

    func testTerminalRetentionEvictsResultsAndTheirReplayKeys() async throws {
        let clock = TestClock()
        let broker = HumanHandoffBroker(now: { clock.now }, terminalRetentionSeconds: 10, maxRetainedTerminalResults: 1)
        let first = try await admit(broker).operationId
        let second = try await admit(broker, request: "another").operationId
        await complete(broker, id: first)
        await complete(broker, id: second)

        let evicted = await broker.status(handoffId: first, callerScope: "client", correlationRequestId: "status")
        guard case .notFound = evicted else { return XCTFail("The oldest terminal must be evicted at capacity.") }
        let readmitted = try await admit(broker, fingerprint: "new payload")
        XCTAssertFalse(readmitted.isDeduplicatedReplay)

        clock.advance(by: 10)
        let expired = await broker.status(handoffId: second, callerScope: "client", correlationRequestId: "status")
        guard case .notFound = expired else { return XCTFail("A terminal cannot be read after its retention deadline.") }
    }

    private func admit(
        _ broker: HumanHandoffBroker, scope: String = "client", request: String = "request",
        fingerprint: String = "payload", taskId: String? = "task",
        target: HumanHandoffTargetIdentity = HumanHandoffBrokerTests.target, timeoutMs: Int = 5_000
    ) async throws -> HumanHandoffAdmission {
        try await broker.admitOperation(
            callerScope: scope, requestId: request, payloadFingerprint: fingerprint, taskId: taskId,
            agentName: "Agent", reason: "User input required.", title: "User input", target: target, timeoutMs: timeoutMs
        )
    }

    private func enterWait(
        _ broker: HumanHandoffBroker, id: String,
        target: HumanHandoffTargetIdentity = HumanHandoffBrokerTests.target,
        key: TargetReservationKey = HumanHandoffBrokerTests.key,
        hasPredicate: Bool = false, deadline: Date? = nil
    ) -> Task<HumanHandoffResumeEvent, Never> {
        Task {
            await broker.enterWaitingForHuman(
                operationId: id, reason: "Review this document.", title: "Your turn", target: target,
                reservationKey: key, linkedNativeKey: nil, hasAutoResumePredicate: hasPredicate, deadline: deadline
            )
        }
    }

    private func waitForPrompt(
        _ broker: HumanHandoffBroker, id: String, waitingBehind: Int = 0,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> HumanHandoffPrompt {
        for _ in 0..<1_000 {
            if let prompt = await broker.currentPrompt(), prompt.id == id, prompt.waitingBehind == waitingBehind {
                return prompt
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        return try XCTUnwrap(nil as HumanHandoffPrompt?, "No prompt for \(id).", file: file, line: line)
    }

    private func slice(_ broker: HumanHandoffBroker, id: String, correlation: String) -> Task<HumanHandoffWaitResult, Never> {
        Task {
            await broker.awaitSlice(
                handoffId: id, callerScope: "client", sliceDeadline: Date().addingTimeInterval(2),
                correlationRequestId: correlation
            )
        }
    }

    private func clickContext(_ prompt: HumanHandoffPrompt, button: String) -> ApprovalInputCheck.PhysicalClickContext {
        .init(promptId: prompt.id, generation: prompt.generation, buttonId: button,
              frame: CGRect(x: 20, y: 30, width: 60, height: 24))
    }

    private func boundClick(_ prompt: HumanHandoffPrompt, button: String) throws -> ApprovalInputCheck.BoundPhysicalClick {
        let context = clickContext(prompt, button: button)
        return try XCTUnwrap(verifyClick(down: context, up: context))
    }

    private func verifyClick(
        down: ApprovalInputCheck.PhysicalClickContext, up: ApprovalInputCheck.PhysicalClickContext, sourcePid: Int64 = 0
    ) -> ApprovalInputCheck.BoundPhysicalClick? {
        ApprovalInputCheck.verifyBoundTiming(
            sourcePid: sourcePid, downTime: 2, upTime: 2.1, armedAt: 1.75, downContext: down, upContext: up
        )
    }

    @discardableResult
    private func complete(_ broker: HumanHandoffBroker, id: String) async -> HumanHandoffResult {
        let result = HumanHandoffResult(
            handoffId: id, status: .completed, reason: "User input required.", target: Self.target.targetDisplayName,
            elapsedMs: 500, remainingMs: 0, userFocusedTarget: true
        )
        await broker.completeOperation(
            handoffId: id, kind: .completed, result: result,
            response: RPCResponse(id: "original", ok: true, serverLatencyMs: 500, pong: "original result")
        )
        return result
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSinceReferenceDate: 1_000)

        var now: Date { lock.withLock { date } }

        func advance(by interval: TimeInterval) {
            lock.withLock { date = date.addingTimeInterval(interval) }
        }
    }

    private final class PromptObserver: @unchecked Sendable {
        private let lock = NSLock()
        private var prompt: HumanHandoffPrompt?

        var last: HumanHandoffPrompt? { lock.withLock { prompt } }

        func record(_ prompt: HumanHandoffPrompt?) {
            lock.withLock { self.prompt = prompt }
        }
    }
}
