import Foundation
import UseMacProtocol
import Network

extension ChromeExtensionBridge {
    public func stopActiveStreams() {
        lock.lock()
        var targets: [NWConnection] = []
        var changed = false
        for session in readySessionsLocked() {
            if session.streamingTabId != nil {
                session.streamingTabId = nil
                session.streamingUrl = nil
                session.streamingTitle = nil
                changed = true
            }
            targets.append(session.connection)
        }
        let snapshot = readySessionsLocked().map(\.status)
        let profilesHandler = _onProfilesChanged
        let stoppedHandler = _onBrowserStreamStopped
        lock.unlock()

        for connection in targets {
            sendEncodable(StopStreamWireCommand(id: UUID().uuidString, tabId: nil), on: connection)
        }
        if changed {
            profilesHandler?(snapshot)
            stoppedHandler?("", nil)
        }
    }

    public func stopStream(profileQuery: String? = nil, tabId: Int? = nil) {
        stopStream(profileQuery: profileQuery, tabId: tabId, targetSessionId: nil)
    }

    func stopStream(profileQuery: String? = nil, tabId: Int?, targetSessionId: String?) {
        lock.lock()
        let target: ExtensionSession?
        if let targetSessionId {
            target = sessions[targetSessionId]
        } else {
            target = resolveSessionLocked(profileQuery: profileQuery)
        }
        guard let session = target, session.isReady else {
            lock.unlock()
            return
        }
        let connection = session.connection
        let profileName = session.profileName
        var changed = false
        if tabId == nil || session.streamingTabId == tabId {
            if session.streamingTabId != nil {
                session.streamingTabId = nil
                session.streamingUrl = nil
                session.streamingTitle = nil
                changed = true
            }
        }
        let snapshot = readySessionsLocked().map(\.status)
        let profilesHandler = _onProfilesChanged
        let stoppedHandler = _onBrowserStreamStopped
        let hadPreview = tabId.map { session.previewActivities.removeValue(forKey: $0) != nil }
            ?? !session.previewActivities.isEmpty
        if tabId == nil { session.previewActivities.removeAll() }
        let previewHandler = hadPreview ? _onBrowserPreviewChanged : nil
        lock.unlock()

        previewHandler?()
        sendEncodable(StopStreamWireCommand(id: UUID().uuidString, tabId: tabId), on: connection)
        if changed {
            profilesHandler?(snapshot)
            stoppedHandler?(profileName, tabId)
        }
    }

    /// Tells every connected profile that the user's app is back in front after a browser took focus during
    /// background work, so each puts back the tab a page switched (see `BrowserFocusGuard`).
    func restoreTabsAfterFocusGuard() {
        let connections = lock.withLock { readySessionsLocked().map(\.connection) }
        for connection in connections {
            sendEncodable(FocusGuardRestoreWireCommand(id: UUID().uuidString), on: connection)
        }
    }

    @discardableResult
    public func focusTab(profileQuery: String? = nil, tabId: Int?) async -> Bool {
        let resp = await sendCommand(profileQuery: profileQuery) { requestId in
            FocusTabWireCommand(id: requestId, tabId: tabId)
        }
        return resp.ok
    }

    public func focusPreviewTab(_ operation: BrowserPreviewOperation) async -> String? {
        let bundleId: String? = lock.withLock {
            guard let session = sessions[operation.connectionId], session.isReady,
                  let activity = session.previewActivities[operation.tabId],
                  activity.operation == operation,
                  isPreviewSessionValidLocked(session: session, activity: activity)
            else { return nil }
            return session.browser.bundleId
        }
        guard let bundleId else { return nil }
        let response = await sendCommand(profileQuery: nil, targetSessionId: operation.connectionId) {
            FocusTabWireCommand(id: $0, tabId: operation.tabId)
        }
        return response.ok ? bundleId : nil
    }

    static func isMutatingStep(_ step: ActionStep) -> Bool {
        switch step.action {
        case .target, .scroll, .hover, .wait, .scrollIntoView, .waitFor, .waitForHuman, .assert, .scrollUntil, .extract:
            return false
        case .openURL, .navigate, .click, .doubleClick, .rightClick, .setValue, .type, .pressKey, .focus, .uploadFile, .axAction, .fillForm, .menuAction, .drag, .saveFile:
            return true
        }
    }

    public func open(_ params: BrowserOpenParams) async -> BridgeResponse {
        await open(params, workTab: nil, targetSessionId: nil, taskGroup: nil, verifiedDecision: nil)
    }

    func open(
        _ params: BrowserOpenParams,
        workTab: TaskTabRegistry.WorkTab?,
        targetSessionId: String?,
        taskGroup: BrowserTaskGroup? = nil,
        verifiedDecision: GovernedSiteDecision? = nil
    ) async -> BridgeResponse {
        if let refusal = invalidWirePayload(steps: params.steps ?? [], emulation: params.emulation, profile: params.profile) { return refusal }
        let url = params.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let openIsMutating = (params.steps?.contains(where: Self.isMutatingStep) == true)
            || params.autoDismissOverlays == true
            || params.dialogAction != nil || params.emulation != nil
        if let blocked = await targetRulesPreflight(
            profile: params.profile,
            tabId: params.tabId,
            url: url.isEmpty ? nil : url,
            checksTab: params.tabId != nil,
            isMutating: openIsMutating,
            verifiedDecision: verifiedDecision
        ) {
            return blocked
        }
        if let steps = params.steps {
            for step in steps where step.action == .openURL || step.action == .navigate {
                if let blocked = await targetRulesPreflight(
                    profile: params.profile,
                    tabId: nil,
                    url: step.url ?? step.text,
                    checksTab: false,
                    isMutating: true
                ) {
                    return blocked
                }
            }
        }
        let hasInlineSteps = !(params.steps?.isEmpty ?? true)
        let timeoutSec: TimeInterval? = hasInlineSteps ? computeStepsTimeoutSeconds(params.steps ?? []) : nil
        if let existingTabId = params.tabId {
            invalidateCachedTabURL(profileQuery: params.profile, tabId: existingTabId)
        }
        let resolvedAXDiffMode = params.axDiffMode ?? .full
        let includeOffscreen = params.includeOffscreen == true
        return await sendCommand(
            profileQuery: params.profile,
            timeoutSeconds: timeoutSec,
            sendCancelOnTimeout: hasInlineSteps,
            cancelTabId: params.tabId,
            cancelByRequestId: params.tabId == nil,
            targetSessionId: targetSessionId,
            requiredCapability: params.emulation == nil ? nil : "emulation",
            checksReservation: workTab != nil || params.tabId != nil || (params.newTab == false && params.newWindow != true),
            tracksPreview: !url.isEmpty,
            axDiffMode: resolvedAXDiffMode,
            includeOffscreen: includeOffscreen
        ) { requestId in
            OpenWireCommand(
                id: requestId,
                url: params.url,
                tabId: params.tabId,
                newTab: params.newTab ?? (params.tabId == nil),
                taskGroup: taskGroup,
                workTab: workTab,
                stream: params.stream ?? true,
                activate: params.activate,
                newWindow: params.newWindow,
                steps: params.steps,
                autoDismissOverlays: params.autoDismissOverlays,
                returnDiffOnly: params.returnDiffOnly,
                observationMode: params.observationMode,
                dialogAction: params.dialogAction,
                dialogPromptText: params.dialogPromptText,
                emulation: params.emulation,
                deferSettle: params.deferSettle,
                captureSemanticTargets: params.captureSemanticTargets,
                includeOffscreen: params.includeOffscreen
            )
        }
    }

    private func computeStepsTimeoutSeconds(_ steps: [ActionStep]) -> TimeInterval {
        let totalTimedStepMs: UInt64 = steps.reduce(0) { partial, step in
            let durationMs: Int
            switch step.action {
            case .wait:
                durationMs = max(0, step.durationMs ?? 0)
            case .drag:
                durationMs = min(2_000, max(40, step.durationMs ?? 160))
            default:
                return partial
            }
            let (sum, overflow) = partial.addingReportingOverflow(UInt64(durationMs))
            return overflow ? UInt64.max : sum
        }
        let timedStepSeconds = min(Self.maxActTimeoutSeconds, Double(totalTimedStepMs) / 1000.0)
        return min(Self.maxActTimeoutSeconds, baseCommandTimeoutSeconds + timedStepSeconds)
    }

    /// Invalidates cached URL authorization for `tabId` (or all tabs in the matched profile when `tabId` is nil)
    /// when a navigation is initiated, forcing a live lookup until the destination document commits.
    func invalidateCachedTabURL(profileQuery: String?, tabId: Int?) {
        lock.lock()
        defer { lock.unlock() }
        guard let session = resolveSessionLocked(profileQuery: profileQuery) else { return }
        let key = session.id
        if let tabId {
            if var entry = tabUrlsBySession[key]?[tabId] {
                entry.loading = true
                tabUrlsBySession[key]?[tabId] = entry
            }
        } else if var map = tabUrlsBySession[key] {
            for (tid, var entry) in map {
                entry.loading = true
                map[tid] = entry
            }
            tabUrlsBySession[key] = map
        }
    }

    /// Returns the live cached URL for `tabId` in the matched profile when that session pushes `tabs_snapshot` or `tab_url` events
    /// and the tab is not mid-navigation (`loading == false`). Returns nil on cache miss, while navigating, or
    /// for older extensions that do not push live tab URL updates.
    func liveCachedTabURL(profileQuery: String?, tabId: Int) -> (url: String, profileName: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let session = resolveSessionLocked(profileQuery: profileQuery) else { return nil }
        let key = session.id
        guard tabUrlPushSessions.contains(key),
              let entry = tabUrlsBySession[key]?[tabId],
              !entry.loading else {
            return nil
        }
        return (entry.url, session.profileName)
    }

    /// Returns the last active/used tab ID for the matched profile when live tab URL push caching is warm.
    func liveLastActiveTabId(profileQuery: String?) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let session = resolveSessionLocked(profileQuery: profileQuery),
              tabUrlPushSessions.contains(session.id) else {
            return nil
        }
        return lastActiveTabIdBySession[session.id]
    }

    /// Snapshot of cached `tabId -> url` entries for the matched profile (diagnostics & tests).
    func cachedTabURLs(profileQuery: String? = nil) -> [Int: String] {
        lock.lock()
        defer { lock.unlock() }
        guard let session = resolveSessionLocked(profileQuery: profileQuery) else { return [:] }
        return (tabUrlsBySession[session.id] ?? [:]).mapValues(\.url)
    }

    /// The freshest cached frame for the tab or profile, never one of a page the user's rules block.
    public func latestFrame(profileQuery: String? = nil, tabId: Int? = nil) -> CachedBrowserFrame? {
        guard let frame = cachedFrame(profileQuery: profileQuery, tabId: tabId),
              !Self.targetRulesBlockFrame(url: frame.url, browser: frame.browser),
              frame.tabId.map({ isTargetReserved?(frame.extensionInstanceId, $0) != true }) != false else { return nil }
        return frame
    }

    private func cachedFrame(profileQuery: String?, tabId: Int?) -> CachedBrowserFrame? {
        lock.lock()
        defer { lock.unlock() }
        if let session = resolveSessionLocked(profileQuery: profileQuery) {
            if let tabId {
                return cachedFramesByTab["\(session.targetInstanceId):\(tabId)"]
            }
            return cachedFramesByTab.values.filter { $0.extensionInstanceId == session.targetInstanceId }
                .max { $0.capturedAt < $1.capturedAt }
        }
        return nil
    }

    /// Closes the tabs UseMac opened itself (never the user's own tabs), keeping `keepTabIds`, the tab the
    /// user is looking at and tabs with a running download. With `closeTabIds`, extensions 0.6+ close only those;
    /// older ones ignore it and go by `keepTabIds`.
    public func closeOwnedTabs(profile: String?, keepTabIds: [Int], closeTabIds: [Int]? = nil) async -> BridgeResponse {
        await sendCommand(profileQuery: profile) { requestId in
            CloseOwnedTabsWireCommand(id: requestId, keepTabIds: keepTabIds, closeTabIds: closeTabIds, releaseTabIds: nil)
        }
    }

    func canQueueTaskTabCleanup(profileKey: String) -> Bool {
        lock.withLock {
            if let session = readySessionsLocked().first(where: { $0.ownershipKey == profileKey }) {
                return session.instanceId != nil && session.capabilities.contains("scoped_tab_cleanup")
            }
            // Current extensions persist a random, 32-digit hexadecimal profile identity.
            return profileKey.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil
        }
    }

    func scopedTabCleanupSession(profileKey: String) -> String? {
        lock.withLock {
            readySessionsLocked().first {
                $0.instanceId == profileKey && $0.capabilities.contains("scoped_tab_cleanup")
            }?.id
        }
    }

    func cleanUpTaskTabs(
        sessionId: String, tabIds: [Int], protectedTabIds: [Int], releaseTabIds: [Int]
    ) async -> BridgeResponse {
        await sendCommand(profileQuery: nil, targetSessionId: sessionId, requiredCapability: "scoped_tab_cleanup") { requestId in
            CloseOwnedTabsWireCommand(
                id: requestId, keepTabIds: protectedTabIds, closeTabIds: tabIds,
                releaseTabIds: releaseTabIds.isEmpty ? nil : releaseTabIds
            )
        }
    }

    /// Every tab except those on sites the user's rules block.
    public func tabs(_ params: BrowserTabsParams) async -> BridgeResponse {
        let response = await sendCommand(profileQuery: params.profile) { requestId in
            TabsWireCommand(id: requestId, query: params.query)
        }
        return Self.hidingBlockedTabs(response, browser: browser(forProfile: response.profileName ?? params.profile))
    }

    /// Every tab, blocked ones included: only the rules check reads it, to find the tab a command would run on.
    func unfilteredTabs(profile: String?, timeoutSeconds: TimeInterval, sessionId: String? = nil) async -> BridgeResponse {
        await sendCommand(profileQuery: profile, timeoutSeconds: timeoutSeconds, targetSessionId: sessionId) { requestId in
            TabsWireCommand(id: requestId, query: nil)
        }
    }

    public func observe(_ params: BrowserObserveParams) async -> BridgeResponse {
        if let blocked = await targetRulesPreflight(profile: params.profile, tabId: params.tabId) {
            return blocked
        }
        let resolvedAXDiffMode: BrowserAXDiffMode = params.axDiffMode
            ?? (params.includeDiff == true ? .diff : .full)
        let includeOffscreen = params.includeOffscreen == true
        return await sendCommand(
            profileQuery: params.profile,
            cancelTabId: params.tabId,
            checksReservation: true,
            tracksPreview: true,
            axDiffMode: resolvedAXDiffMode,
            includeOffscreen: includeOffscreen
        ) { requestId in
            ObserveWireCommand(
                id: requestId,
                tabId: params.tabId,
                maxElements: params.maxElements,
                includeText: params.includeText ?? true,
                includeTables: params.includeTables ?? true,
                includeScreenshot: (params.includeScreenshot ?? false) || (params.returnImageContent ?? false),
                filter: params.filter,
                viewportWidth: params.viewportWidth,
                viewportHeight: params.viewportHeight,
                deviceScaleFactor: params.deviceScaleFactor,
                preferCdpAx: params.preferCdpAx,
                includeOffscreen: params.includeOffscreen
            )
        }
    }

    public func extract(_ params: BrowserExtractParams) async -> BridgeResponse {
        await extract(params, verifiedDecision: nil)
    }

    func extract(_ params: BrowserExtractParams, verifiedDecision: GovernedSiteDecision?) async -> BridgeResponse {
        let mode = params.normalizedMode
        if mode == "console", let refusal = capabilityRefusal("console", profileQuery: params.profile) { return refusal }
        let isEval = (mode == "eval")
        let tabId = params.isDownloads ? nil : params.tabId
        if let blocked = await targetRulesPreflight(
            profile: params.profile,
            tabId: tabId,
            checksTab: !params.isDownloads,
            isMutating: isEval,
            verifiedDecision: verifiedDecision
        ) {
            return blocked
        }
        let timeoutSec: TimeInterval = (params.scanHorizontal == true || params.scanVertical == true) ? 30.0 : 18.0
        return await sendCommand(
            profileQuery: params.profile, timeoutSeconds: timeoutSec, cancelTabId: tabId,
            requiredCapability: mode == "console" ? "console" : nil,
            checksReservation: !params.isDownloads, consoleExtract: mode == "console", tracksPreview: !params.isDownloads
        ) { requestId in
            ExtractWireCommand(
                id: requestId,
                tabId: tabId,
                mode: mode,
                selector: params.selector,
                expression: params.expression,
                scanHorizontal: params.scanHorizontal ?? false,
                scanVertical: params.scanVertical,
                urlFilter: params.urlFilter,
                frameIndex: params.frameIndex,
                maxChars: params.maxChars ?? 16000,
                level: params.level
            )
        }
    }

    public func screenshot(_ params: BrowserScreenshotParams) async -> BridgeResponse {
        if let blocked = await targetRulesPreflight(profile: params.profile, tabId: params.tabId) {
            return blocked
        }
        return await sendCommand(profileQuery: params.profile, timeoutSeconds: 20, cancelTabId: params.tabId, checksReservation: true, tracksPreview: true) { requestId in
            ScreenshotWireCommand(
                id: requestId,
                tabId: params.tabId,
                selector: params.selector,
                elementId: params.elementId,
                fullPage: params.fullPage ?? false,
                viewportWidth: params.viewportWidth,
                viewportHeight: params.viewportHeight,
                deviceScaleFactor: params.deviceScaleFactor,
                quality: params.quality ?? 84
            )
        }
    }

    public func act(_ params: BrowserActParams) async -> BridgeResponse {
        await act(params, verifiedDecision: nil)
    }

    func act(_ params: BrowserActParams, verifiedDecision: GovernedSiteDecision?) async -> BridgeResponse {
        if let refusal = invalidWirePayload(steps: params.steps, emulation: params.emulation, profile: params.profile) { return refusal }
        let actIsMutating = params.steps.contains(where: Self.isMutatingStep) || params.dialogAction != nil || params.emulation != nil
        // A batch that opens or navigates to a blocked or Read-only site never runs, nor one on a tab that is on one.
        for step in params.steps where step.action == .openURL || step.action == .navigate {
            if let blocked = await targetRulesPreflight(profile: params.profile, tabId: nil, url: step.url ?? step.text, checksTab: false, isMutating: true) {
                return blocked
            }
        }
        if let blocked = await targetRulesPreflight(
            profile: params.profile,
            tabId: params.tabId,
            isMutating: actIsMutating,
            verifiedDecision: verifiedDecision
        ) {
            return blocked
        }
        if params.steps.contains(where: { $0.action == .openURL || $0.action == .navigate }) {
            invalidateCachedTabURL(profileQuery: params.profile, tabId: params.tabId)
        }
        let timeoutSec = computeStepsTimeoutSeconds(params.steps)
        let resolvedAXDiffMode: BrowserAXDiffMode = params.axDiffMode ?? {
            if params.returnDiffOnly || params.observationMode == .delta {
                return .diff
            }
            if params.observationMode == .full {
                return .full
            }
            return .auto
        }()
        let includeOffscreen = params.includeOffscreen == true

        return await sendCommand(
            profileQuery: params.profile,
            timeoutSeconds: timeoutSec,
            sendCancelOnTimeout: true,
            cancelTabId: params.tabId,
            requiredCapability: params.emulation == nil ? nil : "emulation",
            checksReservation: true,
            tracksPreview: true,
            axDiffMode: resolvedAXDiffMode,
            includeOffscreen: includeOffscreen
        ) { requestId in
            ActWireCommand(
                id: requestId,
                tabId: params.tabId,
                steps: params.steps,
                stopOnError: params.stopOnError,
                returnObservation: params.returnObservation,
                returnDiffOnly: params.returnDiffOnly,
                includeScreenshot: (params.returnImageContent ?? false) || (params.diffCrop ?? false),
                observationMode: params.observationMode,
                maxElements: params.maxElements,
                includeText: params.includeText,
                includeTables: params.includeTables,
                dialogAction: params.dialogAction,
                dialogPromptText: params.dialogPromptText,
                emulation: params.emulation,
                deferSettle: params.deferSettle,
                captureSemanticTargets: params.captureSemanticTargets,
                includeOffscreen: params.includeOffscreen
            )
        }
    }
}
