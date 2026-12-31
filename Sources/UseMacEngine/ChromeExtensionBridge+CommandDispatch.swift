import Foundation
import UseMacProtocol
import Network

extension ChromeExtensionBridge {
    // MARK: - Profile Matching & Command Dispatch

    func readySessionsLocked() -> [ExtensionSession] {
        sessionOrder.compactMap { id in
            guard let session = sessions[id], session.isReady else { return nil }
            return session
        }
    }

    func pendingPairingProfilesLocked() -> [String] {
        sessionOrder.compactMap { id in
            guard let session = sessions[id], session.isPairingRequired else { return nil }
            return session.profileName
        }
    }

    func resolveSessionLocked(profileQuery: String?) -> ExtensionSession? {
        if let boundId = UseMacEngineService.activeHandoffBrowserSessionId {
            return sessions[boundId].flatMap { $0.isReady ? $0 : nil }
        }
        let ordered = readySessionsLocked()
        guard !ordered.isEmpty else { return nil }

        let trimmed = profileQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let query = trimmed, !query.isEmpty else {
            return ordered.first
        }

        // 0. Exact match on the extension instance key. Task tabs are recorded under `ownershipKey` (the instance id
        // when the extension sends one), and the task scope aims later commands at that key; it is also the only
        // identity that tells apart two profiles with the same name.
        if let keyed = ordered.first(where: { $0.instanceId == query }) {
            return keyed
        }

        let lower = query.lowercased()

        // 1. Exact case-insensitive match on profileName
        if let exact = ordered.first(where: { $0.profileName.lowercased() == lower }) {
            return exact
        }

        // 2. Substring match on profileName
        if let partial = ordered.first(where: { $0.profileName.lowercased().contains(lower) }) {
            return partial
        }

        // 3. Fallback if only 1 ready session is connected
        if ordered.count == 1 {
            return ordered.first
        }

        return nil
    }

    func sendCommand<Command: Encodable>(
        profileQuery: String?,
        timeoutSeconds: TimeInterval? = nil,
        sendCancelOnTimeout: Bool = false,
        cancelTabId: Int? = nil,
        cancelByRequestId: Bool = false,
        targetSessionId: String? = nil,
        requiredCapability: String? = nil,
        checksReservation: Bool = false,
        consoleExtract: Bool = false,
        recorderCommand: String? = nil,
        recorderId: String? = nil,
        tracksPreview: Bool = false,
        axDiffMode: BrowserAXDiffMode = .auto,
        includeOffscreen: Bool = false,
        buildCommand: (String) -> Command
    ) async -> BridgeResponse {
        let requestId = UUID().uuidString
        let command = buildCommand(requestId)

        let agentName = tracksPreview ? TaskActivityContext.agentName : nil
        let payload = BrowserCommandEnvelope(command: command, agentName: agentName)
        guard let payloadData = try? encoder.encode(payload) else {
            return BridgeResponse(
                ok: false,
                error: RPCErrorPayload(code: "ENCODING_FAILED", message: "Failed to encode browser command")
            )
        }

        return await withCheckedContinuation { continuation in
            lock.lock()
            let effectiveTimeout = timeoutSeconds ?? _baseCommandTimeoutSeconds
            let target: ExtensionSession?
            if let targetSessionId = targetSessionId ?? UseMacEngineService.activeHandoffBrowserSessionId {
                target = sessions[targetSessionId].flatMap { $0.isReady ? $0 : nil }
            } else {
                target = resolveSessionLocked(profileQuery: profileQuery)
            }
            guard let session = target else {
                let readyCount = readySessionsLocked().count
                let hasPairingRequired = sessions.values.contains { $0.isPairingRequired }
                let port = _listeningPort == 0 ? configuredPort : _listeningPort
                let listenerFailing = primaryListenerFailingLocked
                lock.unlock()

                if readyCount == 0 && hasPairingRequired {
                    continuation.resume(returning: BridgeResponse(
                        ok: false,
                        error: RPCErrorPayload(
                            code: "EXTENSION_NOT_PAIRED",
                            message: Self.notPairedMessage
                        )
                    ))
                    return
                }

                let msg: String
                if readyCount == 0, listenerFailing, let problem = listenerStatus().problemSummary {
                    msg = problem
                } else if readyCount == 0 {
                    msg = "No Chrome extension connected on 127.0.0.1:\(port). Install/load UseMac Browser Bridge in Chrome."
                } else {
                    msg = "No Chrome extension profile matched '\(profileQuery ?? "")'"
                }
                continuation.resume(returning: BridgeResponse(
                    ok: false,
                    error: RPCErrorPayload(code: "EXTENSION_NOT_CONNECTED", message: msg)
                ))
                return
            }

            if let error = UseMacEngineService.activeHandoffExecution?.failure {
                lock.unlock()
                continuation.resume(returning: BridgeResponse(ok: false, error: error))
                return
            }
            if let requiredCapability, !session.capabilities.contains(requiredCapability) {
                lock.unlock()
                continuation.resume(returning: Self.unsupportedCapability(requiredCapability, version: session.extensionVersion))
                return
            }
            let operationId = UseMacEngineService.activeHandoffOperationId
            if checksReservation, let refusal = reservationRefusalLocked(session: session, tabId: cancelTabId, excluding: operationId) {
                lock.unlock()
                continuation.resume(returning: refusal)
                return
            }
            let connection = session.connection
            let sessionId = session.id
            let sleepNs = UInt64(max(0.01, effectiveTimeout) * 1_000_000_000.0)
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: sleepNs)
                guard !Task.isCancelled else { return }
                self?.handleCommandTimeout(
                    requestId: requestId,
                    sessionId: sessionId,
                    timeoutSeconds: effectiveTimeout,
                    sendCancel: sendCancelOnTimeout,
                    cancelTabId: cancelTabId,
                    cancelByRequestId: cancelByRequestId
                )
            }
            pendingRequests[requestId] = PendingRequest(
                sessionId: sessionId,
                continuation: continuation,
                timeoutTask: timeoutTask,
                checksReservation: checksReservation,
                operationId: operationId,
                tabId: cancelTabId,
                taskId: TaskActivityContext.taskId,
                agentName: TaskActivityContext.agentName,
                consoleExtract: consoleExtract,
                sendsCancel: sendCancelOnTimeout,
                recorderCommand: recorderCommand,
                recorderId: recorderId,
                tracksPreview: tracksPreview,
                axDiffMode: axDiffMode,
                includeOffscreen: includeOffscreen
            )
            // Queue the command before releasing the pending-request lock, so a racing cancellation cannot
            // reach the socket before the request it cancels.
            sendTextData(payloadData, on: connection)
            lock.unlock()
        }
    }

    private func handleCommandTimeout(
        requestId: String,
        sessionId: String,
        timeoutSeconds: TimeInterval,
        sendCancel: Bool,
        cancelTabId: Int?,
        cancelByRequestId: Bool
    ) {
        lock.lock()
        let entry = pendingRequests.removeValue(forKey: requestId)
        let previewHandler = entry == nil ? nil : endPreviewRequestLocked(requestId, sessionId: sessionId, terminateSession: sendCancel)
        let cancelConnection: NWConnection?
        if entry != nil && sendCancel, let session = sessions[sessionId], session.isReady {
            cancelConnection = session.connection
        } else {
            cancelConnection = nil
        }
        lock.unlock()

        guard let entry else { return }
        previewHandler?()
        if let cancelConnection {
            sendEncodable(
                CancelWireMessage(tabId: cancelTabId, requestId: cancelByRequestId ? requestId : nil),
                on: cancelConnection
            )
        }
        entry.timeoutTask.cancel()
        let timeoutLabel = timeoutSeconds.rounded() == timeoutSeconds
            ? "\(Int(timeoutSeconds))s"
            : String(format: "%.2fs", timeoutSeconds)
        entry.continuation.resume(returning: BridgeResponse(
            ok: false,
            error: RPCErrorPayload(
                code: "EXTENSION_TIMEOUT",
                message: "Chrome extension did not respond within \(timeoutLabel)"
            )
        ))
    }

    func completePendingRequest(id: String, sessionId: String, response: BridgeResponse) {
        lock.lock()
        guard pendingRequests[id]?.sessionId == sessionId,
              let entry = pendingRequests.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        let previewHandler = endPreviewRequestLocked(
            id,
            sessionId: sessionId,
            terminateSession: Self.shouldTerminatePreview(on: response)
        )
        lock.unlock()

        previewHandler?()
        entry.timeoutTask.cancel()
        entry.continuation.resume(returning: response)
    }

    func sendAuthFailedAndClose(reason: String, on connection: NWConnection) {
        guard let data = try? encoder.encode(AuthFailedWireMessage(reason: reason)) else {
            connection.cancel()
            return
        }
        let textMetadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let textContext = NWConnection.ContentContext(identifier: "usemac-ws-auth-failed", metadata: [textMetadata])
        connection.send(content: data, contentContext: textContext, isComplete: true, completion: .contentProcessed { _ in
            let closeMetadata = NWProtocolWebSocket.Metadata(opcode: .close)
            closeMetadata.closeCode = .protocolCode(.policyViolation)
            let closeContext = NWConnection.ContentContext(
                identifier: "usemac-ws-close",
                expiration: 0,
                priority: 0.5,
                isFinal: true,
                metadata: [closeMetadata]
            )
            connection.send(content: nil, contentContext: closeContext, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
        })
        queue.asyncAfter(deadline: .now() + 2) {
            connection.cancel()
        }
    }

    func sendEncodable<T: Encodable>(_ value: T, on connection: NWConnection) {
        guard let data = try? encoder.encode(value) else { return }
        sendTextData(data, on: connection)
    }

    private func sendTextData(_ data: Data, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "usemac-ws-text", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    func sendPongFrame(on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .pong)
        let context = NWConnection.ContentContext(identifier: "usemac-ws-pong", metadata: [metadata])
        connection.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }
}

/// Add the agent label to previewable commands without changing the existing command shape.
private struct BrowserCommandEnvelope<Command: Encodable>: Encodable {
    let command: Command
    let agentName: String?

    private enum CodingKeys: String, CodingKey { case agentName }

    func encode(to encoder: Encoder) throws {
        try command.encode(to: encoder)
        if let agentName {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(agentName, forKey: .agentName)
        }
    }
}
