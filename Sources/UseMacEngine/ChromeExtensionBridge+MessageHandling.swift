import Foundation
import UseMacProtocol
import Network

extension ChromeExtensionBridge {
    // MARK: - Message Handling

    func handleIncomingMessage(_ data: Data, sessionId: String) {
        guard let message = try? decoder.decode(IncomingMessage.self, from: data) else {
            return
        }

        switch message {
        case .hello(let payload):
            handleHello(payload, sessionId: sessionId)

        case .auth(let payload):
            handleAuth(payload, sessionId: sessionId)

        case .profileInfo(let payload):
            guard let payload else { return }
            handleProfileInfo(payload, sessionId: sessionId)

        case .ping:
            lock.lock()
            let conn = sessions[sessionId]?.connection
            lock.unlock()
            if let conn {
                sendEncodable(PongWireMessage(), on: conn)
            }

        case .tabActivity(let payload):
            if let payload { handleTabActivity(payload, sessionId: sessionId) }

        case .frame(let payload):
            guard let payload else { return }
            handleFrame(payload, sessionId: sessionId)

        case .cursor(let payload):
            guard let payload else { return }
            handleCursor(payload, sessionId: sessionId)

        case .streamStopped(let payload):
            handleStreamStopped(payload, sessionId: sessionId)

        case .stopRequested(let payload):
            handleStopRequested(payload, sessionId: sessionId)

        case .handoffDecision(let payload):
            handleHandoffDecision(payload, sessionId: sessionId)

        case .tabUrl(let payload):
            guard let payload else { return }
            handleTabUrl(payload, sessionId: sessionId)

        case .tabsSnapshot(let payload):
            guard let payload else { return }
            handleTabsSnapshot(payload, sessionId: sessionId)

        case .response(let payload):
            if let payload {
                handleResponse(payload, sessionId: sessionId)
            } else if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = object["id"] as? String, !id.isEmpty {
                completePendingRequest(
                    id: id,
                    sessionId: sessionId,
                    response: BridgeResponse(
                        ok: false,
                        error: RPCErrorPayload(code: "INVALID_REQUEST", message: "Invalid extension response payload.")
                    )
                )
            }

        case .recordAck(let payload):
            if let payload { handleRecordAck(payload, sessionId: sessionId) }

        case .recordedEvent(let payload):
            if let payload { handleRecordedEvent(payload.event, sessionId: sessionId) }

        case .recordRevoked(let payload):
            if let payload { handleRecordRevoked(payload, sessionId: sessionId) }

        case .unknown:
            break
        }
    }

    private func handleTabsSnapshot(_ payload: TabsSnapshotPayload, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        tabUrlPushSessions.insert(sessionId)
        var map: [Int: CachedTabURL] = [:]
        var loadingTabs: Set<Int> = []
        var activeUsemacTabId: Int?
        var anyUsemacTabId: Int?
        for item in payload.tabs ?? [] {
            let url = item.url ?? ""
            let isLoading = item.loading == true
            map[item.tabId] = CachedTabURL(url: url, loading: isLoading)
            if isLoading {
                loadingTabs.insert(item.tabId)
            }
            if item.usemac == true {
                if item.active == true { activeUsemacTabId = item.tabId }
                anyUsemacTabId = item.tabId
            }
        }
        tabUrlsBySession[sessionId] = map
        session.loadingTabs = loadingTabs
        let validLastTabId = payload.lastTabId.flatMap { last in
            (payload.tabs == nil || map[last] != nil) ? last : nil
        }
        // Track ONLY UseMac's last/owned tab — never Chrome's personal active tab!
        if let tabId = validLastTabId ?? activeUsemacTabId ?? anyUsemacTabId {
            lastActiveTabIdBySession[sessionId] = tabId
        } else {
            lastActiveTabIdBySession.removeValue(forKey: sessionId)
        }
        lock.unlock()
    }

    private func bumpFrameEpochLocked(session: ExtensionSession, tabId: Int) {
        session.frameEpochByTab[tabId, default: 0] &+= 1
        pendingPreviewFramesByKey.removeValue(forKey: "\(session.id):\(tabId)")
    }

    private func handleTabUrl(_ payload: TabUrlPayload, sessionId: String) {
        var removedPostWork: (
            tabKey: String,
            instanceId: String,
            tabId: Int,
            previewHandler: (@Sendable () -> Void)?,
            profilesHandler: (@Sendable ([BrowserProfileStatus]) -> Void)?,
            snapshot: [BrowserProfileStatus],
            lost: (@Sendable (String, Int) -> Void)?
        )?
        var navigationResetTabKey: String?

        lock.lock()
        guard let session = sessions[sessionId], session.isReady, let tabId = payload.tabId else {
            lock.unlock()
            return
        }
        let profileKey = sessionId
        let instanceId = session.targetInstanceId
        tabUrlPushSessions.insert(profileKey)
        if payload.removed == true {
            tabUrlsBySession[profileKey]?.removeValue(forKey: tabId)
            if lastActiveTabIdBySession[profileKey] == tabId {
                lastActiveTabIdBySession.removeValue(forKey: profileKey)
            }
            session.loadingTabs.remove(tabId)
            bumpFrameEpochLocked(session: session, tabId: tabId)
            dropFramesLocked(tabId: tabId, instanceId: instanceId)
            let changed = session.previewActivities.removeValue(forKey: tabId) != nil
            let previewHandler = changed ? _onBrowserPreviewChanged : nil
            let wasStreaming = session.streamingTabId == tabId
            if wasStreaming {
                session.streamingTabId = nil
                session.streamingUrl = nil
                session.streamingTitle = nil
            }
            let profilesHandler = wasStreaming ? _onProfilesChanged : nil
            let snapshot = wasStreaming ? readySessionsLocked().map(\.status) : []
            let lost = onHandoffTargetLost
            removedPostWork = (
                tabKey: "\(instanceId):\(tabId)",
                instanceId: instanceId,
                tabId: tabId,
                previewHandler: previewHandler,
                profilesHandler: profilesHandler,
                snapshot: snapshot,
                lost: lost
            )
        } else {
            let existing = tabUrlsBySession[profileKey]?[tabId]
            let previousUrl = existing?.url ?? ""
            let hasPendingUrl = payload.pendingUrl?.isEmpty == false
            // Never clear `loading` when `payload.loading == nil`; treat non-empty `pendingUrl` as loading.
            let isLoading: Bool
            if payload.loading == true || hasPendingUrl {
                isLoading = true
            } else if payload.loading == false {
                isLoading = false
            } else {
                isLoading = existing?.loading ?? session.loadingTabs.contains(tabId)
            }

            let resolved: String
            if isLoading {
                session.loadingTabs.insert(tabId)
                resolved = (payload.pendingUrl?.isEmpty == false ? payload.pendingUrl : payload.url)
                    ?? existing?.url
                    ?? ""
            } else {
                session.loadingTabs.remove(tabId)
                resolved = (payload.url?.isEmpty == false ? payload.url : payload.pendingUrl)
                    ?? existing?.url
                    ?? ""
            }
            tabUrlsBySession[profileKey, default: [:]][tabId] = CachedTabURL(url: resolved, loading: isLoading)

            if payload.loading == true || BrowserAXCompactor.didNavigateDocument(from: previousUrl, to: resolved) {
                navigationResetTabKey = "\(instanceId):\(tabId)"
            }
        }
        lock.unlock()

        if let removed = removedPostWork {
            axCompactor.reset(tabKey: removed.tabKey)
            removed.previewHandler?()
            removed.profilesHandler?(removed.snapshot)
            removed.lost?(removed.instanceId, removed.tabId)
            revokeRecording(sessionId: sessionId, tabId: removed.tabId, reason: "closed")
        } else if let tabKey = navigationResetTabKey {
            axCompactor.reset(tabKey: tabKey)
        }
    }

    private func handleProfileInfo(_ payload: ProfileInfoPayload, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }

        let previousName = session.profileName
        var changed = false
        if let rawName = payload.profileName {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = trimmed.isEmpty ? "Chrome" : trimmed
            if session.profileName != resolvedName {
                session.profileName = resolvedName
                changed = true
            }
        }
        if let count = payload.tabCount {
            let sanitized = max(0, count)
            if session.tabCount != sanitized {
                session.tabCount = sanitized
                changed = true
            }
        }

        let snapshot = changed ? readySessionsLocked().map(\.status) : []
        let profilesHandler = changed ? _onProfilesChanged : nil
        let resolvedName = session.profileName
        let ownershipKey = session.ownershipKey
        let connection = session.connection
        let provider = resolvedName != previousName ? _ownedTabIdsProvider : nil
        lock.unlock()

        if let owned = provider?(ownershipKey), !owned.isEmpty {
            sendEncodable(SyncOwnedTabsWireMessage(tabIds: owned), on: connection)
        }
        if changed {
            profilesHandler?(snapshot)
        }
    }

    private func handleFrame(_ payload: FramePayload, sessionId: String) {
        guard payload.jpegBase64 != nil else {
            return
        }
        let coalescingKey = "\(sessionId):\(payload.tabId ?? -1)"
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        let epoch = payload.tabId.map { session.frameEpochByTab[$0] ?? 0 } ?? 0
        let pendingFrame = PendingPreviewFrame(payload: payload, sessionId: sessionId, epoch: epoch)
        if activePreviewFrameKeys.contains(coalescingKey) {
            // Latest-frame coalescing (drop-if-busy): replace older queued frame without blocking bridge queue.
            pendingPreviewFramesByKey[coalescingKey] = pendingFrame
            lock.unlock()
            return
        }
        activePreviewFrameKeys.insert(coalescingKey)
        lock.unlock()

        previewQueue.async { [weak self] in
            self?.drainPreviewFrames(initial: pendingFrame, key: coalescingKey)
        }
    }

    private func drainPreviewFrames(initial: PendingPreviewFrame, key: String) {
        var current = initial
        while true {
            processFrameOffQueue(current.payload, sessionId: current.sessionId, expectedEpoch: current.epoch)
            lock.lock()
            if let next = pendingPreviewFramesByKey.removeValue(forKey: key) {
                lock.unlock()
                current = next
            } else {
                activePreviewFrameKeys.remove(key)
                lock.unlock()
                return
            }
        }
    }

    private func processFrameOffQueue(_ payload: FramePayload, sessionId: String, expectedEpoch: UInt64) {
        guard let b64 = payload.jpegBase64,
              let jpegData = Data(base64Encoded: b64) else {
            return
        }
        // A page the user's rules block, or a frame from a denied browser, is never cached or previewed, and its
        // stream stops.
        lock.lock()
        let sessionBrowser = sessions[sessionId]?.browser ?? NativeBrowserSiteRules.googleChrome
        lock.unlock()
        if Self.targetRulesBlockFrame(url: payload.url, browser: sessionBrowser) {
            stopStream(tabId: payload.tabId, targetSessionId: sessionId)
            return
        }

        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        if let tabId = payload.tabId {
            guard (session.frameEpochByTab[tabId] ?? 0) == expectedEpoch else {
                lock.unlock()
                return
            }
            if session.privateTabs.contains(tabId) || _isTargetReserved?(session.targetInstanceId, tabId) == true {
                lock.unlock()
                return
            }
        }
        let previewOperation = previewOperationForFrameLocked(session: session, tabId: payload.tabId, requestId: payload.requestId)
        guard payload.requestId == nil || previewOperation != nil else {
            lock.unlock()
            return
        }
        let changed = session.streamingTabId != payload.tabId
            || session.streamingUrl != payload.url
            || session.streamingTitle != payload.title
        session.streamingTabId = payload.tabId
        session.streamingUrl = payload.url
        session.streamingTitle = payload.title

        let profileName = (payload.profileName?.isEmpty == false ? payload.profileName! : session.profileName)
        let title = payload.title ?? session.streamingTitle ?? ""
        let width = max(1, payload.viewportWidth ?? 1280)
        let height = max(1, payload.viewportHeight ?? 800)

        let cached = CachedBrowserFrame(
            jpegData: jpegData,
            viewportWidth: width,
            viewportHeight: height,
            profileName: profileName,
            tabId: payload.tabId,
            url: payload.url ?? session.streamingUrl,
            title: title,
            capturedAt: Date(),
            showsIndicator: payload.indicator == true,
            extensionInstanceId: session.targetInstanceId,
            browser: session.browser
        )
        let frameKey = "\(session.targetInstanceId):\(payload.tabId ?? -1)"
        cachedFramesByTab[frameKey] = cached
        if cachedFramesByTab.count > 12 {
            let oldestKey = cachedFramesByTab.min { $0.value.capturedAt < $1.value.capturedAt }?.key
            if let oldestKey { cachedFramesByTab.removeValue(forKey: oldestKey) }
        }

        let previewHandler = _onBrowserPreviewFrame
        let frameHandler = _onBrowserFrame
        let profilesHandler = changed ? _onProfilesChanged : nil
        let snapshot = changed ? readySessionsLocked().map(\.status) : []
        lock.unlock()

        if changed {
            profilesHandler?(snapshot)
        }
        frameHandler?(payload.tabId, jpegData, width, height, profileName, title)
        // Human-facing live preview accepts screencast frames even when the tab indicator pill is on screen,
        // so the extension never needs to hide/blink the pill. `cached.showsIndicator` still prevents agent vision/diff
        // from reusing indicator frames.
        if let previewOperation { previewHandler?(previewOperation, cached) }
    }

    private func handleCursor(_ payload: CursorPayload, sessionId: String) {
        guard let x = payload.x, let y = payload.y else { return }
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        let resolvedTabId = payload.tabId ?? session.streamingTabId
        let profileName = session.profileName
        let handler = _onBrowserCursor
        let previewOperation = previewOperationForCursorLocked(session: session, tabId: payload.tabId, requestId: payload.requestId)
        let previewHandler = _onBrowserPreviewCursor
        lock.unlock()

        let event = BrowserCursorEvent(
            tabId: resolvedTabId,
            profileName: profileName,
            x: x,
            y: y,
            viewportWidth: payload.viewportWidth ?? 1280,
            viewportHeight: payload.viewportHeight ?? 800,
            phase: payload.phase ?? "move",
            label: payload.label
        )
        handler?(event)
        if let previewOperation { previewHandler?(previewOperation, event) }
    }

    private func handleStreamStopped(_ payload: StreamStoppedPayload?, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        let stoppedTabId = payload?.tabId ?? session.streamingTabId
        let changed: Bool
        if let tabId = payload?.tabId {
            changed = session.previewActivities.removeValue(forKey: tabId) != nil
        } else {
            changed = !session.previewActivities.isEmpty
            session.previewActivities.removeAll()
        }
        let previewHandler = changed ? _onBrowserPreviewChanged : nil
        let instanceId = session.targetInstanceId
        let cancelHandler = _onUserCancelledDebugger
        let targetLost = onHandoffTargetLost
        if let stoppedTabId, payload?.reason == "closed" || payload?.reason == "canceled_by_user" {
            bumpFrameEpochLocked(session: session, tabId: stoppedTabId)
            dropFramesLocked(tabId: stoppedTabId, instanceId: session.targetInstanceId)
        }
        let profileName = session.profileName
        if payload?.tabId == nil || session.streamingTabId == payload?.tabId {
            session.streamingTabId = nil
            session.streamingUrl = nil
            session.streamingTitle = nil
        }
        let snapshot = readySessionsLocked().map(\.status)
        let profilesHandler = _onProfilesChanged
        let stoppedHandler = _onBrowserStreamStopped
        let pausedHandler = _onBrowserStreamPaused
        let endedHandler = _onTabStreamEnded
        lock.unlock()

        previewHandler?()
        if let stoppedTabId, payload?.reason == "canceled_by_user" || payload?.reason == "closed" {
            if payload?.reason == "canceled_by_user" { cancelHandler?(instanceId, stoppedTabId) }
            else { targetLost?(instanceId, stoppedTabId) }
            revokeRecording(sessionId: sessionId, tabId: stoppedTabId, reason: payload?.reason ?? "closed")
        }
        profilesHandler?(snapshot)
        if let tabId = payload?.tabId {
            endedHandler?(profileName, tabId, payload?.reason)
        }
        let stillOpen = payload?.reason == "idle" || payload?.reason == "evicted"
        if stillOpen, let stoppedTabId, let pausedHandler {
            pausedHandler(profileName, stoppedTabId)
        } else {
            stoppedHandler?(profileName, stoppedTabId)
        }
    }

    private func handleResponse(_ payload: ResponsePayload, sessionId: String) {
        let downloadsExtract = payload.extractResult.flatMap { $0.isDownloads ? $0 : nil }
        let pageURL = downloadsExtract == nil ? (payload.url ?? payload.extractResult?.url) : nil
        lock.lock()
        guard let session = sessions[sessionId],
              session.isReady,
              let pending = pendingRequests[payload.id], pending.sessionId == sessionId, pending.recorderCommand == nil else {
            lock.unlock()
            return
        }
        if pending.checksReservation,
           let tabId = payload.tabId ?? pending.tabId,
           let refusal = reservationRefusalLocked(session: session, tabId: tabId, excluding: pending.operationId) {
            lock.unlock()
            completePendingRequest(id: payload.id, sessionId: sessionId, response: refusal)
            return
        }
        let ownershipKey = session.ownershipKey
        let targetInstanceId = session.targetInstanceId
        let sessionBrowser = session.browser
        let requestedAXDiffMode = pending.axDiffMode
        let includeOffscreen = pending.includeOffscreen
        let expectedEpoch: UInt64 = payload.tabId.map { session.frameEpochByTab[$0] ?? 0 } ?? 0
        if downloadsExtract == nil {
            if let listedTabs = payload.tabs {
                var map = tabUrlsBySession[sessionId] ?? [:]
                for tab in listedTabs {
                    map[tab.tabId] = CachedTabURL(url: tab.url, loading: tab.status == "loading")
                }
                tabUrlsBySession[sessionId] = map
                if let resolvedTarget = Self.commandTargetTab(requested: nil, lastTabId: payload.tabId, in: listedTabs) {
                    lastActiveTabIdBySession[sessionId] = resolvedTarget.tabId
                }
            } else if let tabId = payload.tabId {
                if payload.ok {
                    lastActiveTabIdBySession[sessionId] = tabId
                }
                let responseStillLoading = payload.deferredMutationsForRule?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() == "loading"
                if responseStillLoading {
                    session.loadingTabs.insert(tabId)
                } else {
                    session.loadingTabs.remove(tabId)
                }
                if let pageURL, !pageURL.isEmpty {
                    tabUrlsBySession[sessionId, default: [:]][tabId] = CachedTabURL(url: pageURL, loading: responseStillLoading)
                }
            }
        }
        lock.unlock()

        // A result from a page the user's rules block is dropped before its screenshot is written or cached.
        let rules = TargetRulesStore.shared.rules
        if let blocked = Self.targetRulesResultRefusal(
            url: pageURL,
            tabId: downloadsExtract == nil ? payload.tabId : nil,
            profileName: payload.profileName,
            rules: rules,
            browser: sessionBrowser
        ) {
            completePendingRequest(id: payload.id, sessionId: sessionId, response: blocked)
            return
        }

        if let downloadsExtract {
            // A profile-level result never returns or caches tab-scoped data, even from an older extension.
            let response = BridgeResponse(
                ok: payload.ok,
                profileName: payload.profileName,
                extractResult: downloadsExtract.publicResult(rules: rules),
                error: payload.error
            )
            completePendingRequest(id: payload.id, sessionId: sessionId, response: response)
            return
        }

        // Apply shared extract filtering (downloads, console provenance + redaction, network URL rules)
        // to both top-level `extractResult` and every compound `actionResult.stepResults[i].extractResult`.
        let filteredExtractResult = payload.extractResult.map {
            Self.filterExtractResult($0.publicResult(rules: rules), forceConsole: pending.consoleExtract, rules: rules)
        }

        var actionResult = payload.actionResult
        if var result = actionResult {
            result.consoleErrors = Self.filteredBatchConsole(result.consoleErrors, pageURL: pageURL, rules: rules)
            for index in result.stepResults.indices {
                if let path = result.stepResults[index].downloadPath {
                    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if ["http://", "https://", "blob:", "data:", "javascript:"].contains(where: trimmed.hasPrefix) {
                        result.stepResults[index].downloadPath = nil
                    }
                }
                if let stepExtract = result.stepResults[index].extractResult {
                    let filteredStep = Self.filterExtractResult(stepExtract, forceConsole: false, rules: rules)
                    result.stepResults[index].extractResult = filteredStep
                    result.stepResults[index].message = Self.summaryMessage(for: filteredStep)
                } else if result.stepResults[index].action == .extract, result.stepResults[index].success {
                    if rules.blocksBrowser || rules.hasSiteRules {
                        result.stepResults[index].message = nil
                    } else if let rawMsg = result.stepResults[index].message {
                        result.stepResults[index].message = AuditRedactor.sanitizeConsoleText(rawMsg)
                    }
                }
            }
            actionResult = result
        }

        var snapshotWithAX = payload.snapshot
        var compactedAX: BrowserCompactedAXResult?
        if let axNodes = payload.axNodes, !axNodes.isEmpty {
            let tabKey = "\(targetInstanceId):\(payload.tabId ?? -1)"
            let compacted = axCompactor.compact(
                tabKey: tabKey,
                url: pageURL ?? "",
                title: payload.title ?? payload.snapshot?.app.windowTitle ?? "",
                nodes: axNodes,
                mode: requestedAXDiffMode,
                includeOffscreen: includeOffscreen
            )
            compactedAX = compacted
            if !compacted.outline.isEmpty {
                snapshotWithAX?.axOutline = compacted.outline
                snapshotWithAX?.axOutlineIsDiff = compacted.isDiff
                if var result = actionResult, result.observation != nil {
                    result.observation?.axOutline = compacted.outline
                    result.observation?.axOutlineIsDiff = compacted.isDiff
                    actionResult = result
                }
            }
        }

        if let b64 = payload.screenshotBase64 {
            // Offload base64 JPEG decode + atomic disk write off the serial `ChromeExtensionBridge.queue`
            // so concurrent tabs' RPC responses are never head-of-line blocked by disk I/O.
            let finalExtract = filteredExtractResult
            let finalAction = actionResult
            let initialSnapshot = snapshotWithAX
            let finalCompactedAX = compactedAX
            let capturedAt = Date()
            ioQueue.async { [weak self] in
                guard let self else { return }
                var resolvedSnapshot = initialSnapshot
                var resolvedScreenshot: ScreenshotResult?
                var decodedData: Data?

                if let jpegData = Data(base64Encoded: b64) {
                    decodedData = jpegData
                    let dir = UseMacDefaults.captureDirectory
                    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                    let tabSuffix = payload.tabId.map(String.init) ?? "tab"
                    let fileName = "browser-\(tabSuffix)-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(4)).jpg"
                    let path = (dir as NSString).appendingPathComponent(fileName)
                    if (try? jpegData.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil {
                        resolvedSnapshot?.screenshotPath = path
                    }
                    let width = payload.screenshotWidth ?? Int(resolvedSnapshot?.pageState?.viewportWidth ?? 1280)
                    let height = payload.screenshotHeight ?? Int(resolvedSnapshot?.pageState?.viewportHeight ?? 800)
                    resolvedScreenshot = ScreenshotResult(
                        path: path,
                        mimeType: "image/jpeg",
                        width: width,
                        height: height,
                        byteCount: jpegData.count,
                        latencyMs: payload.screenshotLatencyMs ?? resolvedSnapshot?.latencyMs ?? 0,
                        base64Data: b64,
                        truncated: payload.screenshotTruncated == true ? true : nil
                    )
                    self.lock.lock()
                    if let activeSession = self.sessions[sessionId],
                       activeSession.isReady,
                       !Self.targetRulesBlockFrame(url: payload.url, browser: sessionBrowser) {
                        let tabEpochMatches = payload.tabId.map { (activeSession.frameEpochByTab[$0] ?? 0) == expectedEpoch } ?? true
                        let tabAllowed = payload.tabId.map {
                            !activeSession.privateTabs.contains($0) && self._isTargetReserved?(targetInstanceId, $0) != true
                        } ?? true
                        if tabEpochMatches && tabAllowed {
                            let frameKey = "\(targetInstanceId):\(payload.tabId ?? -1)"
                            let existing = self.cachedFramesByTab[frameKey]
                            if existing == nil || existing!.capturedAt <= capturedAt {
                                let cached = CachedBrowserFrame(
                                    jpegData: jpegData,
                                    viewportWidth: width,
                                    viewportHeight: height,
                                    profileName: payload.profileName ?? "Browser",
                                    tabId: payload.tabId,
                                    url: payload.url,
                                    title: payload.title ?? "",
                                    capturedAt: capturedAt,
                                    extensionInstanceId: targetInstanceId,
                                    browser: sessionBrowser
                                )
                                self.cachedFramesByTab[frameKey] = cached
                                if self.cachedFramesByTab.count > 12,
                                   let oldestKey = self.cachedFramesByTab.min(by: { $0.value.capturedAt < $1.value.capturedAt })?.key {
                                    self.cachedFramesByTab.removeValue(forKey: oldestKey)
                                }
                            }
                        }
                    }
                    self.lock.unlock()
                }

                let response = BridgeResponse(
                    ok: payload.ok,
                    tabId: payload.tabId,
                    profileName: payload.profileName,
                    url: payload.url,
                    title: payload.title,
                    tabs: payload.tabs,
                    extractResult: finalExtract,
                    screenshot: resolvedScreenshot,
                    snapshot: resolvedSnapshot,
                    actionResult: finalAction,
                    error: payload.error,
                    windowId: payload.windowId,
                    restricted: payload.restricted,
                    closedTabs: payload.closedTabs,
                    keptTabs: payload.keptTabs,
                    ownershipKey: ownershipKey,
                    createdTab: payload.createdTab,
                    screenshotData: decodedData,
                    deferredMutationsForRule: payload.deferredMutationsForRule,
                    axNodes: payload.axNodes,
                    axCompacted: finalCompactedAX
                )
                self.completePendingRequest(id: payload.id, sessionId: sessionId, response: response)
            }
            return
        }

        let response = BridgeResponse(
            ok: payload.ok,
            tabId: payload.tabId,
            profileName: payload.profileName,
            url: payload.url,
            title: payload.title,
            tabs: payload.tabs,
            extractResult: filteredExtractResult,
            screenshot: nil,
            snapshot: snapshotWithAX,
            actionResult: actionResult,
            error: payload.error,
            windowId: payload.windowId,
            restricted: payload.restricted,
            closedTabs: payload.closedTabs,
            keptTabs: payload.keptTabs,
            ownershipKey: ownershipKey,
            createdTab: payload.createdTab,
            screenshotData: nil,
            deferredMutationsForRule: payload.deferredMutationsForRule,
            axNodes: payload.axNodes,
            axCompacted: compactedAX
        )
        completePendingRequest(id: payload.id, sessionId: sessionId, response: response)
    }

    /// Applies `TargetRules` filtering and secret sanitization to any `BrowserExtractResult`
    /// (both top-level `browser_extract` and compound `actionResult.stepResults[i].extractResult`).
    static func filterExtractResult(
        _ result: BrowserExtractResult,
        forceConsole: Bool = false,
        rules: TargetRules
    ) -> BrowserExtractResult {
        var ext = result
        let mode = ext.mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if rules.blocksBrowser || (mode != "downloads" && ext.url != nil && rules.blocksURL(ext.url)) {
            ext.tablesMarkdown = nil
            ext.text = nil
            ext.jsonResult = (mode == "network") ? "[]" : nil
            ext.downloads = mode == "downloads" ? [] : nil
            ext.rowCount = 0
            ext.columnCount = 0
            return ext
        }

        if mode == "downloads" || ext.downloads != nil {
            let visible = (ext.downloads ?? []).compactMap { item -> BrowserDownloadInfo? in
                guard Self.targetRulesPermitDownload(urls: [item.url], rules: rules) else { return nil }
                var clean = item
                clean.url = TargetRules.sanitizeDownloadURL(item.url)
                return clean
            }
            ext.downloads = visible
        }

        if forceConsole || mode == "console" {
            ext = Self.filteredConsoleResult(ext, rules: rules)
            return ext
        }

        if mode == "network", let rawJSON = ext.jsonResult, rules.hasSiteRules {
            if let data = rawJSON.data(using: .utf8),
               let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                let allowedItems = items.filter { item in
                    guard let itemUrl = item["url"] as? String, !itemUrl.isEmpty else {
                        return rules.mode != .allow
                    }
                    return !rules.blocksURL(itemUrl)
                }
                ext.rowCount = allowedItems.count
                if allowedItems.isEmpty {
                    ext.jsonResult = "[]"
                } else if allowedItems.count != items.count {
                    if let cleanData = try? JSONSerialization.data(withJSONObject: allowedItems) {
                        ext.jsonResult = String(decoding: cleanData, as: UTF8.self)
                    } else {
                        ext.jsonResult = "[]"
                        ext.rowCount = 0
                    }
                }
            } else if !rawJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ext.jsonResult = "[]"
                ext.rowCount = 0
            }
        }

        return ext
    }

    /// Rebuilds the compound `extract` step summary `message` strictly from the filtered `BrowserExtractResult`.
    static func summaryMessage(for extract: BrowserExtractResult) -> String? {
        switch extract.mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "tables":
            return extract.tablesMarkdown
        case "network", "console":
            return extract.jsonResult
        case "auto":
            let parts = [extract.tablesMarkdown, extract.text].compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        case "downloads":
            return nil
        default:
            return extract.text
        }
    }
}
