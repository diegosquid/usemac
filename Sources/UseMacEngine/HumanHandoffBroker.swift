import Foundation
import UseMacProtocol

public enum HumanHandoffDecision: String, Sendable {
    case takeOver = "take_over"
    case `continue`
    case cancel
}

public enum HumanHandoffTerminalKind: String, Equatable, Sendable {
    case completed
    case autoResumed = "auto_resumed"
    case cancelled
    case timedOut = "timed_out"
    case policyBlocked = "policy_blocked"
    case failed
}

public struct HumanHandoffAdmission: Equatable, Sendable {
    public let operationId: String
    public let isDeduplicatedReplay: Bool
    public let generation: UInt64
}

public enum HumanHandoffAdmissionError: Error, Equatable, Sendable {
    case capacityExceeded(limit: Int)
    case duplicateRequestIdPayloadMismatch
}

public enum HumanHandoffWaitResult: Sendable {
    case pending(HumanHandoffResult)
    case terminal(kind: HumanHandoffTerminalKind, result: HumanHandoffResult, response: RPCResponse?)
    case notFound
    case scopeMismatch
}

public enum HumanHandoffResumeEvent: Equatable, Sendable {
    case continuedByUser(click: ApprovalInputCheck.PhysicalClick)
    /// Done in the pill of the handoff's own tab (a trusted pointer click there, checked by the extension).
    case continuedInTab
    case autoResumed(matchedCondition: String)
    case cancelled(reason: String, isPolicyBlock: Bool)
    case timedOut
}

/// Owns the operation independently of any RPC transport waiting for its result.
public actor HumanHandoffBroker {
    private struct RequestKey: Hashable {
        let callerScope: String
        let requestId: String
    }

    private struct Identity {
        let requestKey: RequestKey
        let payloadFingerprint: String
        var generation: UInt64 = 0
    }

    private struct Waiter {
        let correlationRequestId: String
        let continuation: CheckedContinuation<HumanHandoffWaitResult, Never>
        let timer: Task<Void, Never>
    }

    private struct HumanWait {
        var prompt: HumanHandoffPrompt
        let continuation: CheckedContinuation<HumanHandoffResumeEvent, Never>
        let timer: Task<Void, Never>
    }

    private struct Operation {
        var identity: Identity
        let taskId: String?
        let agentName: String?
        let startedAt: Date
        let deadline: Date
        var reason: String
        var title: String?
        var target: HumanHandoffTargetIdentity
        var matchedCondition: String?
        var humanWait: HumanWait?
        var waiters: [UUID: Waiter] = [:]

        var targetKey: TargetReservationKey? {
            switch target.kind {
            case .native:
                guard let pid = target.pid else { return nil }
                return .native(pid: pid, windowId: target.windowId)
            case .browser:
                guard let instanceId = target.extensionInstanceId, let tabId = target.browserTabId else { return nil }
                return .browser(extensionInstanceId: instanceId, tabId: tabId)
            }
        }
    }

    private struct Terminal {
        let identity: Identity
        let kind: HumanHandoffTerminalKind
        let result: HumanHandoffResult
        let response: RPCResponse?
        let finishedAt: Date

        func reply(correlationRequestId: String) -> HumanHandoffWaitResult {
            var correlated = response
            correlated?.id = correlationRequestId
            return .terminal(kind: kind, result: result, response: correlated)
        }

        // An executor may reach its human step after an external cancellation already won.
        var resumeEvent: HumanHandoffResumeEvent {
            if kind == .timedOut { return .timedOut }
            return .cancelled(reason: result.message ?? "The handoff has ended.", isPolicyBlock: kind == .policyBlocked)
        }
    }

    private let now: @Sendable () -> Date
    private let reservations: TargetReservationStore
    private let terminalRetentionSeconds: TimeInterval
    private let maxActiveOperations: Int
    private let maxRetainedTerminalResults: Int
    private static let sliceDeadlineTolerance: TimeInterval = 0.25
    private static let terminalGrace: TimeInterval = 1
    private var operations: [String: Operation] = [:]
    private var requestIds: [RequestKey: String] = [:]
    private var promptQueue: [String] = []
    private var retainedTerminals: [String: Terminal] = [:]
    private var terminalOrder: [String] = []
    private var onPromptChanged: (@Sendable (HumanHandoffPrompt?) -> Void)?

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        reservations: TargetReservationStore = TargetReservationStore(),
        terminalRetentionSeconds: TimeInterval = HumanHandoffTiming.terminalRetentionSeconds,
        maxActiveOperations: Int = HumanHandoffTiming.maxActiveOperations,
        maxRetainedTerminalResults: Int = HumanHandoffTiming.maxRetainedTerminalResults
    ) {
        self.now = now
        self.reservations = reservations
        self.terminalRetentionSeconds = max(0, terminalRetentionSeconds)
        self.maxActiveOperations = max(0, maxActiveOperations)
        self.maxRetainedTerminalResults = max(0, maxRetainedTerminalResults)
    }

    public func admitOperation(
        callerScope: String,
        requestId: String,
        payloadFingerprint: String,
        taskId: String?,
        agentName: String?,
        reason: String,
        title: String?,
        target: HumanHandoffTargetIdentity,
        timeoutMs: Int
    ) throws -> HumanHandoffAdmission {
        let timestamp = now()
        pruneTerminals(at: timestamp)
        let key = RequestKey(callerScope: callerScope, requestId: requestId)
        if let id = requestIds[key], let identity = operations[id]?.identity ?? retainedTerminals[id]?.identity {
            guard identity.payloadFingerprint == payloadFingerprint else {
                throw HumanHandoffAdmissionError.duplicateRequestIdPayloadMismatch
            }
            return HumanHandoffAdmission(operationId: id, isDeduplicatedReplay: true, generation: identity.generation)
        }
        guard operations.count < maxActiveOperations else {
            throw HumanHandoffAdmissionError.capacityExceeded(limit: maxActiveOperations)
        }
        var id: String
        repeat {
            id = "hnd-" + UUID().uuidString.prefix(8).lowercased()
        } while operations[id] != nil || retainedTerminals[id] != nil

        operations[id] = Operation(
            identity: Identity(requestKey: key, payloadFingerprint: payloadFingerprint),
            taskId: taskId, agentName: agentName, startedAt: timestamp,
            deadline: timestamp.addingTimeInterval(Double(timeoutMs) / 1_000),
            reason: reason, title: title, target: target
        )
        requestIds[key] = id
        return HumanHandoffAdmission(operationId: id, isDeduplicatedReplay: false, generation: 0)
    }

    /// Waits on behalf of the daemon's executor, not on behalf of an RPC waiter.
    public func enterWaitingForHuman(
        operationId: String,
        reason: String,
        title: String,
        target: HumanHandoffTargetIdentity,
        reservationKey: TargetReservationKey,
        linkedNativeKey: TargetReservationKey?,
        hasAutoResumePredicate: Bool,
        deadline: Date?
    ) async -> HumanHandoffResumeEvent {
        guard var operation = operations[operationId] else {
            return retainedTerminals[operationId]?.resumeEvent
                ?? .cancelled(reason: "The handoff is no longer active.", isPolicyBlock: false)
        }
        guard operation.humanWait == nil else {
            return .cancelled(reason: "The handoff is already waiting for the user.", isPolicyBlock: false)
        }
        let timestamp = now()
        let waitDeadline = min(deadline ?? operation.deadline, operation.deadline)
        let delay = waitDeadline.timeIntervalSince(timestamp)
        operation.reason = reason
        operation.title = title
        operation.target = target
        operation.matchedCondition = nil
        guard delay > 0 else {
            operations[operationId] = operation
            timeOut(handoffId: operationId)
            return .timedOut
        }

        let reservation = TargetReservation(
            operationId: operationId, primaryKey: reservationKey, linkedNativeKey: linkedNativeKey,
            taskId: operation.taskId, label: target.targetDisplayName, reservedAt: timestamp
        )
        if let conflict = reservations.reserve(reservation) {
            return .cancelled(reason: "\(conflict.label) is reserved for another handoff.", isPolicyBlock: false)
        }

        operation.identity.generation += 1
        let generation = operation.identity.generation
        let prompt = HumanHandoffPrompt(
            id: operationId, generation: generation, title: title, reason: reason, target: target,
            taskId: operation.taskId, agentName: operation.agentName, createdAt: timestamp, deadline: waitDeadline,
            waitingBehind: 0, userTookOver: false, hasAutoResumePredicate: hasAutoResumePredicate
        )
        let fireAt = ContinuousClock.now + .seconds(delay)
        return await withCheckedContinuation { continuation in
            let timer = Task { [weak self] in
                do { try await Task.sleep(until: fireAt, clock: .continuous) } catch { return }
                await self?.expireWait(handoffId: operationId, generation: generation)
            }
            operation.humanWait = HumanWait(prompt: prompt, continuation: continuation, timer: timer)
            operations[operationId] = operation
            promptQueue.append(operationId)
            notifyPromptChanged()
        }
    }

    @discardableResult
    public func decide(
        handoffId: String,
        generation: UInt64,
        decision: HumanHandoffDecision,
        click: ApprovalInputCheck.BoundPhysicalClick
    ) -> Bool {
        guard click.context.promptId == handoffId, click.context.generation == generation,
              click.context.buttonId == decision.rawValue,
              promptQueue.first == handoffId, let prompt = livePrompt(handoffId, generation: generation)
        else { return false }

        switch decision {
        case .takeOver:
            if !prompt.userTookOver {
                operations[handoffId]?.humanWait?.prompt.userTookOver = true
                notifyPromptChanged()
            }
        case .continue:
            resume(handoffId: handoffId, event: .continuedByUser(click: click.click))
        case .cancel:
            return cancelOperation(handoffId: handoffId, callerScope: nil, reason: "Cancelled by user.", isPolicyBlock: false)
        }
        return true
    }

    /// Done or Cancel from the pill inside the handoff's own Chrome tab. Only the prompt the user is looking at
    /// (first in the queue), only that tab and extension instance; Take over has no meaning there.
    @discardableResult
    public func decideFromTab(instanceId: String, tabId: Int, decision: HumanHandoffDecision) -> Bool {
        guard let handoffId = promptQueue.first, let operation = operations[handoffId],
              let prompt = livePrompt(handoffId, generation: operation.humanWait?.prompt.generation ?? 0),
              prompt.target.kind == .browser, prompt.target.browserTabId == tabId,
              prompt.target.extensionInstanceId == instanceId
        else { return false }
        switch decision {
        case .continue:
            resume(handoffId: handoffId, event: .continuedInTab)
            return true
        case .cancel:
            return cancelOperation(handoffId: handoffId, callerScope: nil, reason: "Cancelled by user in the tab.", isPolicyBlock: false)
        case .takeOver:
            return false
        }
    }

    @discardableResult
    public func cancelFromUI(handoffId: String, generation: UInt64, reason: String) -> Bool {
        guard promptQueue.first == handoffId, livePrompt(handoffId, generation: generation) != nil else { return false }
        return cancelOperation(handoffId: handoffId, callerScope: nil, reason: reason, isPolicyBlock: false)
    }

    @discardableResult
    public func resolveByPredicate(handoffId: String, generation: UInt64, matchedCondition: String) -> Bool {
        guard livePrompt(handoffId, generation: generation)?.hasAutoResumePredicate == true else { return false }
        operations[handoffId]?.matchedCondition = matchedCondition
        resume(handoffId: handoffId, event: .autoResumed(matchedCondition: matchedCondition))
        return true
    }

    /// Cancelling the task that makes this call detaches only its own continuation.
    public func awaitSlice(
        handoffId: String,
        callerScope: String,
        sliceDeadline: Date,
        correlationRequestId: String
    ) async -> HumanHandoffWaitResult {
        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let current = status(handoffId: handoffId, callerScope: callerScope, correlationRequestId: correlationRequestId)
                guard case .pending(var result) = current else {
                    continuation.resume(returning: current)
                    return
                }
                // A slice that ends with the handoff itself must not race its timeout: give the terminal
                // result a grace second to land, so the caller sees timed_out instead of a stale pending.
                var effectiveDeadline = sliceDeadline
                if let operationDeadline = operations[handoffId]?.deadline,
                   sliceDeadline >= operationDeadline.addingTimeInterval(-Self.sliceDeadlineTolerance) {
                    effectiveDeadline = operationDeadline.addingTimeInterval(Self.terminalGrace)
                }
                let delay = effectiveDeadline.timeIntervalSince(now())
                guard delay > 0, !Task.isCancelled else {
                    result.status = .pending
                    continuation.resume(returning: .pending(result))
                    return
                }
                let fireAt = ContinuousClock.now + .seconds(delay)
                let timer = Task { [weak self] in
                    do { try await Task.sleep(until: fireAt, clock: .continuous) } catch { return }
                    await self?.detachWaiter(handoffId: handoffId, waiterId: waiterId)
                }
                operations[handoffId]?.waiters[waiterId] = Waiter(
                    correlationRequestId: correlationRequestId, continuation: continuation, timer: timer
                )
            }
        } onCancel: {
            Task { await self.detachWaiter(handoffId: handoffId, waiterId: waiterId) }
        }
    }

    public func status(handoffId: String, callerScope: String, correlationRequestId: String) -> HumanHandoffWaitResult {
        let timestamp = now()
        pruneTerminals(at: timestamp)
        if let operation = operations[handoffId] {
            guard operation.identity.requestKey.callerScope == callerScope else { return .scopeMismatch }
            if let prompt = operation.humanWait?.prompt, timestamp >= prompt.deadline {
                return timeOut(handoffId: handoffId)?.reply(correlationRequestId: correlationRequestId) ?? .notFound
            }
            let phase: HumanHandoffStatus = operation.humanWait == nil ? .running : .waitingForHuman
            return .pending(makeResult(id: handoffId, operation: operation, status: phase, at: timestamp))
        }
        guard let terminal = retainedTerminals[handoffId] else { return .notFound }
        guard terminal.identity.requestKey.callerScope == callerScope else { return .scopeMismatch }
        return terminal.reply(correlationRequestId: correlationRequestId)
    }

    public func completeOperation(
        handoffId: String,
        kind: HumanHandoffTerminalKind,
        result: HumanHandoffResult,
        response: RPCResponse?
    ) {
        finish(handoffId: handoffId, kind: kind, result: result, response: response)
    }

    @discardableResult
    public func cancelOperation(handoffId: String, callerScope: String?, reason: String, isPolicyBlock: Bool) -> Bool {
        guard let operation = operations[handoffId],
              callerScope == nil || operation.identity.requestKey.callerScope == callerScope else { return false }
        let kind: HumanHandoffTerminalKind = isPolicyBlock ? .policyBlocked : .cancelled
        let result = makeResult(id: handoffId, operation: operation, status: .cancelled, at: now(), message: reason)
        finish(handoffId: handoffId, kind: kind, result: result, response: nil)
        return true
    }

    public func cancelAll(reason: String, isPolicyBlock: Bool) {
        cancelOperations(ids: Array(operations.keys), reason: reason, isPolicyBlock: isPolicyBlock)
    }

    public func cancelOperations(forTaskId taskId: String, reason: String) {
        let ids = operations.compactMap { $0.value.taskId == taskId ? $0.key : nil }
        cancelOperations(ids: ids, reason: reason, isPolicyBlock: false)
    }

    public func cancelOperations(matchingTarget key: TargetReservationKey, reason: String) {
        var ids = Set(reservations.operationIds(matching: key))
        for (id, operation) in operations where operation.targetKey?.overlaps(key) == true {
            ids.insert(id)
        }
        cancelOperations(ids: ids.filter { operations[$0] != nil }, reason: reason, isPolicyBlock: false)
    }

    public func currentPrompt() -> HumanHandoffPrompt? {
        guard let head = promptQueue.first, var prompt = operations[head]?.humanWait?.prompt else { return nil }
        prompt.waitingBehind = promptQueue.count - 1
        return prompt
    }

    public func setOnPromptChanged(_ handler: (@Sendable (HumanHandoffPrompt?) -> Void)?) {
        onPromptChanged = handler
        notifyPromptChanged()
    }

    private func notifyPromptChanged() {
        onPromptChanged?(currentPrompt())
    }

    private func livePrompt(_ handoffId: String, generation: UInt64) -> HumanHandoffPrompt? {
        guard let prompt = operations[handoffId]?.humanWait?.prompt, prompt.generation == generation else { return nil }
        guard now() < prompt.deadline else {
            timeOut(handoffId: handoffId)
            return nil
        }
        return prompt
    }

    private func expireWait(handoffId: String, generation: UInt64) {
        guard operations[handoffId]?.humanWait?.prompt.generation == generation else { return }
        timeOut(handoffId: handoffId)
    }

    @discardableResult
    private func timeOut(handoffId: String) -> Terminal? {
        guard let operation = operations[handoffId] else { return nil }
        let result = makeResult(
            id: handoffId, operation: operation, status: .timedOut, at: now(),
            message: "The handoff expired before it was resumed."
        )
        return finish(handoffId: handoffId, kind: .timedOut, result: result, response: nil)
    }

    private func resume(handoffId: String, event: HumanHandoffResumeEvent) {
        guard let wait = operations[handoffId]?.humanWait else { return }
        operations[handoffId]?.humanWait = nil
        promptQueue.removeAll { $0 == handoffId }
        wait.timer.cancel()
        notifyPromptChanged()
        wait.continuation.resume(returning: event)
    }

    private func detachWaiter(handoffId: String, waiterId: UUID) {
        guard let operation = operations[handoffId], let waiter = operation.waiters[waiterId] else { return }
        operations[handoffId]?.waiters.removeValue(forKey: waiterId)
        waiter.timer.cancel()
        let result = makeResult(id: handoffId, operation: operation, status: .pending, at: now())
        waiter.continuation.resume(returning: .pending(result))
    }

    private func cancelOperations(ids: [String], reason: String, isPolicyBlock: Bool) {
        guard !ids.isEmpty else { return }
        let timestamp = now()
        let kind: HumanHandoffTerminalKind = isPolicyBlock ? .policyBlocked : .cancelled
        for id in ids {
            guard let operation = operations[id] else { continue }
            let result = makeResult(id: id, operation: operation, status: .cancelled, at: timestamp, message: reason)
            finish(handoffId: id, kind: kind, result: result, response: nil, notify: false)
        }
        notifyPromptChanged()
    }

    @discardableResult
    private func finish(
        handoffId: String,
        kind: HumanHandoffTerminalKind,
        result: HumanHandoffResult,
        response: RPCResponse?,
        notify: Bool = true
    ) -> Terminal? {
        guard let operation = operations.removeValue(forKey: handoffId) else { return nil }
        let terminal = Terminal(identity: operation.identity, kind: kind, result: result, response: response, finishedAt: now())
        reservations.release(operationId: handoffId)
        promptQueue.removeAll { $0 == handoffId }
        retainedTerminals[handoffId] = terminal
        terminalOrder.append(handoffId)
        pruneTerminals(at: terminal.finishedAt)
        if notify { notifyPromptChanged() }
        if let wait = operation.humanWait {
            wait.timer.cancel()
            wait.continuation.resume(returning: terminal.resumeEvent)
        }
        for waiter in operation.waiters.values {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: terminal.reply(correlationRequestId: waiter.correlationRequestId))
        }
        return terminal
    }

    private func pruneTerminals(at timestamp: Date) {
        terminalOrder.removeAll { id in
            guard let terminal = retainedTerminals[id],
                  timestamp.timeIntervalSince(terminal.finishedAt) >= terminalRetentionSeconds else { return false }
            retainedTerminals.removeValue(forKey: id)
            requestIds.removeValue(forKey: terminal.identity.requestKey)
            return true
        }
        let overflow = terminalOrder.count - maxRetainedTerminalResults
        guard overflow > 0 else { return }
        for id in terminalOrder.prefix(overflow) {
            if let terminal = retainedTerminals.removeValue(forKey: id) {
                requestIds.removeValue(forKey: terminal.identity.requestKey)
            }
        }
        terminalOrder.removeFirst(overflow)
    }

    private func makeResult(
        id: String, operation: Operation, status: HumanHandoffStatus, at timestamp: Date, message: String? = nil
    ) -> HumanHandoffResult {
        let deadline = operation.humanWait?.prompt.deadline ?? operation.deadline
        return HumanHandoffResult(
            handoffId: id, status: status, reason: operation.reason, title: operation.title,
            target: operation.target.targetDisplayName, appPid: operation.target.pid, windowId: operation.target.windowId,
            browserProfile: operation.target.browserProfile, browserTabId: operation.target.browserTabId,
            elapsedMs: milliseconds(timestamp.timeIntervalSince(operation.startedAt)),
            remainingMs: status.isTerminal ? 0 : milliseconds(deadline.timeIntervalSince(timestamp)),
            matchedCondition: operation.matchedCondition, userFocusedTarget: false, message: message
        )
    }

    private func milliseconds(_ interval: TimeInterval) -> Int {
        guard interval > 0 else { return 0 }
        return Int(exactly: (interval * 1_000).rounded()) ?? Int.max
    }
}
