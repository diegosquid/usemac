import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import UseMacProtocol

/// Synchronous invalidation closes the gap between a local stop/target-loss event and the broker processing it.
final class HandoffExecution: @unchecked Sendable {
    let callerScope: String
    let requestId: String
    private let lock = NSLock()
    private var invalidation: RPCErrorPayload?
    private var targetKeys: [TargetReservationKey] = []
    private var worker: Task<Void, Never>?
    private var owningTask: String?
    private var createdTask: String?
    private var nativeApp: AppDescriptor?
    private var terminal: RPCResponse?
    private var finishedAt: Date?
    private var waiters: [UUID: AsyncStream<RPCResponse>.Continuation] = [:]

    init(callerScope: String, requestId: String) {
        self.callerScope = callerScope
        self.requestId = requestId
    }

    var failure: RPCErrorPayload? { lock.withLock { invalidation } }
    var taskId: String? { lock.withLock { owningTask } }
    var inlineTaskId: String? { lock.withLock { createdTask } }
    var lastNativeApp: AppDescriptor? { lock.withLock { nativeApp } }
    var completionDate: Date? { lock.withLock { finishedAt } }

    func setTask(_ taskId: String?, createdInline: Bool = false) {
        lock.withLock {
            owningTask = taskId
            if createdInline { createdTask = taskId }
        }
    }
    func recordNativeApp(_ app: AppDescriptor) { lock.withLock { nativeApp = app } }
    func setTargets(_ keys: [TargetReservationKey]) { lock.withLock { targetKeys = keys } }
    func matches(_ key: TargetReservationKey) -> Bool { lock.withLock { targetKeys.contains(where: key.overlaps) } }

    func attachWorker(_ task: Task<Void, Never>) {
        let stopped = lock.withLock {
            if terminal == nil { worker = task }
            return invalidation != nil
        }
        if stopped { task.cancel() }
    }

    func invalidate(_ failure: RPCErrorPayload) {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard terminal == nil else { return nil }
            if invalidation == nil || failure.code == "POLICY_BLOCKED" { invalidation = failure }
            return worker
        }
        task?.cancel()
    }

    func publish(_ response: RPCResponse) {
        let subscribers = lock.withLock {
            terminal = response
            worker = nil
            finishedAt = Date()
            let subscribers = Array(waiters.values)
            waiters.removeAll()
            return subscribers
        }
        for subscriber in subscribers {
            subscriber.yield(response)
            subscriber.finish()
        }
    }

    func response(until deadline: Date) async -> RPCResponse? {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RPCResponse>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let existing = lock.withLock {
            if terminal == nil { waiters[id] = continuation }
            return terminal
        }
        if let existing { return existing }
        let timer = Task {
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            continuation.finish()
        }
        defer {
            timer.cancel()
            lock.withLock { _ = waiters.removeValue(forKey: id) }
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}

final class HandoffExecutions: @unchecked Sendable {
    private let lock = NSLock()
    private var executions: [String: HandoffExecution] = [:]

    func install(_ execution: HandoffExecution, id: String) {
        lock.withLock {
            executions = executions.filter {
                $0.value.completionDate.map { Date().timeIntervalSince($0) < HumanHandoffTiming.terminalRetentionSeconds } != false
            }
            let completed = executions.compactMap { id, execution in execution.completionDate.map { (id, $0) } }
                .sorted { $0.1 < $1.1 }
            for (oldId, _) in completed.prefix(max(0, completed.count - HumanHandoffTiming.maxRetainedTerminalResults + 1)) {
                executions.removeValue(forKey: oldId)
            }
            executions[id] = execution
        }
    }

    func get(_ id: String) -> HandoffExecution? { lock.withLock { executions[id] } }

    func ownsRequest(scope: String, requestId: String) -> Bool {
        lock.withLock {
            executions.values.contains {
                $0.callerScope == scope && $0.requestId == requestId &&
                    ($0.completionDate.map { Date().timeIntervalSince($0) < HumanHandoffTiming.terminalRetentionSeconds } ?? true)
            }
        }
    }

    func invalidate(where matches: (String, HandoffExecution) -> Bool, error: RPCErrorPayload) -> [String] {
        let affected = lock.withLock {
            executions.filter { $0.value.completionDate == nil && matches($0.key, $0.value) }
        }
        for execution in affected.values { execution.invalidate(error) }
        return Array(affected.keys)
    }
}

extension UseMacEngineService {
    private enum HandoffTarget: Sendable {
        case browser(tab: BrowserTabInfo, sessionId: String, instanceId: String, profile: String, native: AppDescriptor?)
        case native(AppDescriptor)

        var key: TargetReservationKey {
            switch self {
            case .browser(let tab, _, let instanceId, _, _): return .browser(extensionInstanceId: instanceId, tabId: tab.tabId)
            case .native(let app): return .native(pid: app.pid, windowId: app.windowId)
            }
        }

        var linkedNativeKey: TargetReservationKey? {
            if case .browser(_, _, _, _, let app?) = self { return .native(pid: app.pid, windowId: app.windowId) }
            return nil
        }

        var identity: HumanHandoffTargetIdentity {
            switch self {
            case .browser(let tab, _, let instanceId, let profile, let app):
                return .init(kind: .browser, appName: app?.name, bundleId: app?.bundleId, pid: app?.pid, windowId: app?.windowId,
                             windowTitle: ApprovalText.clean(tab.title, limit: 120), browserProfile: profile,
                             extensionInstanceId: instanceId, browserTabId: tab.tabId, browserUrl: AuditRedactor.redactURL(tab.url),
                             targetDisplayName: ApprovalText.clean(tab.title, limit: 80) ?? "Browser tab")
            case .native(let app):
                return .init(kind: .native, appName: app.name, bundleId: app.bundleId, pid: app.pid, windowId: app.windowId,
                             windowTitle: app.windowTitle, targetDisplayName: ApprovalText.clean(app.windowTitle, limit: 80) ?? app.name)
            }
        }
    }

    private struct HandoffRun {
        var target: HandoffTarget?
        var generation: UInt64 = 0
        var reason: String
        var title: String
        var matchedCondition: String?
        var userFocusedTarget = false
        var steps: [ActionStepResult] = []
        var dialogs: [BrowserDialogInfo] = []
        var consoleErrors: [String] = []
        var networkErrors: [String] = []
        var lastResponse: RPCResponse?
    }

    private func handoffSteps(in request: RPCRequest) -> [ActionStep] {
        switch request.method {
        case .act: return request.act?.steps ?? []
        case .browserAct: return request.browserAct?.steps ?? []
        case .browserOpen: return request.browserOpen?.steps ?? []
        default: return []
        }
    }

    private func handoffCallerScope(for request: RPCRequest, scopedTaskId: String? = nil) -> String {
        if let task = request.namedTaskId ?? scopedTaskId ?? TaskActivityContext.taskId { return "task:\(task)" }
        if let agent = TaskTabRegistry.cleanAgent(request.agent ?? request.taskStart?.agent) { return "agent:\(agent)" }
        return "anon"
    }

    func routeHandoff(_ request: RPCRequest) async -> RPCResponse? {
        let admittedAt = Date()
        let startNs = DispatchTime.now().uptimeNanoseconds
        let direct = request.method == .humanHandoff
        if direct, request.humanHandoff?.effectiveOperation != .start {
            return await handleStandaloneHandoff(request, startNs: startNs)
        }

        let steps = handoffSteps(in: request)
        let skill = request.method == .skillRun ? request.skillRun.flatMap { skillStore.get(name: $0.name) } : nil
        let skillWait = skill?.steps.first { $0.action == .waitForHuman }
        let firstWait = steps.first { $0.action == .waitForHuman } ?? skillWait
        // A replay uses its original payload, not the current file contents or the task's newly selected tab.
        let scope = handoffCallerScope(for: request)
        let priorOperation = handoffExecutions.ownsRequest(scope: scope, requestId: request.id)
        guard direct || firstWait != nil || priorOperation else { return nil }
        guard hasTrustedHandoffPresenter || priorOperation else {
            return .failure(id: request.id, code: "DAEMON_REQUIRED", message: "Human handoff requires the running UseMac.app HUD.")
        }

        let reason = ApprovalText.clean(direct ? request.humanHandoff?.reason : firstWait?.text, limit: 200)
        let title = ApprovalText.clean(request.humanHandoff?.title, limit: 48) ?? "Human input needed"
        let timeout = HumanHandoffTiming.clampedTimeoutMs(request.humanHandoff?.timeoutMs ?? firstWait?.timeoutMs)
        let deadline = admittedAt.addingTimeInterval(Double(timeout) / 1_000)
        let slice = handoffSliceDeadline(admittedAt, sliceMs: request.humanHandoff?.waitSliceMs, timeoutMs: timeout)

        var fingerprintRequest = request
        fingerprintRequest.humanHandoff?.waitSliceMs = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(fingerprintRequest) else {
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "The handoff request could not be encoded.")
        }
        let fingerprint = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        let browser = request.method == .browserAct || request.method == .browserOpen ||
            (direct && request.humanHandoff?.app == nil && request.humanHandoff?.window == nil)
        let admission: HumanHandoffAdmission
        do {
            admission = try await humanHandoffs.admitOperation(
                callerScope: scope, requestId: request.id, payloadFingerprint: fingerprint,
                taskId: request.namedTaskId, agentName: request.agent ?? request.taskStart?.agent,
                reason: reason ?? "Human input needed", title: title,
                target: .init(kind: browser ? .browser : .native, targetDisplayName: browser ? "Browser tab" : "App window"),
                timeoutMs: timeout
            )
        } catch HumanHandoffAdmissionError.duplicateRequestIdPayloadMismatch {
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "This request id already belongs to a different handoff payload.")
        } catch {
            return .failure(id: request.id, code: "TARGET_BUSY", message: "The daemon has too many active human handoffs.")
        }
        let id = admission.operationId
        if !admission.isDeduplicatedReplay {
            let execution = HandoffExecution(callerScope: scope, requestId: request.id)
            execution.setTask(request.namedTaskId)
            handoffExecutions.install(execution, id: id)
            let worker = Task { [self] in
                let timer = Task { [chromeBridge] in
                    do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
                    let error = RPCErrorPayload(code: "HANDOFF_TIMEOUT", message: "The human handoff expired.")
                    execution.invalidate(error)
                    chromeBridge.cancelHandoffCommands(operationIds: [id], error: error)
                }
                defer { timer.cancel() }
                await Self.$activeHandoffOperationId.withValue(id) {
                    await Self.$activeHandoffExecution.withValue(execution) {
                        await executeHandoff(request, savedSkill: skill, execution: execution, id: id, deadline: deadline, startNs: startNs)
                    }
                }
            }
            execution.attachWorker(worker)
        }

        let state = await humanHandoffs.awaitSlice(handoffId: id, callerScope: scope, sliceDeadline: slice, correlationRequestId: request.id)
        return await handoffReply(state, request: request, deadline: slice, startNs: startNs)
    }

    func handleStandaloneHandoff(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        guard let params = request.humanHandoff else {
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "Missing humanHandoff payload.")
        }
        if params.effectiveOperation == .start {
            if let response = await routeHandoff(request) { return response }
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "Unable to start a human handoff.")
        }
        guard let id = ApprovalText.clean(params.handoffId, limit: 80) else {
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "A handoff id is required.")
        }
        let requestedScope = handoffCallerScope(for: request)
        let execution = handoffExecutions.get(id)
        // A piggybacked task start receives its task id after admission. It can also use that id for handle operations.
        let scope = request.namedTaskId != nil && request.namedTaskId == execution?.inlineTaskId
            ? execution?.callerScope ?? requestedScope : requestedScope
        let timestamp = Date()
        let deadline = handoffSliceDeadline(timestamp, sliceMs: params.waitSliceMs,
                                            timeoutMs: HumanHandoffTiming.clampedTimeoutMs(params.timeoutMs))
        var state: HumanHandoffWaitResult
        switch params.effectiveOperation {
        case .await:
            state = await humanHandoffs.awaitSlice(handoffId: id, callerScope: scope, sliceDeadline: deadline, correlationRequestId: request.id)
        case .status:
            state = await humanHandoffs.status(handoffId: id, callerScope: scope, correlationRequestId: request.id)
        case .cancel:
            state = await humanHandoffs.status(handoffId: id, callerScope: scope, correlationRequestId: request.id)
            if case .pending = state {
                let message = "The caller cancelled the human handoff."
                let error = RPCErrorPayload(code: "HANDOFF_CANCELLED", message: message)
                execution?.invalidate(error)
                chromeBridge.cancelHandoffCommands(operationIds: [id], error: error)
                _ = await humanHandoffs.cancelOperation(handoffId: id, callerScope: scope, reason: message, isPolicyBlock: false)
                state = await humanHandoffs.status(handoffId: id, callerScope: scope, correlationRequestId: request.id)
            }
        case .start:
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "Expected a handoff handle operation.")
        }
        return await handoffReply(state, request: request, deadline: params.effectiveOperation == .status ? timestamp : deadline, startNs: startNs)
    }

    private func handoffSliceDeadline(_ start: Date, sliceMs: Int?, timeoutMs: Int) -> Date {
        start.addingTimeInterval(Double(min(max(0, sliceMs ?? timeoutMs), HumanHandoffTiming.maxTimeoutMs)) / 1_000)
    }

    private func handoffReply(_ state: HumanHandoffWaitResult, request: RPCRequest, deadline: Date, startNs: UInt64) async -> RPCResponse {
        let latency = elapsedMs(since: startNs)
        switch state {
        case .notFound, .scopeMismatch:
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "No human handoff matches this handle and caller.")
        case .pending(let result):
            return .success(id: request.id, latencyMs: latency, taskId: handoffExecutions.get(result.handoffId)?.taskId, humanHandoff: result)
        case .terminal(let kind, let result, let stored):
            if let completion = handoffExecutions.get(result.handoffId),
               var response = await completion.response(until: deadline) {
                response.id = request.id
                return response
            }
            if var stored {
                stored.id = request.id
                return stored
            }
            let code = kind == .timedOut ? "HANDOFF_TIMEOUT" : (kind == .policyBlocked ? "POLICY_BLOCKED" : "HANDOFF_CANCELLED")
            var response = RPCResponse.failure(id: request.id, code: code, message: result.message ?? "The human handoff ended.", latencyMs: latency)
            response.humanHandoff = result
            return response
        }
    }

    private func executeHandoff(_ original: RPCRequest, savedSkill: SkillRecord?, execution: HandoffExecution, id: String, deadline: Date, startNs: UInt64) async {
        var request = original
        let agent = request.taskStart?.agent ?? request.agent
        if let inline = request.taskStart, execution.failure == nil,
           killSwitch.isBlocked(forSensitiveAction: false, isMutatingAction: false) == nil {
            var params = inline
            params.agent = params.agent ?? agent
            let explicitTaskId = request.taskId
            let task = AuditRequestContext.$request.withValue(original) {
                startTaskInline(params, explicitTaskId: explicitTaskId)
            }
            execution.setTask(task, createdInline: true)
            request.taskId = task
            if request.method == .browserOpen { request.browserOpen?.taskId = task }
        }
        let scope = taskTabs.scope(request)
        let taskId = scope.taskId ?? request.namedTaskId
        execution.setTask(taskId)
        let scopedRequest = scope.request
        await TaskActivityContext.$taskId.withValue(taskId) {
            await TaskActivityContext.$agentName.withValue(taskTabs.agent(of: taskId) ?? agent) {
                await AuditRequestContext.$request.withValue(scopedRequest) {
                    await runAndFinalizeHandoff(scopedRequest, savedSkill: savedSkill, scope: scope, execution: execution, id: id, deadline: deadline, startNs: startNs)
                }
            }
        }
    }

    private func runAndFinalizeHandoff(
        _ request: RPCRequest, savedSkill: SkillRecord?, scope: TaskTabRegistry.Scope, execution: HandoffExecution,
        id: String, deadline: Date, startNs: UInt64
    ) async {
        var delegated = request
        var prepared: PreparedSkillRun?
        var refusal: RPCResponse?
        if request.method == .skillRun {
            switch prepareSkillRun(request, startNs: startNs, savedSkill: savedSkill) {
            case .failure(let error): refusal = error
            case .success(let skill):
                prepared = skill
                delegated = taskTabs.scope(skill.delegatedRequest).request
            }
        }
        let steps = handoffSteps(in: delegated)
        let firstWait = steps.first { $0.action == .waitForHuman }
        let detail = request.humanHandoff
        let reason = ApprovalText.clean(request.method == .humanHandoff ? detail?.reason : firstWait?.text, limit: 200)
        let title = ApprovalText.clean(detail?.title, limit: 48) ?? "Human input needed"
        var run = HandoffRun(reason: reason ?? "Human input needed", title: title)

        let leaseScope = taskTabs.scope(delegated)
        if refusal == nil {
            let delegateHasWait = firstWait != nil || request.method == .humanHandoff
            if !delegateHasWait || reason == nil ||
                steps.contains(where: { $0.action == .waitForHuman && !BrowserStepValidation.hasText($0.text) }) {
                refusal = .failure(id: request.id, code: "INVALID_REQUEST", message: "A human handoff requires a reason for every human wait.")
            } else if let abort = handoffAbort(execution, deadline: deadline) {
                refusal = .failure(id: request.id, code: abort.code, message: abort.message)
            } else if delegated.method != .act, let invalid = BrowserStepValidation.invalidStepMessage(in: steps) {
                refusal = .failure(id: request.id, code: "INVALID_REQUEST", message: invalid)
            } else if let invalid = BrowserStepValidation.invalidEmulationMessage(delegated.browserAct?.emulation ?? delegated.browserOpen?.emulation) {
                refusal = .failure(id: request.id, code: "INVALID_ARGUMENT", message: invalid)
            } else if let conflict = await handoffReservationRefusal(for: delegated, startNs: startNs) {
                refusal = conflict
            } else if let busy = await acquireLeaseOrBusy(leaseScope) {
                refusal = targetBusyResponse(request: delegated, busy: busy)
            }
        }

        var response: RPCResponse
        if let refusal {
            response = refusal
        } else if request.method == .humanHandoff, let detail {
            let wait = ActionStep(action: .waitForHuman, app: detail.app, selector: detail.selector, text: reason,
                                  match: detail.match, timeoutMs: detail.timeoutMs, expectText: detail.expectText,
                                  expectUrl: detail.expectUrl, expectTitle: detail.expectTitle)
            response = await executeHandoffBatch(delegated, steps: [wait], run: &run, execution: execution, id: id, deadline: deadline, startNs: startNs)
        } else {
            response = await executeHandoffBatch(delegated, steps: steps, run: &run, execution: execution, id: id, deadline: deadline, startNs: startNs)
        }

        if let abort = execution.failure {
            response = .failure(id: request.id, code: abort.code, message: abort.message)
        }
        if let prepared {
            response = finalizeSkillRun(request: request, prepared: prepared, execResp: response, startNs: startNs)
        }
        taskTabs.record(prepared == nil ? scope : leaseScope, response: response)
        let taskId = execution.taskId
        if let inline = request.taskComplete {
            let completion = completeTaskInline(inline, taskId: inline.taskId ?? taskId,
                                                fallbackTabId: response.browserTabId ?? run.target?.identity.browserTabId ?? request.namedTabId,
                                                fallbackProfile: run.target?.identity.browserProfile ?? request.namedProfile,
                                                success: response.ok && response.actionResult?.success != false)
            response.taskSummary = completion.summary
            response.taskId = completion.taskId ?? taskId
        } else if response.taskId == nil {
            response.taskId = taskId
        }

        let kind: HumanHandoffTerminalKind
        let status: HumanHandoffStatus
        switch response.error?.code {
        case "HANDOFF_CANCELLED": (kind, status) = (.cancelled, .cancelled)
        case "HANDOFF_TIMEOUT": (kind, status) = (.timedOut, .timedOut)
        case "POLICY_BLOCKED": (kind, status) = (.policyBlocked, .cancelled)
        case nil where run.matchedCondition != nil: (kind, status) = (.autoResumed, .autoResumed)
        case nil: (kind, status) = (.completed, .completed)
        default: (kind, status) = (.failed, .completed)
        }

        let target = run.target?.identity
        let result = HumanHandoffResult(
            handoffId: id, status: status, reason: run.reason, title: run.title,
            target: target?.targetDisplayName ?? "Human handoff", appPid: target?.pid, windowId: target?.windowId,
            browserProfile: target?.browserProfile, browserTabId: target?.browserTabId,
            elapsedMs: Int(elapsedMs(since: startNs)), remainingMs: 0, matchedCondition: run.matchedCondition,
            userFocusedTarget: run.userFocusedTarget, snapshot: response.snapshot, actionResult: response.actionResult,
            skillRun: response.skillResult, message: response.error?.message
        )
        response.humanHandoff = result
        response.serverLatencyMs = elapsedMs(since: startNs)
        let success = response.ok && response.actionResult?.success != false
        let auditId = appendAudit(method: request.method.rawValue, targetApp: target?.appName ?? target?.browserProfile,
                                  summary: "Human handoff: \(kind.rawValue)", latencyMs: response.serverLatencyMs,
                                  success: success, taskId: taskId)
        if success, request.method != .humanHandoff {
            recordSessionTrace(auditId: auditId, method: request.method, steps: steps, results: run.steps,
                               app: execution.lastNativeApp, profile: target?.browserProfile ?? delegated.namedProfile,
                               url: response.browserUrl, openURL: delegated.browserOpen?.url, afterHandoff: true)
        }
        problemReports.record(response, of: request, taskId: taskId)
        execution.publish(response)
        await humanHandoffs.completeOperation(handoffId: id, kind: kind, result: result, response: response)
    }

    private func executeHandoffBatch(
        _ request: RPCRequest, steps: [ActionStep], run: inout HandoffRun, execution: HandoffExecution,
        id: String, deadline: Date, startNs: UInt64
    ) async -> RPCResponse {
        let isNative = request.method == .act || (request.method == .humanHandoff &&
            (request.humanHandoff?.app != nil || request.humanHandoff?.window != nil))
        let isOpen = request.method == .browserOpen
        if let block = killSwitch.isBlocked(forSensitiveAction: steps.contains(where: isSensitiveStepForPolicy),
                                            isMutatingAction: steps.contains(where: isMutatingStepForPolicy) ||
                                                request.browserOpen?.emulation != nil || request.browserAct?.emulation != nil ||
                                                request.browserOpen?.dialogAction != nil || request.browserAct?.dialogAction != nil ||
                                                request.browserOpen?.autoDismissOverlays == true) {
            return .failure(id: request.id, code: "POLICY_BLOCKED", message: block)
        }
        if request.browserAct?.readOnly == true,
           steps.contains(where: isMutatingStepForPolicy) || request.browserAct?.emulation != nil || request.browserAct?.dialogAction != nil {
            return .failure(id: request.id, code: "POLICY_BLOCKED", message: "This browser action requested read-only mode.")
        }

        var tabId = request.namedTabId
        let profile = request.namedProfile
        let browserSession = isNative ? nil : chromeBridge.handoffSession(profileQuery: profile)
        if !isNative, browserSession == nil {
            return .failure(id: request.id, code: "INVALID_ARGUMENT", message: "No authenticated browser extension matched the handoff target.")
        }

        return await Self.$activeHandoffBrowserSessionId.withValue(browserSession?.id) {
            if let session = browserSession, !isOpen || request.fallsBackToLastTab || tabId != nil {
                if let initial = await resolveHandoffTab(tabId: tabId, sessionId: session.id, profile: session.profile) {
                    tabId = initial.tabId
                    execution.setTargets([.browser(extensionInstanceId: session.instanceId, tabId: initial.tabId)])
                    if let failure = browserHandoffPolicy(tab: initial, sessionId: session.id, requireCommittedURL: true) {
                        return .failure(id: request.id, code: failure.code, message: failure.message)
                    }
                } else if !isOpen || tabId != nil {
                    return .failure(id: request.id, code: "HANDOFF_CANCELLED", message: "The target browser tab was not found.")
                }
            }
            var cursor = 0
            var opened = false
            let stopOnError = request.act?.stopOnError ?? request.browserAct?.stopOnError ?? true
            while cursor <= steps.count {
                if let abort = handoffAbort(execution, deadline: deadline) {
                    return .failure(id: request.id, code: abort.code, message: abort.message)
                }
                let nextWait = steps.indices.dropFirst(cursor).first { steps[$0].action == .waitForHuman } ?? steps.count
                let finalSegment = nextWait == steps.count
                let segment = Array(steps[cursor..<nextWait])
                if request.method != .humanHandoff && (!segment.isEmpty || (isOpen && !opened) ||
                    (cursor == 0 && request.browserAct?.emulation != nil) || finalSegment) {
                    let segmentStart = cursor
                    let response = await runHandoffSegment(
                        request, steps: segment, tabId: tabId, profile: browserSession?.profile,
                        opening: isOpen && !opened, first: cursor == 0, final: finalSegment, target: run.target
                    )
                    opened = opened || isOpen
                    tabId = response.browserTabId ?? tabId
                    if let session = browserSession, let tabId {
                        execution.setTargets([.browser(extensionInstanceId: session.instanceId, tabId: tabId)])
                    }
                    if let abort = handoffAbort(execution, deadline: deadline) {
                        return .failure(id: request.id, code: abort.code, message: abort.message)
                    }
                    if !response.ok { return response }
                    mergeHandoffSegment(response, indexOffset: segmentStart, into: &run)
                    if let failed = response.actionResult?.stepResults.first(where: {
                        !$0.success && ["POLICY_BLOCKED", "TARGET_BLOCKED", "TARGET_BUSY", "HANDOFF_CANCELLED"].contains($0.errorCode ?? "")
                    }), let code = failed.errorCode {
                        return .failure(id: request.id, code: code, message: failed.message ?? "The action target is no longer available.")
                    }
                    if response.actionResult?.success == false && stopOnError { break }
                }
                guard !finalSegment else { break }

                let step = steps[nextWait]
                let target: HandoffTarget
                if let session = browserSession {
                    guard let tab = await resolveHandoffTab(tabId: tabId, sessionId: session.id, profile: session.profile) else {
                        return .failure(id: request.id, code: "HANDOFF_CANCELLED", message: "The target browser tab closed before the handoff.")
                    }
                    tabId = tab.tabId
                    target = .browser(tab: tab, sessionId: session.id, instanceId: session.instanceId,
                                      profile: session.profile, native: linkedNativeHandoffWindow(for: tab))
                } else {
                    let query = step.app ?? request.humanHandoff?.app ?? request.act?.app
                    let window = request.humanHandoff?.window ?? request.act?.window
                    guard let app = await resolveHandoffNative(query: query, window: window,
                                                                lastApp: step.app == nil ? execution.lastNativeApp : nil) else {
                        return .failure(id: request.id, code: "INVALID_ARGUMENT", message: "An exact native window is required for the human handoff.")
                    }
                    target = .native(app)
                }
                run.target = target
                run.reason = ApprovalText.clean(step.text, limit: 200) ?? run.reason
                run.generation += 1
                let waitStart = DispatchTime.now().uptimeNanoseconds
                let resumed = await waitForHuman(step, run: run, execution: execution, id: id, target: target, deadline: deadline)
                switch resumed {
                case .failure(let failure):
                    return .failure(id: request.id, code: failure.code, message: failure.message)
                case .success(let event):
                    if case .autoResumed(let condition) = event { run.matchedCondition = condition }
                    switch event {
                    case .continuedByUser, .continuedInTab:
                        run.matchedCondition = nil
                        if let pid = target.identity.pid { run.userFocusedTarget = WindowResolver.isFrontmost(pid: pid) }
                    default:
                        break
                    }
                    if case .native(let app) = target, let refreshed = confirmExactHandoffWindow(app) {
                        run.target = .native(refreshed)
                    }
                    run.steps.append(ActionStepResult(index: nextWait, action: .waitForHuman, success: true,
                                                       mechanism: "human-handoff", latencyMs: elapsedMs(since: waitStart)))
                }
                cursor = nextWait + 1
            }
            var response = run.lastResponse ?? .success(id: request.id, latencyMs: elapsedMs(since: startNs), browserTabId: tabId)
            var result = response.actionResult ?? BatchActionResult(success: true, totalLatencyMs: 0, stepResults: [])
            result.stepResults = run.steps
            result.success = run.steps.allSatisfy(\.success) && result.success
            result.totalLatencyMs = elapsedMs(since: startNs)
            result.dialogs = run.dialogs.isEmpty ? nil : run.dialogs
            result.networkErrors = run.networkErrors.isEmpty ? nil : run.networkErrors
            result.consoleErrors = run.consoleErrors.isEmpty ? nil : run.consoleErrors
            result.observation = result.observation ?? response.snapshot
            response.actionResult = result
            response.browserTabId = tabId
            return response
        }
    }

    private func runHandoffSegment(
        _ request: RPCRequest, steps: [ActionStep], tabId: Int?, profile: String?,
        opening: Bool, first: Bool, final: Bool, target: HandoffTarget?
    ) async -> RPCResponse {
        let resumed = target != nil
        let safeSteps = resumed ? steps.compactMap(Self.stepWithoutSnapshotReferences) : steps
        guard safeSteps.count == steps.count else {
            return .failure(id: request.id, code: "INVALID_ARGUMENT",
                            message: "Steps after human input need a selector or semantic match, not a previous snapshot element id.")
        }
        let delegated: RPCRequest
        var fixedApp: AppDescriptor?
        if var act = request.act {
            act.steps = safeSteps
            if !final {
                act.returnObservation = false
                act.includeScreenshot = false
                act.returnImageContent = false
                act.diffCrop = false
                act.verify = nil
            }
            if resumed {
                act.returnDiffOnly = false
                if act.observationMode != ObservationMode.none { act.observationMode = .full }
                act.expectWindowTitle = nil
                act.diffCrop = false
                if case .native(let app) = target {
                    fixedApp = app
                    act.app = app.bundleId ?? app.name
                    act.window = app.windowTitle
                }
            }
            if safeSteps.isEmpty { act.foreground = false }
            delegated = RPCRequest(id: request.id, method: .act, act: act, taskId: request.namedTaskId, agent: request.agent)
        } else if opening, var open = request.browserOpen {
            open.tabId = tabId
            open.profile = profile
            open.steps = safeSteps.isEmpty ? nil : safeSteps
            if open.autoDismissOverlays != true, !final { open.observationMode = ObservationMode.none }
            delegated = RPCRequest(id: request.id, method: .browserOpen, browserOpen: open, taskId: request.namedTaskId, agent: request.agent)
        } else {
            var act = request.browserAct ?? BrowserActParams(profile: profile, tabId: tabId, steps: [],
                                                            returnDiffOnly: request.browserOpen?.returnDiffOnly ?? false,
                                                            observationMode: request.browserOpen?.observationMode,
                                                            dialogAction: request.browserOpen?.dialogAction,
                                                            dialogPromptText: request.browserOpen?.dialogPromptText)
            act.steps = safeSteps
            act.tabId = tabId
            act.profile = profile
            if !first { act.emulation = nil }
            if !final {
                act.returnObservation = false
                act.returnImageContent = false
                act.verify = nil
            }
            if resumed {
                act.returnDiffOnly = false
                if act.observationMode != ObservationMode.none { act.observationMode = .full }
            }
            if !final || resumed { act.diffCrop = false }
            delegated = RPCRequest(id: request.id, method: .browserAct, browserAct: act, taskId: request.namedTaskId, agent: request.agent)
        }
        return await Self.$activeHandoffNativeTarget.withValue(fixedApp) {
            await handleRequest(delegated)
        }
    }

    private static func stepWithoutSnapshotReferences(_ original: ActionStep) -> ActionStep? {
        var step = original
        if SkillValidator.isEphemeralElementRef(step.elementId) {
            guard BrowserStepValidation.hasText(step.selector) || BrowserStepValidation.hasMatch(step.match) else { return nil }
            step.elementId = nil
        }
        if SkillValidator.isEphemeralElementRef(step.toElementId) {
            guard BrowserStepValidation.hasText(step.toSelector) || BrowserStepValidation.hasMatch(step.toMatch) else { return nil }
            step.toElementId = nil
        }
        if var fields = step.fields {
            for i in fields.indices where SkillValidator.isEphemeralElementRef(fields[i].elementId) {
                guard BrowserStepValidation.hasText(fields[i].selector) || BrowserStepValidation.hasMatch(fields[i].match)
                    || BrowserStepValidation.hasText(fields[i].label) else { return nil }
                fields[i].elementId = nil
            }
            step.fields = fields
        }
        return step
    }

    private func mergeHandoffSegment(_ response: RPCResponse, indexOffset: Int, into run: inout HandoffRun) {
        run.lastResponse = response
        if let result = response.actionResult {
            run.steps += result.stepResults.map {
                var indexed = $0
                indexed.index += indexOffset
                return indexed
            }
            run.dialogs += result.dialogs ?? []
            run.consoleErrors += result.consoleErrors ?? []
            run.networkErrors += result.networkErrors ?? []
        }
    }

    private func resolveHandoffTab(tabId: Int?, sessionId: String, profile: String) async -> BrowserTabInfo? {
        let listing = await chromeBridge.unfilteredTabs(profile: profile, timeoutSeconds: 1.5, sessionId: sessionId)
        guard listing.ok, let tabs = listing.tabs else { return nil }
        return ChromeExtensionBridge.commandTargetTab(requested: tabId, lastTabId: listing.tabId, in: tabs)
    }

    private func resolveHandoffNative(query: String?, window: String?, lastApp: AppDescriptor?) async -> AppDescriptor? {
        let selected: AppDescriptor
        if let lastApp {
            selected = lastApp
        } else {
            guard case .app(let app) = resolveNativeTarget(query) else { return nil }
            selected = app
        }
        let app = await withActionWindow(window, app: selected) { target in target }
        return confirmExactHandoffWindow(app)
    }

    private func linkedNativeHandoffWindow(for tab: BrowserTabInfo) -> AppDescriptor? {
        let browsers = NSWorkspace.shared.runningApplications.filter {
            NativeBrowserSiteRules.isChromiumApp(bundleId: $0.bundleIdentifier, name: $0.localizedName)
        }
        let matching: [AppDescriptor] = browsers.compactMap { app in
            let windows = WindowResolver.onScreenWindows().filter { $0.pid == app.processIdentifier }
            if tab.active, !tab.title.isEmpty,
               let window = windows.first(where: { $0.title?.hasPrefix(tab.title) == true }) {
                return AppDescriptor(pid: app.processIdentifier, name: app.localizedName ?? "Browser",
                                     bundleId: app.bundleIdentifier, windowTitle: window.title, windowId: window.windowId)
            }
            return nil
        }
        if matching.count == 1 { return matching.first }
        // If the active native window cannot be identified, reserve the browser PID, not a guessed window.
        guard browsers.count == 1, let browser = browsers.first else { return nil }
        return AppDescriptor(pid: browser.processIdentifier, name: browser.localizedName ?? "Browser",
                             bundleId: browser.bundleIdentifier)
    }

    private func handoffAbort(_ execution: HandoffExecution, deadline: Date) -> RPCErrorPayload? {
        if let failure = execution.failure { return failure }
        if let reason = killSwitch.isBlocked(forSensitiveAction: false, isMutatingAction: false) {
            return .init(code: "POLICY_BLOCKED", message: reason)
        }
        if Date() >= deadline { return .init(code: "HANDOFF_TIMEOUT", message: "The human handoff expired.") }
        return nil
    }

    private func browserHandoffPolicy(tab: BrowserTabInfo, sessionId: String, requireCommittedURL: Bool) -> RPCErrorPayload? {
        let rules = TargetRulesStore.shared.rules
        if rules.blocksBrowser || rules.blocksURL(tab.url) {
            return .init(code: "TARGET_BLOCKED", message: "The browser tab is blocked by the app and site rules.")
        }
        if requireCommittedURL,
           tab.status == "loading" || chromeBridge.isTabNavigationPending(sessionId: sessionId, tabId: tab.tabId)
            || !BrowserStepValidation.hasText(tab.url) {
            return .init(code: "TARGET_BLOCKED", message: "The browser tab's current address could not be confirmed.")
        }
        return nil
    }

    private func nativeHandoffPolicy(_ app: AppDescriptor) async -> RPCErrorPayload? {
        let rules = TargetRulesStore.shared.rules
        if rules.blocksApp(bundleId: app.bundleId) || workspaceMonitor.isUseMacProcess(pid: app.pid) {
            return .init(code: "TARGET_BLOCKED", message: "The app is blocked by the app and site rules.")
        }
        guard let current = confirmExactHandoffWindow(app) else {
            return .init(code: "HANDOFF_CANCELLED", message: "The native handoff window is no longer available.")
        }
        if let message = await NativeBrowserSiteRules.blockedMessage(for: current, rules: rules, chromeBridge: chromeBridge) {
            return .init(code: "TARGET_BLOCKED", message: message)
        }
        return nil
    }

    private func waitForHuman(
        _ step: ActionStep, run: HandoffRun, execution: HandoffExecution, id: String,
        target: HandoffTarget, deadline: Date
    ) async -> Result<HumanHandoffResumeEvent, HandoffFailure> {
        let waitDeadline = step.timeoutMs.map { min(deadline, Date().addingTimeInterval(Double(HumanHandoffTiming.clampedTimeoutMs($0)) / 1_000)) } ?? deadline
        if let abort = handoffAbort(execution, deadline: waitDeadline) { return .failure(.init(abort)) }
        switch target {
        case .browser(let tab, let session, _, _, _):
            if let failure = browserHandoffPolicy(tab: tab, sessionId: session, requireCommittedURL: true) { return .failure(.init(failure)) }
        case .native(let app):
            if let failure = await nativeHandoffPolicy(app) { return .failure(.init(failure)) }
        }

        let keys = [target.key] + [target.linkedNativeKey].compactMap { $0 }
        execution.setTargets(keys)
        if let abort = handoffAbort(execution, deadline: waitDeadline) { return .failure(.init(abort)) }
        let reservation = TargetReservation(operationId: id, primaryKey: target.key, linkedNativeKey: target.linkedNativeKey,
                                            taskId: execution.taskId, label: target.identity.targetDisplayName, reservedAt: Date())
        // Reserve before stopping captures and before the prompt can appear. The broker adopts the same reservation.
        if targetReservations.reserve(reservation) != nil {
            return .failure(.init(code: "TARGET_BUSY", message: "This target is reserved for another human handoff."))
        }
        clearHandoffCaptureState(target)
        if case .browser(let tab, _, _, let profile, _) = target {
            chromeBridge.sendTabControlHumanHandoff(tabId: tab.tabId, profileQuery: profile, title: run.title)
        }
        liveStreamer.stop()
        onOverlayEvent?(.clear)

        let detail = HumanHandoffPredicate(expectUrl: step.expectUrl, expectText: step.expectText, expectTitle: step.expectTitle,
                                           selector: step.selector, match: step.match)
        let predicate = supportedHandoffPredicate(detail, target: target)
        let watcher = Task { [self] in
            await watchHandoff(target: target, execution: execution, id: id, generation: run.generation,
                               predicate: predicate, deadline: waitDeadline)
        }
        let heartbeat = Task { [taskTabs] in
            guard let taskId = execution.taskId else { return }
            while !Task.isCancelled {
                taskTabs.touch(taskId: taskId)
                do { try await Task.sleep(for: .seconds(HumanHandoffTiming.taskHeartbeatSeconds)) } catch { return }
            }
        }
        let event = await humanHandoffs.enterWaitingForHuman(
            operationId: id, reason: run.reason, title: run.title, target: target.identity,
            reservationKey: target.key, linkedNativeKey: target.linkedNativeKey,
            hasAutoResumePredicate: predicate != nil, deadline: waitDeadline
        )
        watcher.cancel()
        heartbeat.cancel()

        let failure: RPCErrorPayload?
        switch event {
        case .cancelled(let message, let blocked):
            failure = execution.failure ?? .init(code: blocked ? "POLICY_BLOCKED" : "HANDOFF_CANCELLED", message: message)
        case .timedOut:
            failure = .init(code: "HANDOFF_TIMEOUT", message: "The human handoff expired before it was resumed.")
        case .autoResumed, .continuedByUser, .continuedInTab:
            if let abort = handoffAbort(execution, deadline: waitDeadline) {
                failure = abort
            } else {
                failure = await revalidateHandoffTarget(target)
            }
        }

        // Stop private mode on every exit. For a policy refusal also restore the stopped pill; never dispatch a
        // screenshot or any continuation step to a tab that failed the fresh rules check.
        if case .browser(let tab, _, _, let profile, _) = target {
            chromeBridge.sendTabControlHandoffEnded(tabId: tab.tabId, profileQuery: profile)
            if failure?.code == "POLICY_BLOCKED" || failure?.code == "TARGET_BLOCKED" { chromeBridge.sendTabControlStopped() }
        }
        clearHandoffCaptureState(target)
        if let failure = execution.failure ?? failure {
            return .failure(.init(failure))
        }
        return .success(event)
    }

    private struct HandoffFailure: Error {
        let code: String
        let message: String
        init(code: String, message: String) { self.code = code; self.message = message }
        init(_ error: RPCErrorPayload) { self.init(code: error.code, message: error.message) }
    }

    private func revalidateHandoffTarget(_ target: HandoffTarget) async -> RPCErrorPayload? {
        switch target {
        case .browser(let tab, let session, _, let profile, _):
            guard let current = await resolveHandoffTab(tabId: tab.tabId, sessionId: session, profile: profile) else {
                return .init(code: "HANDOFF_CANCELLED", message: "The browser tab closed during the handoff.")
            }
            return browserHandoffPolicy(tab: current, sessionId: session, requireCommittedURL: true)
        case .native(let app):
            return await nativeHandoffPolicy(app)
        }
    }

    private func supportedHandoffPredicate(_ predicate: HumanHandoffPredicate, target: HandoffTarget) -> HumanHandoffPredicate? {
        guard !predicate.isEmpty, !BrowserStepValidation.hasText(predicate.selector) else { return nil }
        let hasContentCondition = BrowserStepValidation.hasText(predicate.expectText) || BrowserStepValidation.hasMatch(predicate.match)
        switch target {
        case .browser:
            // The private-mode extension accepts tab metadata requests only, not DOM or Runtime reads.
            return hasContentCondition ? nil : predicate
        case .native(let app):
            // Chromium AX does not bind a text read atomically to the document's origin.
            let chromium = NativeBrowserSiteRules.isChromiumApp(bundleId: app.bundleId, name: app.name)
            return chromium && hasContentCondition ? nil : predicate
        }
    }

    private func watchHandoff(
        target: HandoffTarget, execution: HandoffExecution, id: String, generation: UInt64,
        predicate: HumanHandoffPredicate?, deadline: Date
    ) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(HumanHandoffTiming.predicatePollIntervalMs)) } catch { return }
            if let failure = handoffAbort(execution, deadline: deadline) {
                if failure.code == "HANDOFF_TIMEOUT" { return }
                execution.invalidate(failure)
                _ = await humanHandoffs.cancelOperation(handoffId: id, callerScope: nil, reason: failure.message,
                                                        isPolicyBlock: failure.code == "POLICY_BLOCKED")
                return
            }

            let matched: Bool
            switch target {
            case .browser(let tab, let session, _, let profile, _):
                guard let predicate else { continue }
                guard let current = await resolveHandoffTab(tabId: tab.tabId, sessionId: session, profile: profile),
                      browserHandoffPolicy(tab: current, sessionId: session, requireCommittedURL: true) == nil,
                      matchesMetadata(predicate, url: current.url, title: current.title),
                      let confirmed = await resolveHandoffTab(tabId: tab.tabId, sessionId: session, profile: profile),
                      confirmed.url == current.url, confirmed.title == current.title,
                      browserHandoffPolicy(tab: confirmed, sessionId: session, requireCommittedURL: true) == nil
                else { continue }
                matched = true
            case .native(let app):
                guard confirmExactHandoffWindow(app) != nil else {
                    let reason = "The native handoff window closed."
                    execution.invalidate(.init(code: "HANDOFF_CANCELLED", message: reason))
                    _ = await humanHandoffs.cancelOperation(handoffId: id, callerScope: nil, reason: reason, isPolicyBlock: false)
                    return
                }
                guard let predicate, await nativeHandoffPolicy(app) == nil,
                      handoffAbort(execution, deadline: deadline) == nil, !Task.isCancelled else { continue }
                matched = await nativePredicateMatches(predicate, app: app)
            }

            if matched, !Task.isCancelled, handoffAbort(execution, deadline: deadline) == nil,
               await humanHandoffs.resolveByPredicate(handoffId: id, generation: generation, matchedCondition: "Explicit condition matched") {
                return
            }
        }
    }

    private func matchesMetadata(_ predicate: HumanHandoffPredicate, url: String?, title: String?) -> Bool {
        func matches(_ value: String?, _ expected: String?) -> Bool {
            guard let expected = expected?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty else { return true }
            return value?.localizedCaseInsensitiveContains(expected) == true
        }
        return matches(url, predicate.expectUrl) && matches(title, predicate.expectTitle)
    }

    private func nativePredicateMatches(_ predicate: HumanHandoffPredicate, app: AppDescriptor) async -> Bool {
        guard !BrowserStepValidation.hasText(predicate.selector), let windowId = app.windowId,
              let window = WindowResolver.window(pid: app.pid, windowId: windowId) else { return false }
        let isBrowser = NativeBrowserSiteRules.isChromiumApp(bundleId: app.bundleId, name: app.name)
        let title = ActionExecutor.axString(window, kAXTitleAttribute)
        let needsAXContent = BrowserStepValidation.hasText(predicate.expectText) || BrowserStepValidation.hasMatch(predicate.match)
        let url = isBrowser && (needsAXContent || predicate.expectUrl != nil)
            ? NativeBrowserSiteRules.axWebAreaURL(pid: app.pid, windowTitle: title) : nil
        if isBrowser && needsAXContent {
            // AX has no document epoch to bind a DOM read atomically to this origin. Never inspect Chromium
            // document text through AX during private handoff; its metadata predicates remain available.
            return false
        }
        guard matchesMetadata(predicate, url: url, title: title) else { return false }
        if !needsAXContent { return await nativeHandoffPolicy(app) == nil }
        return await withActionWindow(title, app: app) { current in
            guard current.windowId == windowId, WindowResolver.targetWindowID(pid: app.pid) == windowId else { return false }
            let check = ActionStep(action: .assert, match: predicate.match, expectText: predicate.expectText)
            let matches = self.actionExecutor.performAssert(step: check, targetApp: current).success
            guard matches, WindowResolver.targetWindowID(pid: app.pid) == windowId else { return false }
            return await nativeHandoffPolicy(current) == nil
        }
    }

    private func clearHandoffCaptureState(_ target: HandoffTarget) {
        if let pid = target.identity.pid {
            axIndexer.invalidate(pid: pid)
            invalidateOCRNodes(forPid: pid)
        }
        let key: String
        switch target {
        case .native(let app): key = "native:\(app.pid)"
        case .browser(let tab, _, _, let profile, _): key = "browser:\(profile.lowercased()):\(tab.tabId)"
        }
        stateLock.withLock {
            lastScreenshotJPEGByTarget.removeValue(forKey: key)
            lastScreenshotKeyOrder.removeAll { $0 == key }
        }
    }

    func handoffReservationRefusal(for request: RPCRequest, startNs: UInt64) async -> RPCResponse? {
        guard !targetReservations.activeReservations.isEmpty else { return nil }
        var browserTarget = false
        var nativeTargets: [(String?, String?)] = []
        switch request.method {
        case .browserObserve, .browserScreenshot, .browserAct:
            browserTarget = true
        case .browserExtract:
            browserTarget = request.browserExtract?.isDownloads != true
        case .browserOpen:
            browserTarget = request.namedTabId != nil || request.fallsBackToLastTab
        case .observe:
            // Native observe with no window clears the existing task pin and goes back to the focused window.
            nativeTargets = [(request.observe?.app, request.observe?.window ?? "")]
        case .screenshot:
            nativeTargets = [(request.screenshot?.app, nil)]
        case .appMenu:
            // The menu bar acts on the app's focused window, which need not be the task's pinned window.
            nativeTargets = [(request.appMenu?.app, nil)]
        case .act:
            nativeTargets = [(request.act?.app, request.act?.window)]
            nativeTargets += (request.act?.steps ?? []).compactMap { step in step.app.map { ($0, nil) } }
        case .visionQuery:
            let params = request.visionQuery ?? VisionQueryParams()
            if BrowserStepValidation.hasText(params.imagePath) { return nil }
            browserTarget = params.profile != nil || params.tabId != nil || params.selector != nil || params.elementId != nil ||
                (params.app == nil && !chromeBridge.connectedProfiles().isEmpty)
            nativeTargets = [(params.app, nil)]
        case .humanHandoff where request.humanHandoff?.effectiveOperation == .start:
            if let params = request.humanHandoff, params.app != nil || params.window != nil {
                nativeTargets = [(params.app, params.window)]
            } else { browserTarget = true }
        default:
            break
        }
        if browserTarget, let conflict = chromeBridge.targetReservationRefusal(profileQuery: request.namedProfile, tabId: request.namedTabId) {
            return reservedHandoffResponse(request: request, label: conflict.profileName ?? "Browser tab", startNs: startNs)
        }
        for (query, window) in nativeTargets {
            let app: AppDescriptor
            if let fixed = Self.activeHandoffNativeTarget, query == request.act?.app { app = fixed }
            else if case .app(let resolved) = resolveNativeTarget(query) { app = resolved }
            else {
                if request.method == .screenshot || request.method == .visionQuery {
                    return reservedHandoffResponse(request: request, label: "Display", startNs: startNs)
                }
                continue
            }
            let target = await withActionWindow(window, app: app) { $0 }
            let key = TargetReservationKey.native(pid: app.pid, windowId: request.method == .appMenu ? nil : target.windowId)
            if targetReservations.conflict(for: key, excludingOperationId: Self.activeHandoffOperationId) != nil {
                return reservedHandoffResponse(request: request, label: app.name, startNs: startNs)
            }
            if NativeBrowserSiteRules.isChromiumApp(bundleId: app.bundleId, name: app.name),
               targetReservations.activeReservations.contains(where: {
                   if case .browser = $0.primaryKey, $0.linkedNativeKey == nil { return $0.operationId != Self.activeHandoffOperationId }
                   return false
               }) {
                return reservedHandoffResponse(request: request, label: app.name, startNs: startNs)
            }
        }
        return nil
    }

    private func reservedHandoffResponse(request: RPCRequest, label: String, startNs: UInt64) -> RPCResponse {
        let latency = elapsedMs(since: startNs)
        let message = "The target window or tab is reserved for an active human handoff."
        appendAudit(method: request.method.rawValue, targetApp: label, summary: message, latencyMs: latency, success: false)
        return .failure(id: request.id, code: "TARGET_BUSY", message: message, latencyMs: latency)
    }

    func cancelAllHandoffs(reason: String, isPolicyBlock: Bool) {
        let error = RPCErrorPayload(code: isPolicyBlock ? "POLICY_BLOCKED" : "HANDOFF_CANCELLED", message: reason)
        let ids = handoffExecutions.invalidate(where: { _, _ in true }, error: error)
        chromeBridge.cancelHandoffCommands(operationIds: ids, error: error)
        Task { [humanHandoffs] in await humanHandoffs.cancelAll(reason: reason, isPolicyBlock: isPolicyBlock) }
    }

    func cancelAllHandoffsNow(reason: String, isPolicyBlock: Bool) async {
        let error = RPCErrorPayload(code: isPolicyBlock ? "POLICY_BLOCKED" : "HANDOFF_CANCELLED", message: reason)
        let ids = handoffExecutions.invalidate(where: { _, _ in true }, error: error)
        chromeBridge.cancelHandoffCommands(operationIds: ids, error: error)
        await humanHandoffs.cancelAll(reason: reason, isPolicyBlock: isPolicyBlock)
    }

    func cancelTaskHandoffs(taskId: String, excluding operationId: String?) {
        let reason = "The owning task was completed."
        let error = RPCErrorPayload(code: "HANDOFF_CANCELLED", message: reason)
        let ids = handoffExecutions.invalidate(where: { id, execution in
            id != operationId && execution.taskId == taskId
        }, error: error)
        if !ids.isEmpty {
            chromeBridge.cancelHandoffCommands(operationIds: ids, error: error)
            Task { [humanHandoffs] in
                for id in ids {
                    _ = await humanHandoffs.cancelOperation(handoffId: id, callerScope: nil, reason: reason, isPolicyBlock: false)
                }
            }
        }
    }

    func cancelHandoffs(target: TargetReservationKey, reason: String) {
        let error = RPCErrorPayload(code: "HANDOFF_CANCELLED", message: reason)
        let ids = handoffExecutions.invalidate(where: { _, execution in execution.matches(target) }, error: error)
        chromeBridge.cancelHandoffCommands(operationIds: ids, error: error)
        Task { [humanHandoffs] in await humanHandoffs.cancelOperations(matchingTarget: target, reason: reason) }
    }

    func recordSessionTrace(
        auditId: String, method: RPCMethod, steps: [ActionStep], results: [ActionStepResult] = [],
        app: AppDescriptor? = nil, profile: String? = nil, url: String? = nil, openURL: String? = nil,
        afterHandoff: Bool = false
    ) {
        // A and B are eligible agent steps only after a successful operation; never record a private wait.
        guard Self.activeHandoffOperationId == nil || afterHandoff else { return }
        if let app, targetReservations.conflict(for: .native(pid: app.pid, windowId: app.windowId),
                                               excludingOperationId: Self.activeHandoffOperationId) != nil { return }
        var executed: [SessionTraceStep] = []
        if BrowserStepValidation.hasText(openURL) {
            executed.append(SessionTraceStep(step: ActionStep(action: .openURL, url: openURL), redactedToParam: false, sourceUrl: url, isCoordinateOnly: false))
        }
        if method == .appMenu {
            executed += steps.map { SessionTraceStep(step: $0, redactedToParam: false, isCoordinateOnly: false) }
        } else {
            executed += results.compactMap { result -> SessionTraceStep? in
                guard result.success, result.skipped != true, steps.indices.contains(result.index) else { return nil }
                let step = steps[result.index]
                guard step.action != .waitForHuman else { return nil }
                return SessionTraceStep(step: step, resolvedTarget: result.resolvedSemanticTarget, redactedToParam: false,
                                        sourceUrl: url, isCoordinateOnly: SkillValidator.isCoordinateOnly(step))
            }
        }
        guard !executed.isEmpty else { return }
        sessionTraces.append(SessionTraceRecord(id: UUID().uuidString, auditEntryId: auditId, taskId: TaskActivityContext.taskId,
                                                timestampMs: Int64(Date().timeIntervalSince1970 * 1_000), method: method.rawValue,
                                                targetKind: profile != nil || openURL != nil ? "browser" : "native",
                                                appName: app?.name, appBundleId: app?.bundleId, browserProfile: profile,
                                                url: url, steps: executed))
    }
}
