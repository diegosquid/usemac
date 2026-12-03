import Foundation
import Network
import UseMacProtocol

/// The lifecycle stage of an agent's work session on a Chrome tab.
///
/// A work session begins on the first previewable command (`open`, `observe`, `act`, `extract`, `screenshot`)
/// and persists across consecutive commands on the same tab — staying live while the agent thinks between
/// tool calls — until the agent explicitly completes its task (`task_complete`), stops/pauses, hands off
/// to the user, closes/detaches the tab, or goes idle past the session timeout.
public enum BrowserPreviewPhase: Equatable, Sendable {
    /// A browser command is currently executing in the extension.
    case executing
    /// The last command finished and the agent is deciding its next step (thinking between tool calls).
    case waiting
    /// The task explicitly completed (`task_complete`); the card may leave after its calm exit hold.
    case completed
}

/// Identifies one continuous agent work session on a Chrome tab.
/// `sessionId` stays stable across consecutive commands in the same work session, and changes only when a
/// new session begins after the previous one ended or completed.
public struct BrowserPreviewOperation: Hashable, Sendable {
    public let extensionInstanceId: String
    public let connectionId: String
    public let tabId: Int
    public let sessionId: String

    /// Legacy accessor equal to `sessionId` (the initial request ID that opened this work session).
    public var requestId: String { sessionId }

    public init(extensionInstanceId: String, connectionId: String, tabId: Int, sessionId: String) {
        self.extensionInstanceId = extensionInstanceId
        self.connectionId = connectionId
        self.tabId = tabId
        self.sessionId = sessionId
    }
}

public struct BrowserPreviewActivity: Equatable, Sendable {
    public let operation: BrowserPreviewOperation
    public var phase: BrowserPreviewPhase
    /// Currently executing RPC request ID (non-nil only while `phase == .executing`).
    public var activeRequestId: String?
    /// Most recent RPC request ID on this tab, so a final frame arriving right after the response is still accepted.
    public var lastRequestId: String?
    public var taskId: String?
    public var agentName: String?
    public var isBlockedByUser: Bool
    public let startedAt: Date
    public var lastActivityAt: Date
    /// When the last RPC finished (nil while `phase == .executing`).
    public var lastEndedAt: Date?
    /// When `task_complete` explicitly finished this session (nil until `phase == .completed`).
    public var completedAt: Date?

    public var isExecuting: Bool { phase == .executing }
    public var isCompleted: Bool { phase == .completed }
}

extension ChromeExtensionBridge {
    public var onBrowserPreviewChanged: (@Sendable () -> Void)? {
        get { lock.withLock { _onBrowserPreviewChanged } }
        set { lock.withLock { _onBrowserPreviewChanged = newValue } }
    }

    public var onBrowserPreviewFrame: (@Sendable (BrowserPreviewOperation, CachedBrowserFrame) -> Void)? {
        get { lock.withLock { _onBrowserPreviewFrame } }
        set { lock.withLock { _onBrowserPreviewFrame = newValue } }
    }

    public var onBrowserPreviewCursor: (@Sendable (BrowserPreviewOperation, BrowserCursorEvent) -> Void)? {
        get { lock.withLock { _onBrowserPreviewCursor } }
        set { lock.withLock { _onBrowserPreviewCursor = newValue } }
    }

    public func browserPreviewActivities() -> [BrowserPreviewOperation: BrowserPreviewActivity] {
        lock.withLock {
            var activities: [BrowserPreviewOperation: BrowserPreviewActivity] = [:]
            for session in readySessionsLocked() {
                for activity in session.previewActivities.values {
                    let operation = activity.operation
                    guard isPreviewSessionValidLocked(session: session, activity: activity) else { continue }
                    activities[operation] = activity
                }
            }
            return activities
        }
    }

    public func browserPreviewActivity(for operation: BrowserPreviewOperation) -> BrowserPreviewActivity? {
        lock.withLock {
            guard let session = sessions[operation.connectionId], session.isReady,
                  let activity = session.previewActivities[operation.tabId],
                  activity.operation == operation,
                  isPreviewSessionValidLocked(session: session, activity: activity)
            else { return nil }
            return activity
        }
    }

    /// Tabs currently in an active (`.executing` or `.waiting`) preview session, excluding a task/tab set
    /// that is completing right now. Used by `task_complete` so finishing one task never strips the tab
    /// indicator pill from another agent's still-active tab.
    public func activePreviewTabIds(excludingTaskId: String? = nil, excludingTabIds: Set<Int> = []) -> Set<Int> {
        lock.withLock {
            var tabIds: Set<Int> = []
            for session in readySessionsLocked() {
                for (tabId, activity) in session.previewActivities {
                    guard activity.phase != .completed,
                          isPreviewSessionValidLocked(session: session, activity: activity) else { continue }
                    if let excludingTaskId, activity.taskId == excludingTaskId { continue }
                    if excludingTabIds.contains(tabId) { continue }
                    tabIds.insert(tabId)
                }
            }
            return tabIds
        }
    }

    /// Whether the tab may still fade out calmly (session is alive, not private, not reserved).
    public func browserPreviewMayLinger(after operation: BrowserPreviewOperation) -> Bool {
        lock.withLock {
            guard let session = sessions[operation.connectionId], session.isReady,
                  !session.privateTabs.contains(operation.tabId),
                  _isTargetReserved?(session.targetInstanceId, operation.tabId) != true else { return false }
            return true
        }
    }

    /// Marks preview sessions belonging to a completed task as `.completed` so they exit smoothly
    /// without waiting for an idle timeout.
    public func completePreviewSessions(
        taskId: String?,
        tabIds: Set<Int>?,
        keepTabIds: Set<Int>,
        now: Date = Date()
    ) {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            var changed = false
            for session in readySessionsLocked() {
                for (tabId, var activity) in session.previewActivities {
                    guard activity.phase != .completed, activity.phase != .executing,
                          !keepTabIds.contains(tabId) else { continue }
                    let matches: Bool = {
                        if let taskId, let activityTaskId = activity.taskId {
                            return activityTaskId == taskId
                        }
                        if let tabIds {
                            return tabIds.contains(tabId)
                        }
                        return taskId == nil
                    }()
                    guard matches else { continue }
                    activity.phase = .completed
                    activity.completedAt = now
                    activity.isBlockedByUser = false
                    session.previewActivities[tabId] = activity
                    changed = true
                }
            }
            return changed ? _onBrowserPreviewChanged : nil
        }
        handler?()
    }

    /// Retires a non-executing preview session after its idle timeout or post-completion exit hold.
    /// Returns `false` if a new command already resumed executing on the same session (race guard).
    /// When `endTabControlIfIdle` is `true`, sends a targeted idle `tab_control` message on that
    /// session's connection so Chrome removes the pill cleanly without detaching the debugger.
    @discardableResult
    public func retirePreviewSession(
        _ operation: BrowserPreviewOperation,
        endTabControlIfIdle: Bool,
        notify: Bool = true
    ) -> Bool {
        let outcome: (retired: Bool, connection: NWConnection?, handler: (@Sendable () -> Void)?) = lock.withLock {
            guard let session = sessions[operation.connectionId],
                  let activity = session.previewActivities[operation.tabId],
                  activity.operation == operation else {
                return (true, nil, nil)
            }
            guard activity.phase != .executing else {
                return (false, nil, nil)
            }
            session.previewActivities.removeValue(forKey: operation.tabId)
            let notifyConnection: NWConnection?
            if endTabControlIfIdle, session.isReady,
               !session.privateTabs.contains(operation.tabId),
               _isTargetReserved?(session.targetInstanceId, operation.tabId) != true {
                notifyConnection = session.connection
            } else {
                notifyConnection = nil
            }
            return (true, notifyConnection, notify ? _onBrowserPreviewChanged : nil)
        }
        if let connection = outcome.connection {
            sendEncodable(
                TabControlWireMessage(state: "ended", tabId: operation.tabId, reason: "idle"),
                on: connection
            )
        }
        outcome.handler?()
        return outcome.retired
    }

    /// Sends a targeted idle `tab_control` end without removing the preview session (used when the HUD is
    /// manually pinned so the Chrome pill still leaves cleanly when the agent finishes).
    public func endIdleTabControlIfNotExecuting(_ operation: BrowserPreviewOperation) {
        let connection: NWConnection? = lock.withLock {
            guard let session = sessions[operation.connectionId], session.isReady,
                  let activity = session.previewActivities[operation.tabId],
                  activity.operation == operation,
                  activity.phase != .executing,
                  !session.privateTabs.contains(operation.tabId),
                  _isTargetReserved?(session.targetInstanceId, operation.tabId) != true
            else { return nil }
            return session.connection
        }
        if let connection {
            sendEncodable(
                TabControlWireMessage(state: "ended", tabId: operation.tabId, reason: "idle"),
                on: connection
            )
        }
    }

    func isPreviewSessionValidLocked(session: ExtensionSession, activity: BrowserPreviewActivity) -> Bool {
        let tabId = activity.operation.tabId
        guard !session.privateTabs.contains(tabId),
              _isTargetReserved?(session.targetInstanceId, tabId) != true else { return false }
        if activity.phase == .executing {
            guard let activeId = activity.activeRequestId,
                  pendingRequests[activeId]?.sessionId == session.id else { return false }
        }
        return true
    }

    /// Resolves the preview session authorized to receive a frame for `tabId` / `requestId`.
    /// - While `.executing`: requires the exact active `requestId` (rejects pre-operation untagged frames).
    /// - While `.waiting` (between commands): accepts untagged live frames (`requestId == nil`) and a final
    ///   frame tagged with `lastRequestId` that arrived just after the response.
    /// - Never accepts frames after `.completed` or with an unrelated `requestId`.
    func previewOperationForFrameLocked(session: ExtensionSession, tabId: Int?, requestId: String?) -> BrowserPreviewOperation? {
        guard let tabId, let activity = session.previewActivities[tabId],
              activity.phase != .completed,
              isPreviewSessionValidLocked(session: session, activity: activity) else { return nil }
        switch activity.phase {
        case .executing:
            guard let requestId, activity.activeRequestId == requestId else { return nil }
            return activity.operation
        case .waiting:
            if let requestId {
                guard activity.lastRequestId == requestId else { return nil }
            }
            return activity.operation
        case .completed:
            return nil
        }
    }

    /// Resolves the preview session authorized to receive a cursor event for `tabId` / `requestId`.
    func previewOperationForCursorLocked(session: ExtensionSession, tabId: Int?, requestId: String?) -> BrowserPreviewOperation? {
        guard let tabId, let requestId, let activity = session.previewActivities[tabId],
              activity.phase != .completed,
              isPreviewSessionValidLocked(session: session, activity: activity),
              activity.activeRequestId == requestId || activity.lastRequestId == requestId
        else { return nil }
        return activity.operation
    }

    func handleTabActivity(_ payload: TabActivityPayload, sessionId: String) {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard let session = sessions[sessionId], session.isReady, session.capabilities.contains("tab_activity"),
                  let pending = pendingRequests[payload.requestId], pending.sessionId == sessionId, pending.tracksPreview,
                  pending.tabId == nil || pending.tabId == payload.tabId,
                  !session.privateTabs.contains(payload.tabId),
                  _isTargetReserved?(session.targetInstanceId, payload.tabId) != true
            else { return nil }

            let now = Date()
            let current = session.previewActivities[payload.tabId]
            switch payload.state {
            case .started:
                guard !pending.previewHasStarted else { return nil }
                if let current, current.phase == .executing { return nil }
                pendingRequests[payload.requestId]?.previewHasStarted = true

                // Reuse the existing work session on this tab while the agent continues working (`.waiting`),
                // unless a different explicit task took over or the previous session already completed.
                let canContinueSession: Bool = {
                    guard let current, current.phase == .waiting else { return false }
                    if let prevTask = current.taskId, let nextTask = pending.taskId, prevTask != nextTask {
                        return false
                    }
                    return true
                }()

                if canContinueSession, var existing = current {
                    existing.phase = .executing
                    existing.activeRequestId = payload.requestId
                    existing.lastRequestId = payload.requestId
                    existing.isBlockedByUser = false
                    existing.lastActivityAt = now
                    existing.lastEndedAt = nil
                    existing.completedAt = nil
                    if let taskId = pending.taskId { existing.taskId = taskId }
                    if let agentName = pending.agentName { existing.agentName = agentName }
                    session.previewActivities[payload.tabId] = existing
                } else {
                    let operation = BrowserPreviewOperation(
                        extensionInstanceId: session.targetInstanceId,
                        connectionId: session.id,
                        tabId: payload.tabId,
                        sessionId: payload.requestId
                    )
                    session.previewActivities[payload.tabId] = BrowserPreviewActivity(
                        operation: operation,
                        phase: .executing,
                        activeRequestId: payload.requestId,
                        lastRequestId: payload.requestId,
                        taskId: pending.taskId,
                        agentName: pending.agentName,
                        isBlockedByUser: false,
                        startedAt: now,
                        lastActivityAt: now,
                        lastEndedAt: nil,
                        completedAt: nil
                    )
                }
            case .blocked, .resumed:
                guard var activity = current, activity.activeRequestId == payload.requestId else { return nil }
                activity.isBlockedByUser = payload.state == .blocked
                activity.lastActivityAt = now
                session.previewActivities[payload.tabId] = activity
            case .ended:
                guard var activity = current, activity.activeRequestId == payload.requestId else { return nil }
                activity.activeRequestId = nil
                activity.isBlockedByUser = false
                activity.lastActivityAt = now
                activity.lastEndedAt = now
                if activity.phase == .executing {
                    activity.phase = .waiting
                }
                session.previewActivities[payload.tabId] = activity
            }
            return _onBrowserPreviewChanged
        }
        handler?()
    }

    func endPreviewRequestLocked(_ requestId: String, sessionId: String, terminateSession: Bool) -> (@Sendable () -> Void)? {
        guard let session = sessions[sessionId] else { return nil }
        if terminateSession {
            guard let tabId = session.previewActivities.first(where: {
                $0.value.activeRequestId == requestId || $0.value.lastRequestId == requestId
            })?.key else { return nil }
            session.previewActivities.removeValue(forKey: tabId)
            return _onBrowserPreviewChanged
        }
        guard let tabId = session.previewActivities.first(where: { $0.value.activeRequestId == requestId })?.key,
              var activity = session.previewActivities[tabId] else { return nil }
        let now = Date()
        activity.activeRequestId = nil
        activity.isBlockedByUser = false
        activity.lastActivityAt = now
        activity.lastEndedAt = now
        if activity.phase == .executing {
            activity.phase = .waiting
        }
        session.previewActivities[tabId] = activity
        return _onBrowserPreviewChanged
    }

    static func shouldTerminatePreview(on response: BridgeResponse) -> Bool {
        if response.restricted == true { return true }
        guard !response.ok, let code = response.error?.code else { return false }
        return ["CANCELLED", "TARGET_BLOCKED", "RESTRICTED_PAGE", "POLICY_BLOCKED",
                "EXTENSION_NOT_CONNECTED", "EXTENSION_NOT_PAIRED"].contains(code)
    }
}
