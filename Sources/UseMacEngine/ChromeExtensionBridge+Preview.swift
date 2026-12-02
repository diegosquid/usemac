import Foundation
import UseMacProtocol

/// The connection and request IDs are generations for the tab's current work and its media.
public struct BrowserPreviewOperation: Hashable, Sendable {
    public let extensionInstanceId: String
    public let connectionId: String
    public let tabId: Int
    public let requestId: String
}

public struct BrowserPreviewActivity: Sendable {
    public let operation: BrowserPreviewOperation
    public let taskId: String?
    public let agentName: String?
    public var isBlockedByUser: Bool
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
                    guard previewOperationLocked(session: session, tabId: operation.tabId,
                                                 requestId: operation.requestId) != nil else { continue }
                    activities[operation] = activity
                }
            }
            return activities
        }
    }

    public func browserPreviewActivity(for operation: BrowserPreviewOperation) -> BrowserPreviewActivity? {
        lock.withLock {
            guard let session = sessions[operation.connectionId], session.isReady,
                  previewOperationLocked(session: session, tabId: operation.tabId, requestId: operation.requestId) == operation
            else { return nil }
            return session.previewActivities[operation.tabId]
        }
    }

    /// Whether the last frame of an operation that has just ended may stay on screen a moment longer. Only when the
    /// operation ended normally: a tab that became private or reserved for a handoff, or a session that went away,
    /// takes its card down at once.
    public func browserPreviewMayLinger(after operation: BrowserPreviewOperation) -> Bool {
        lock.withLock {
            guard let session = sessions[operation.connectionId], session.isReady,
                  !session.privateTabs.contains(operation.tabId),
                  _isTargetReserved?(session.targetInstanceId, operation.tabId) != true else { return false }
            return true
        }
    }

    func previewOperationLocked(session: ExtensionSession, tabId: Int?, requestId: String?) -> BrowserPreviewOperation? {
        guard let tabId, let requestId, let activity = session.previewActivities[tabId],
              activity.operation.requestId == requestId, pendingRequests[requestId]?.sessionId == session.id,
              !session.privateTabs.contains(tabId), _isTargetReserved?(session.targetInstanceId, tabId) != true
        else { return nil }
        return activity.operation
    }

    func handleTabActivity(_ payload: TabActivityPayload, sessionId: String) {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard let session = sessions[sessionId], session.isReady, session.capabilities.contains("tab_activity"),
                  let pending = pendingRequests[payload.requestId], pending.sessionId == sessionId, pending.tracksPreview,
                  pending.tabId == nil || pending.tabId == payload.tabId else { return nil }

            let current = session.previewActivities[payload.tabId]
            switch payload.state {
            case .started:
                guard current == nil, !pending.previewHasStarted else { return nil }
                pendingRequests[payload.requestId]?.previewHasStarted = true
                let operation = BrowserPreviewOperation(extensionInstanceId: session.targetInstanceId,
                                                        connectionId: session.id, tabId: payload.tabId,
                                                        requestId: payload.requestId)
                session.previewActivities[payload.tabId] = BrowserPreviewActivity(
                    operation: operation, taskId: pending.taskId, agentName: pending.agentName, isBlockedByUser: false
                )
            case .blocked, .resumed:
                guard var activity = current, activity.operation.requestId == payload.requestId else { return nil }
                activity.isBlockedByUser = payload.state == .blocked
                session.previewActivities[payload.tabId] = activity
            case .ended:
                guard current?.operation.requestId == payload.requestId else { return nil }
                session.previewActivities.removeValue(forKey: payload.tabId)
            }
            return _onBrowserPreviewChanged
        }
        handler?()
    }

    func endPreviewRequestLocked(_ requestId: String, sessionId: String) -> (@Sendable () -> Void)? {
        guard let session = sessions[sessionId],
              let tabId = session.previewActivities.first(where: { $0.value.operation.requestId == requestId })?.key
        else { return nil }
        session.previewActivities.removeValue(forKey: tabId)
        return _onBrowserPreviewChanged
    }
}
