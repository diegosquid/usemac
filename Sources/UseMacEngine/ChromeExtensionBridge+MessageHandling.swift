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

    private func handleTabUrl(_ payload: TabUrlPayload, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId], session.isReady, let tabId = payload.tabId else {
            lock.unlock()
            return
        }
        defer { lock.unlock() }
        let profileKey = sessionId
        tabUrlPushSessions.insert(profileKey)
        if payload.removed == true {
            tabUrlsBySession[profileKey]?.removeValue(forKey: tabId)
            session.loadingTabs.remove(tabId)
            dropFramesLocked(tabId: tabId, instanceId: session.targetInstanceId)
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
            let instanceId = session.targetInstanceId
            lock.unlock()
            previewHandler?()
            profilesHandler?(snapshot)
            lost?(instanceId, tabId)
            revokeRecording(sessionId: sessionId, tabId: tabId, reason: "closed")
            lock.lock()
        } else if payload.loading == true {
            session.loadingTabs.insert(tabId)
            let resolved = (payload.pendingUrl?.isEmpty == false ? payload.pendingUrl : payload.url)
                ?? tabUrlsBySession[profileKey]?[tabId]?.url
                ?? ""
            tabUrlsBySession[profileKey, default: [:]][tabId] = CachedTabURL(url: resolved, loading: true)
        } else {
            session.loadingTabs.remove(tabId)
            let resolved = (payload.url?.isEmpty == false ? payload.url : payload.pendingUrl) ?? ""
            tabUrlsBySession[profileKey, default: [:]][tabId] = CachedTabURL(url: resolved, loading: false)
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
        if let tabId = payload.tabId,
           session.privateTabs.contains(tabId) || _isTargetReserved?(session.targetInstanceId, tabId) == true {
            lock.unlock()
            return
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
        let sessionBrowser = session.browser
        if downloadsExtract == nil {
            if let listedTabs = payload.tabs {
                var map = tabUrlsBySession[sessionId] ?? [:]
                for tab in listedTabs {
                    map[tab.tabId] = CachedTabURL(url: tab.url, loading: tab.status == "loading")
                }
                tabUrlsBySession[sessionId] = map
            } else if let tabId = payload.tabId, let pageURL, !pageURL.isEmpty {
                tabUrlsBySession[sessionId, default: [:]][tabId] = CachedTabURL(url: pageURL, loading: false)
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

        // For network extraction under active site rules, drop any response entry whose URL is blocked.
        var filteredExtractResult = payload.extractResult?.publicResult(rules: rules)
        if pending.consoleExtract || filteredExtractResult?.mode.lowercased() == "console",
           let console = filteredExtractResult {
            filteredExtractResult = Self.filteredConsoleResult(console, rules: rules)
        }
        if var ext = filteredExtractResult,
           ext.mode.lowercased() == "network",
           let rawJSON = ext.jsonResult,
           rules.hasSiteRules,
           let data = rawJSON.data(using: .utf8),
           let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            let allowedItems = items.filter { item in
                guard let itemUrl = item["url"] as? String, !itemUrl.isEmpty else { return true }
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
            filteredExtractResult = ext
        }

        var actionResult = payload.actionResult
        if var result = actionResult {
            result.consoleErrors = Self.filteredBatchConsole(result.consoleErrors, pageURL: pageURL, rules: rules)
            for index in result.stepResults.indices {
                guard let path = result.stepResults[index].downloadPath else { continue }
                let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if ["http://", "https://", "blob:", "data:", "javascript:"].contains(where: trimmed.hasPrefix) {
                    result.stepResults[index].downloadPath = nil
                }
            }
            actionResult = result
        }

        var resolvedSnapshot = payload.snapshot
        var resolvedScreenshot: ScreenshotResult?
        if let b64 = payload.screenshotBase64,
           let jpegData = Data(base64Encoded: b64) {
            let dir = UseMacDefaults.captureDirectory
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let tabSuffix = payload.tabId.map(String.init) ?? "tab"
            let fileName = "browser-\(tabSuffix)-\(Int(Date().timeIntervalSince1970 * 1000)).jpg"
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
            lock.lock()
            let cached = CachedBrowserFrame(
                jpegData: jpegData,
                viewportWidth: width,
                viewportHeight: height,
                profileName: payload.profileName ?? "Browser",
                tabId: payload.tabId,
                url: payload.url,
                title: payload.title ?? "",
                capturedAt: Date(),
                extensionInstanceId: session.targetInstanceId,
                browser: sessionBrowser
            )
            if payload.tabId.map({ !session.privateTabs.contains($0) && _isTargetReserved?(session.targetInstanceId, $0) != true }) != false {
                let frameKey = "\(session.targetInstanceId):\(payload.tabId ?? -1)"
                cachedFramesByTab[frameKey] = cached
            }
            lock.unlock()
        }

        let response = BridgeResponse(
            ok: payload.ok,
            tabId: payload.tabId,
            profileName: payload.profileName,
            url: payload.url,
            title: payload.title,
            tabs: payload.tabs,
            extractResult: filteredExtractResult,
            screenshot: resolvedScreenshot,
            snapshot: resolvedSnapshot,
            actionResult: actionResult,
            error: payload.error,
            windowId: payload.windowId,
            restricted: payload.restricted,
            closedTabs: payload.closedTabs,
            keptTabs: payload.keptTabs,
            ownershipKey: ownershipKey,
            createdTab: payload.createdTab
        )
        completePendingRequest(id: payload.id, sessionId: sessionId, response: response)
    }
}
