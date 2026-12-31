import Foundation
import UseMacProtocol
import Network

extension ChromeExtensionBridge {
    enum AuthState {
        case awaitingHello
        case pairingRequired
        case challenged(clientNonce: String, serverNonce: String, timeoutTask: Task<Void, Never>)
        case ready
    }

    // @unchecked: the `var` fields are written only while the bridge's `lock` is held (sessions live in `sessions`).
    final class ExtensionSession: @unchecked Sendable {
        let id: String
        let connection: NWConnection
        var authState: AuthState
        var profileName: String
        var extensionVersion: String
        var tabCount: Int
        var streamingTabId: Int?
        var streamingUrl: String?
        var streamingTitle: String?
        let acceptedAt = Date()
        var extensionId: String?
        var instanceId: String?
        var health: ChromeExtensionHealth?
        var capabilities: Set<String> = []
        var syncedSiteRules: TargetRules? = nil
        var frameEpochByTab: [Int: UInt64] = [:]
        var privateTabs: Set<Int> = []
        var loadingTabs: Set<Int> = []
        var previewActivities: [Int: BrowserPreviewActivity] = [:]
        var targetInstanceId: String { instanceId ?? id }
        /// True when the extension advertised `"site_rules"` in `hello.capabilities`.
        var supportsSiteRules: Bool { capabilities.contains("site_rules") }
        /// True when the extension advertised `"cdp_ax"` in `hello.capabilities`.
        var supportsCDPAX: Bool { capabilities.contains("cdp_ax") }
        /// Set from hello (`browser`) and the running apps; Google Chrome for extensions that predate the field.
        var browser = NativeBrowserSiteRules.googleChrome

        var ownershipKey: String { instanceId ?? profileName }

        /// The bridge port the extension dialed (the legacy 49222 for extensions before 1.4.0).
        let bridgePort: UInt16

        init(id: String, connection: NWConnection, bridgePort: UInt16) {
            self.id = id
            self.connection = connection
            self.bridgePort = bridgePort
            self.authState = .awaitingHello
            self.profileName = "Chrome"
            self.extensionVersion = "0.1.0"
            self.tabCount = 0
            self.streamingTabId = nil
            self.streamingUrl = nil
            self.streamingTitle = nil
        }

        var isReady: Bool {
            if case .ready = authState {
                return true
            }
            return false
        }

        var isPairingRequired: Bool {
            if case .pairingRequired = authState {
                return true
            }
            return false
        }

        func cancelChallengeTimeout() {
            if case .challenged(_, _, let task) = authState {
                task.cancel()
            }
        }

        var status: BrowserProfileStatus {
            BrowserProfileStatus(
                id: id,
                profileName: profileName,
                extensionVersion: extensionVersion,
                tabCount: tabCount,
                streamingTabId: streamingTabId,
                streamingUrl: streamingUrl,
                streamingTitle: streamingTitle,
                extensionId: extensionId,
                extensionSource: health?.source.rawValue,
                bundledExtensionVersion: health?.bundledVersion,
                extensionOutdated: health?.outdated,
                extensionReloadable: health?.reloadable,
                extensionNote: health?.note,
                browserName: browser.appName,
                browserBundleId: browser.bundleId,
                bridgePort: bridgePort
            )
        }
    }

    struct PendingRequest {
        let sessionId: String
        let continuation: CheckedContinuation<BridgeResponse, Never>
        let timeoutTask: Task<Void, Never>
        let checksReservation: Bool
        let operationId: String?
        let tabId: Int?
        let taskId: String?
        let agentName: String?
        let consoleExtract: Bool
        let sendsCancel: Bool
        let recorderCommand: String?
        let recorderId: String?
        let tracksPreview: Bool
        let axDiffMode: BrowserAXDiffMode
        let includeOffscreen: Bool
        var previewHasStarted = false
    }

    // MARK: - Connection Management

    func acceptConnection(_ connection: NWConnection, bridgePort: UInt16) {
        let sessionId = UUID().uuidString
        let session = ExtensionSession(id: sessionId, connection: connection, bridgePort: bridgePort)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.lock()
                let prevPending = self.pendingPairingProfilesLocked()
                var evictedSessions: [ExtensionSession] = []
                if self.sessions[sessionId] == nil {
                    self.sessions[sessionId] = session
                    self.sessionOrder.append(sessionId)

                    var unreadyIds = self.sessionOrder.filter { id in
                        guard let candidate = self.sessions[id] else { return false }
                        return !candidate.isReady
                    }
                    while unreadyIds.count > Self.maxUnreadySessions {
                        let oldestId = unreadyIds.removeFirst()
                        if let evicted = self.sessions.removeValue(forKey: oldestId) {
                            self.sessionOrder.removeAll { $0 == oldestId }
                            evictedSessions.append(evicted)
                        }
                    }
                }
                let pairingChanged = prevPending != self.pendingPairingProfilesLocked()
                let pairingHandler = pairingChanged ? self._onPairingStateChanged : nil
                self.lock.unlock()

                for evicted in evictedSessions {
                    evicted.cancelChallengeTimeout()
                    evicted.connection.cancel()
                }
                pairingHandler?()
                self.receiveNext(on: connection, sessionId: sessionId)
            case .failed(let error):
                self.handleDisconnect(sessionId: sessionId, reason: error.localizedDescription)
            case .cancelled:
                self.handleDisconnect(sessionId: sessionId, reason: "Connection cancelled")
            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    private func receiveNext(on connection: NWConnection, sessionId: String) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let error {
                self.handleDisconnect(sessionId: sessionId, reason: error.localizedDescription)
                return
            }

            let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if let wsMeta {
                switch wsMeta.opcode {
                case .close:
                    self.handleDisconnect(sessionId: sessionId, reason: "WebSocket closed")
                    return
                case .ping:
                    self.sendPongFrame(on: connection)
                case .text, .binary, .cont:
                    if let data, !data.isEmpty {
                        self.handleIncomingMessage(data, sessionId: sessionId)
                    }
                case .pong:
                    break
                @unknown default:
                    if let data, !data.isEmpty {
                        self.handleIncomingMessage(data, sessionId: sessionId)
                    }
                }
            } else if let data, !data.isEmpty {
                self.handleIncomingMessage(data, sessionId: sessionId)
            }

            if self.isSessionActive(sessionId) {
                self.receiveNext(on: connection, sessionId: sessionId)
            }
        }
    }

    private func handleDisconnect(sessionId: String, reason: String) {
        lock.lock()
        let prevPending = pendingPairingProfilesLocked()
        let removedSession = sessions.removeValue(forKey: sessionId)
        sessionOrder.removeAll { $0 == sessionId }

        var failedRequests: [PendingRequest] = []
        let keysToRemove = pendingRequests.compactMap { key, value in
            value.sessionId == sessionId ? key : nil
        }
        for key in keysToRemove {
            if let req = pendingRequests.removeValue(forKey: key) {
                failedRequests.append(req)
            }
        }

        let wasReady = removedSession?.isReady ?? false
        let wasStreaming = wasReady && removedSession?.streamingTabId != nil
        let removedTabId = removedSession?.streamingTabId
        let removedProfile = removedSession?.profileName ?? ""
        tabUrlsBySession.removeValue(forKey: sessionId)
        tabUrlPushSessions.remove(sessionId)
        lastActiveTabIdBySession.removeValue(forKey: sessionId)
        let sessionFramePrefix = "\(sessionId):"
        pendingPreviewFramesByKey = pendingPreviewFramesByKey.filter { !$0.key.hasPrefix(sessionFramePrefix) }
        if let instanceId = removedSession?.targetInstanceId {
            cachedFramesByTab = cachedFramesByTab.filter { $0.value.extensionInstanceId != instanceId }
        }
        let snapshot = readySessionsLocked().map(\.status)
        let pairingChanged = prevPending != pendingPairingProfilesLocked()
        let profilesHandler = wasReady ? _onProfilesChanged : nil
        let pairingHandler = pairingChanged ? _onPairingStateChanged : nil
        let stoppedHandler = _onBrowserStreamStopped
        let previewHandler = removedSession?.previewActivities.isEmpty == false ? _onBrowserPreviewChanged : nil
        let targetLost = onHandoffTargetLost
        lock.unlock()

        guard let removedSession else { return }
        axCompactor.reset(matchingPrefix: "\(removedSession.targetInstanceId):")
        previewHandler?()
        removedSession.cancelChallengeTimeout()
        removedSession.connection.cancel()
        for tabId in removedSession.privateTabs { targetLost?(removedSession.targetInstanceId, tabId) }
        revokeRecording(sessionId: sessionId, tabId: nil, reason: "disconnected")

        for req in failedRequests {
            req.timeoutTask.cancel()
            req.continuation.resume(returning: BridgeResponse(
                ok: false,
                error: RPCErrorPayload(
                    code: "EXTENSION_NOT_CONNECTED",
                    message: "Chrome extension disconnected: \(reason)"
                )
            ))
        }

        if wasStreaming {
            stoppedHandler?(removedProfile, removedTabId)
        }
        profilesHandler?(snapshot)
        pairingHandler?()
    }

    func expireChallenge(sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId],
              case .challenged = session.authState else {
            lock.unlock()
            return
        }
        sessions.removeValue(forKey: sessionId)
        sessionOrder.removeAll { $0 == sessionId }
        let connection = session.connection
        lock.unlock()

        connection.cancel()
    }

    private func isSessionActive(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessions[sessionId] != nil
    }
}
