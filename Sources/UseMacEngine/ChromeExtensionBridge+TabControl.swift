import AppKit
import Foundation
import UseMacProtocol
import Network

extension ChromeExtensionBridge {
    // MARK: - Tab Control (the tab indicator)

    // The extension draws a blue border and a pill on a Chrome tab an agent controls while the user can see it (#27).
    // The daemon tells it when that control stops or ends (`tab_control`); the pill's Stop button comes back as
    // `stop_requested`. See docs/BRIDGE-PROTOCOL.md.

    func cancelHandoffCommands(operationIds: [String], error: RPCErrorPayload) {
        guard !operationIds.isEmpty else { return }
        let ids = Set(operationIds)
        let (cancelled, previewHandler) = lock.withLock {
            let matches = pendingRequests.filter { $0.value.operationId.map(ids.contains) == true }
            var previewHandler: (@Sendable () -> Void)?
            let cancelled = matches.map { id, pending -> (String, PendingRequest, NWConnection?) in
                pendingRequests.removeValue(forKey: id)
                if let handler = endPreviewRequestLocked(id, sessionId: pending.sessionId, terminateSession: true) { previewHandler = handler }
                return (id, pending, sessions[pending.sessionId]?.connection)
            }
            return (cancelled, previewHandler)
        }
        previewHandler?()
        for (requestId, pending, connection) in cancelled {
            pending.timeoutTask.cancel()
            if pending.sendsCancel, let connection {
                sendEncodable(CancelWireMessage(tabId: pending.tabId, requestId: requestId), on: connection)
            }
            pending.continuation.resume(returning: BridgeResponse(ok: false, tabId: pending.tabId, error: error))
        }
    }

    struct RecordedEventEnvelope: Decodable {
        let event: ChromeRecordedEvent
    }

    struct RecordRevoked: Decodable {
        let recorderId: String
        let generation: UInt64
        let tabId: Int
        let reason: String
    }

    struct RecordAck: Decodable {
        let id: String
        let ok: Bool
        let recorderId: String
        let generation: UInt64?
        let tabId: Int?
        let error: RPCErrorPayload?
    }

    private struct RecorderWireCommand: Encodable {
        let type: String
        let id: String
        let recorderId: String
        let generation: UInt64
        let tabId: Int
    }

    struct Recording: Equatable {
        let id: String
        let generation: UInt64
        let tabId: Int
        var acknowledged = false
        var latestSequence = 0
    }



    public var onRecordedEvent: (@Sendable (ChromeRecordedEvent) -> Void)? {
        get { lock.withLock { _onRecordedEvent } }
        set { lock.withLock { _onRecordedEvent = newValue } }
    }

    public var onRecordingRevoked: (@Sendable (String, UInt64, Int, String) -> Void)? {
        get { lock.withLock { _onRecordingRevoked } }
        set { lock.withLock { _onRecordingRevoked = newValue } }
    }

    public var isTargetReserved: (@Sendable (String?, Int) -> Bool)? {
        get { lock.withLock { _isTargetReserved } }
        set { lock.withLock { _isTargetReserved = newValue } }
    }

    public var onUserCancelledDebugger: (@Sendable (String, Int) -> Void)? {
        get { lock.withLock { _onUserCancelledDebugger } }
        set { lock.withLock { _onUserCancelledDebugger = newValue } }
    }

    public func capabilities(forProfileQuery profileQuery: String?) -> Set<String>? {
        lock.withLock { resolveSessionLocked(profileQuery: profileQuery)?.capabilities }
    }

    func capabilityRefusal(_ feature: String, profileQuery: String?) -> BridgeResponse? {
        lock.withLock {
            guard let session = resolveSessionLocked(profileQuery: profileQuery),
                  !session.capabilities.contains(feature) else { return nil }
            return Self.unsupportedCapability(feature, version: session.extensionVersion)
        }
    }

    static func unsupportedCapability(_ feature: String, version: String) -> BridgeResponse {
        BridgeResponse(ok: false, error: RPCErrorPayload(
            code: "INVALID_ARGUMENT",
            message: "Extension version \(version) does not support \(feature). Update it and run browser_reload_extension."
        ))
    }

    func handoffSession(profileQuery: String?) -> (id: String, instanceId: String, profile: String)? {
        lock.withLock {
            resolveSessionLocked(profileQuery: profileQuery).map { ($0.id, $0.targetInstanceId, $0.profileName) }
        }
    }

    public func sessionInstanceId(forProfileQuery profileQuery: String?, tabId: Int?) -> String? {
        handoffSession(profileQuery: profileQuery)?.instanceId
    }

    public func browserBundleId(forProfileQuery profileQuery: String?) -> String? {
        guard handoffSession(profileQuery: profileQuery) != nil else { return nil }
        // The wire protocol carries no browser product or PID. Infer only when the running browser is unambiguous.
        let browsers = NSWorkspace.shared.runningApplications.filter {
            NativeBrowserSiteRules.isChromiumApp(bundleId: $0.bundleIdentifier, name: $0.localizedName)
        }
        return browsers.count == 1 ? browsers.first?.bundleIdentifier : nil
    }

    func isTabNavigationPending(sessionId: String, tabId: Int) -> Bool {
        lock.withLock {
            guard let session = sessions[sessionId], session.isReady else { return true }
            return session.loadingTabs.contains(tabId)
        }
    }

    func targetReservationRefusal(profileQuery: String?, tabId: Int?) -> BridgeResponse? {
        lock.withLock {
            guard let session = resolveSessionLocked(profileQuery: profileQuery) else { return nil }
            return reservationRefusalLocked(session: session, tabId: tabId, excluding: UseMacEngineService.activeHandoffOperationId)
        }
    }

    func reservationRefusalLocked(session: ExtensionSession, tabId: Int?, excluding: String?) -> BridgeResponse? {
        if let tabId, session.privateTabs.contains(tabId),
           excluding == nil || reservationConflict?(session.targetInstanceId, tabId, excluding) != false {
            return Self.reservedTabResponse(tabId: tabId, profile: session.profileName)
        }
        guard reservationConflict?(session.targetInstanceId, tabId, excluding) == true else { return nil }
        return Self.reservedTabResponse(tabId: tabId, profile: session.profileName)
    }

    private static func reservedTabResponse(tabId: Int?, profile: String) -> BridgeResponse {
        BridgeResponse(ok: false, tabId: tabId, profileName: profile,
                       error: RPCErrorPayload(code: "TARGET_BUSY", message: "The browser tab is reserved for an active human handoff."))
    }

    /// `title` is the step the user is asked to do; the tab's pill shows it next to Done.
    public func sendTabControlHumanHandoff(tabId: Int, profileQuery: String?, title: String? = nil) {
        sendHandoffTabControl(entering: true, tabId: tabId, profileQuery: profileQuery, title: title)
    }

    public func sendTabControlHandoffEnded(tabId: Int, profileQuery: String?) {
        sendHandoffTabControl(entering: false, tabId: tabId, profileQuery: profileQuery)
    }

    func sendHandoffTabControl(entering: Bool, tabId: Int, profileQuery: String?, title: String? = nil) {
        let target: (NWConnection, Bool, String, Recording?, (@Sendable () -> Void)?)? = lock.withLock {
            guard let session = resolveSessionLocked(profileQuery: profileQuery) else { return nil }
            var previewHandler: (@Sendable () -> Void)?
            if entering {
                session.privateTabs.insert(tabId)
                if session.previewActivities.removeValue(forKey: tabId) != nil { previewHandler = _onBrowserPreviewChanged }
            } else {
                session.privateTabs.remove(tabId)
            }
            dropFramesLocked(tabId: tabId, instanceId: session.targetInstanceId)
            return (session.connection, session.capabilities.contains("human_handoff"),
                    session.id, recordings[session.id], previewHandler)
        }
        guard let (connection, supported, sessionId, recording, previewHandler) = target else { return }
        previewHandler?()
        if supported {
            sendEncodable(TabControlWireMessage(state: entering ? "human_handoff" : "handoff_ended", tabId: tabId,
                                                title: entering ? title : nil), on: connection)
        } else if entering {
            // Legacy extensions do not understand private mode. Stop their capture rather than sending an unknown command.
            stopStream(tabId: tabId, targetSessionId: sessionId)
        }
        if entering, let recording, recording.tabId == tabId {
            if !supported {
                sendEncodable(RecorderWireCommand(type: "record_cancel", id: UUID().uuidString, recorderId: recording.id,
                                                  generation: recording.generation, tabId: tabId), on: connection)
            }
            revokeRecording(sessionId: sessionId, tabId: tabId, reason: "human_handoff")
        }
    }

    func dropFramesLocked(tabId: Int, instanceId: String) {
        cachedFramesByTab.removeValue(forKey: "\(instanceId):\(tabId)")
    }

    public func startRecording(recorderId: String, generation: UInt64, tabId: Int, profileQuery: String?) async -> (ok: Bool, error: String?) {
        guard let session = handoffSession(profileQuery: profileQuery) else {
            return (false, "No authenticated browser extension is connected.")
        }
        if let refusal = capabilityRefusal("recorder", profileQuery: profileQuery) { return (false, refusal.error?.message) }
        if let refusal = await targetRulesPreflight(profile: profileQuery, tabId: tabId) { return (false, refusal.error?.message) }
        let record = Recording(id: recorderId, generation: generation, tabId: tabId)
        let admitted = lock.withLock { () -> Bool in
            guard sessions[session.id]?.isReady == true, recordings[session.id] == nil else { return false }
            recordings[session.id] = record
            return true
        }
        guard admitted else { return (false, "A recorder is already active or the extension disconnected.") }

        let response = await sendRecordingCommand("record_start", record: record, sessionId: session.id)
        if !response.ok {
            lock.withLock {
                if recordings[session.id] == record { recordings[session.id] = nil }
            }
        }
        return (response.ok, response.error?.message)
    }

    public func stopRecording(recorderId: String, profileQuery: String?) async -> Bool {
        await finishRecording("record_stop", recorderId: recorderId, profileQuery: profileQuery)
    }

    public func cancelRecording(recorderId: String, profileQuery: String?) async {
        _ = await finishRecording("record_cancel", recorderId: recorderId, profileQuery: profileQuery)
    }

    private func finishRecording(_ type: String, recorderId: String, profileQuery: String?) async -> Bool {
        guard let session = handoffSession(profileQuery: profileQuery),
              let record = lock.withLock({ recordings[session.id] }), record.id == recorderId else { return false }
        let response = await sendRecordingCommand(type, record: record, sessionId: session.id)
        if !response.ok { revokeRecording(sessionId: session.id, tabId: record.tabId, reason: "recorder_command_failed") }
        return response.ok
    }

    private func sendRecordingCommand(_ type: String, record: Recording, sessionId: String) async -> BridgeResponse {
        await sendCommand(
            profileQuery: nil, cancelTabId: record.tabId, targetSessionId: sessionId,
            requiredCapability: "recorder", checksReservation: type == "record_start",
            recorderCommand: type, recorderId: record.id
        ) { id in
            RecorderWireCommand(type: type, id: id, recorderId: record.id, generation: record.generation, tabId: record.tabId)
        }
    }

    func handleRecordAck(_ payload: RecordAck, sessionId: String) {
        let accepted = lock.withLock { () -> Bool in
            guard sessions[sessionId]?.isReady == true, let pending = pendingRequests[payload.id],
                  pending.sessionId == sessionId, pending.recorderId == payload.recorderId,
                  let type = pending.recorderCommand else { return false }
            guard payload.ok else { return true }
            guard let record = recordings[sessionId], record.id == payload.recorderId,
                  record.generation == payload.generation, record.tabId == payload.tabId else { return false }
            if type == "record_start" { recordings[sessionId]?.acknowledged = true }
            else { recordings[sessionId] = nil }
            return true
        }
        if accepted {
            completePendingRequest(id: payload.id, sessionId: sessionId,
                                   response: BridgeResponse(ok: payload.ok, tabId: payload.tabId, error: payload.error))
        }
    }

    func handleRecordedEvent(_ event: ChromeRecordedEvent, sessionId: String) {
        let callback = lock.withLock { () -> (@Sendable (ChromeRecordedEvent) -> Void)? in
            guard let session = sessions[sessionId], session.isReady, let record = recordings[sessionId],
                  record.acknowledged, record.id == event.recorderId, record.generation == event.generation,
                  record.tabId == event.tabId, event.seq > record.latestSequence,
                  reservationRefusalLocked(session: session, tabId: event.tabId, excluding: nil) == nil,
                  !Self.targetRulesBlockFrame(url: event.url) else { return nil }
            recordings[sessionId]?.latestSequence = event.seq
            return _onRecordedEvent
        }
        callback?(event)
    }

    func handleRecordRevoked(_ payload: RecordRevoked, sessionId: String) {
        revokeRecording(sessionId: sessionId, tabId: payload.tabId, reason: payload.reason,
                        recorderId: payload.recorderId, generation: payload.generation)
    }

    func revokeRecording(sessionId: String, tabId: Int?, reason: String, recorderId: String? = nil, generation: UInt64? = nil) {
        let revoked = lock.withLock { () -> (Recording, (@Sendable (String, UInt64, Int, String) -> Void)?)? in
            guard let record = recordings[sessionId], tabId == nil || record.tabId == tabId,
                  recorderId == nil || (sessions[sessionId]?.isReady == true && record.id == recorderId && record.generation == generation)
            else { return nil }
            recordings[sessionId] = nil
            return (record, _onRecordingRevoked)
        }
        if let (record, handler) = revoked { handler?(record.id, record.generation, record.tabId, reason) }
    }

    struct TabControlWireMessage: Encodable {
        let type = "tab_control"
        let state: String
        var keepTabIds: [Int]? = nil
        var tabId: Int? = nil
        var title: String? = nil
        var reason: String? = nil
    }

    struct HandoffDecisionPayload: Decodable {
        let tabId: Int?
        let decision: String?
    }


    /// The user pressed Done or Cancel in the pill of a tab in human handoff (a trusted pointer click in the page's
    /// closed shadow root). The engine accepts it only for the current handoff on that exact tab and extension.
    public var onHandoffDecisionFromTab: (@Sendable (_ instanceId: String, _ tabId: Int, _ decision: String) -> Void)? {
        get { lock.withLock { _onHandoffDecisionFromTab } }
        set { lock.withLock { _onHandoffDecisionFromTab = newValue } }
    }

    func handleHandoffDecision(_ payload: HandoffDecisionPayload?, sessionId: String) {
        guard let tabId = payload?.tabId, let decision = payload?.decision else { return }
        let target: (String, (@Sendable (String, Int, String) -> Void)?)? = lock.withLock {
            guard let session = sessions[sessionId], session.isReady, session.privateTabs.contains(tabId) else { return nil }
            return (session.targetInstanceId, _onHandoffDecisionFromTab)
        }
        guard let (instanceId, handler) = target else { return }
        handler?(instanceId, tabId, decision)
    }

    struct StopRequestedPayload: Decodable {
        let tabId: Int?
    }

    /// The user pressed Stop in the pill on a controlled tab. The app handles it like its emergency stop (⌘⇧⎋).
    public var onUserStopRequested: (@Sendable (_ profileName: String, _ tabId: Int?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onUserStopRequested
        }
        set {
            lock.lock()
            _onUserStopRequested = newValue
            lock.unlock()
        }
    }

    /// The kill switch or Pause stopped the agent: every controlled tab's pill says "Stopped" for a few seconds.
    public func sendTabControlStopped() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            var changed = false
            for session in sessions.values where !session.previewActivities.isEmpty {
                session.previewActivities.removeAll()
                changed = true
            }
            return changed ? _onBrowserPreviewChanged : nil
        }
        handler?()
        broadcastTabControl(TabControlWireMessage(state: "stopped", keepTabIds: nil))
    }

    /// A task completed: the indicator goes away on every tab except those other running tasks still own.
    public func sendTabControlEnded(keepTabIds: [Int]) {
        broadcastTabControl(TabControlWireMessage(state: "ended", keepTabIds: Array(Set(keepTabIds)).sorted()))
    }

    private func broadcastTabControl(_ message: TabControlWireMessage) {
        lock.lock()
        let targets = readySessionsLocked().map(\.connection)
        lock.unlock()
        for connection in targets {
            sendEncodable(message, on: connection)
        }
    }

    func handleStopRequested(_ payload: StopRequestedPayload?, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        let profileName = session.profileName
        let handler = _onUserStopRequested
        lock.unlock()
        handler?(profileName, payload?.tabId)
    }
}
