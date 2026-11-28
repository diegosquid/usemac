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

        case .unknown:
            break
        }
    }

    private func handleTabUrl(_ payload: TabUrlPayload, sessionId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let session = sessions[sessionId], session.isReady else {
            return
        }
        let profileKey = session.profileName.lowercased()
        tabUrlPushProfiles.insert(profileKey)
        guard let tabId = payload.tabId else { return }
        if payload.removed == true {
            tabUrlsByProfile[profileKey]?.removeValue(forKey: tabId)
        } else if payload.loading == true {
            let resolved = (payload.pendingUrl?.isEmpty == false ? payload.pendingUrl : payload.url)
                ?? tabUrlsByProfile[profileKey]?[tabId]?.url
                ?? ""
            tabUrlsByProfile[profileKey, default: [:]][tabId] = CachedTabURL(url: resolved, loading: true)
        } else {
            let resolved = (payload.url?.isEmpty == false ? payload.url : payload.pendingUrl) ?? ""
            tabUrlsByProfile[profileKey, default: [:]][tabId] = CachedTabURL(url: resolved, loading: false)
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
                let oldKey = session.profileName.lowercased()
                let newKey = resolvedName.lowercased()
                if oldKey != newKey {
                    if let existingUrls = tabUrlsByProfile.removeValue(forKey: oldKey) {
                        var merged = tabUrlsByProfile[newKey] ?? [:]
                        for (tid, url) in existingUrls where merged[tid] == nil {
                            merged[tid] = url
                        }
                        tabUrlsByProfile[newKey] = merged
                    }
                    if tabUrlPushProfiles.remove(oldKey) != nil {
                        tabUrlPushProfiles.insert(newKey)
                    }
                }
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
            lock.lock()
            let profileName = sessions[sessionId]?.profileName
            lock.unlock()
            if let profileName {
                stopStream(profileQuery: profileName, tabId: payload.tabId)
            }
            return
        }

        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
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
            browser: session.browser
        )
        let frameKey = "\(profileName.lowercased()):\(payload.tabId ?? -1)"
        cachedFramesByTab[frameKey] = cached
        if cachedFramesByTab.count > 12 {
            let oldestKey = cachedFramesByTab.min { $0.value.capturedAt < $1.value.capturedAt }?.key
            if let oldestKey { cachedFramesByTab.removeValue(forKey: oldestKey) }
        }
        latestCachedFrame = cached

        let frameHandler = _onBrowserFrame
        let profilesHandler = changed ? _onProfilesChanged : nil
        let snapshot = changed ? readySessionsLocked().map(\.status) : []
        lock.unlock()

        if changed {
            profilesHandler?(snapshot)
        }
        frameHandler?(payload.tabId, jpegData, width, height, profileName, title)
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
    }

    private func handleStreamStopped(_ payload: StreamStoppedPayload?, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        let stoppedTabId = payload?.tabId ?? session.streamingTabId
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
              pendingRequests[payload.id]?.sessionId == sessionId else {
            lock.unlock()
            return
        }
        let sessionProfileKey = (payload.profileName?.isEmpty == false ? payload.profileName! : session.profileName).lowercased()
        let ownershipKey = session.ownershipKey
        let sessionBrowser = session.browser
        if downloadsExtract == nil {
            if let listedTabs = payload.tabs {
                var map = tabUrlsByProfile[sessionProfileKey] ?? [:]
                for tab in listedTabs {
                    map[tab.tabId] = CachedTabURL(url: tab.url, loading: tab.status == "loading")
                }
                tabUrlsByProfile[sessionProfileKey] = map
            } else if let tabId = payload.tabId, let pageURL, !pageURL.isEmpty {
                tabUrlsByProfile[sessionProfileKey, default: [:]][tabId] = CachedTabURL(url: pageURL, loading: false)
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
                browser: sessionBrowser
            )
            let frameKey = "\(cached.profileName.lowercased()):\(payload.tabId ?? -1)"
            cachedFramesByTab[frameKey] = cached
            latestCachedFrame = cached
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
