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
        lock.lock()
        guard let session = resolveSessionLocked(profileQuery: profileQuery) else {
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
        lock.unlock()

        sendEncodable(StopStreamWireCommand(id: UUID().uuidString, tabId: tabId), on: connection)
        if changed {
            profilesHandler?(snapshot)
            stoppedHandler?(profileName, tabId)
        }
    }

    @discardableResult
    public func focusTab(profileQuery: String? = nil, tabId: Int?) async -> Bool {
        let resp = await sendCommand(profileQuery: profileQuery) { requestId in
            FocusTabWireCommand(id: requestId, tabId: tabId)
        }
        return resp.ok
    }

    static func isMutatingStep(_ step: ActionStep) -> Bool {
        switch step.action {
        case .target, .scroll, .hover, .wait, .scrollIntoView, .waitFor, .assert, .scrollUntil:
            return false
        case .openURL, .navigate, .click, .doubleClick, .rightClick, .setValue, .type, .pressKey, .focus, .uploadFile, .axAction, .fillForm, .menuAction, .drag, .saveFile:
            return true
        }
    }

    public func open(_ params: BrowserOpenParams) async -> BridgeResponse {
        let url = params.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let openIsMutating = (params.steps?.contains(where: Self.isMutatingStep) == true)
            || params.autoDismissOverlays == true
            || params.dialogAction != nil
        if let blocked = await targetRulesPreflight(
            profile: params.profile,
            tabId: params.tabId,
            url: url.isEmpty ? nil : url,
            checksTab: params.tabId != nil,
            isMutating: openIsMutating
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
        return await sendCommand(
            profileQuery: params.profile,
            timeoutSeconds: timeoutSec,
            sendCancelOnTimeout: hasInlineSteps,
            cancelTabId: params.tabId,
            cancelByRequestId: params.tabId == nil
        ) { requestId in
            OpenWireCommand(
                id: requestId,
                url: params.url,
                tabId: params.tabId,
                newTab: params.newTab ?? (params.tabId == nil),
                stream: params.stream ?? true,
                activate: params.activate,
                newWindow: params.newWindow,
                steps: params.steps,
                autoDismissOverlays: params.autoDismissOverlays,
                returnDiffOnly: params.returnDiffOnly,
                observationMode: params.observationMode,
                dialogAction: params.dialogAction,
                dialogPromptText: params.dialogPromptText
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
        let key = session.profileName.lowercased()
        if let tabId {
            if var entry = tabUrlsByProfile[key]?[tabId] {
                entry.loading = true
                tabUrlsByProfile[key]?[tabId] = entry
            }
        } else if var map = tabUrlsByProfile[key] {
            for (tid, var entry) in map {
                entry.loading = true
                map[tid] = entry
            }
            tabUrlsByProfile[key] = map
        }
    }

    /// Returns the live cached URL for `tabId` in the matched profile when that session pushes `tab_url` events
    /// and the tab is not mid-navigation (`loading == false`). Returns nil on cache miss, while navigating, or
    /// for older extensions that do not push `tab_url` updates.
    func liveCachedTabURL(profileQuery: String?, tabId: Int) -> (url: String, profileName: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let session = resolveSessionLocked(profileQuery: profileQuery) else { return nil }
        let key = session.profileName.lowercased()
        guard tabUrlPushProfiles.contains(key),
              let entry = tabUrlsByProfile[key]?[tabId],
              !entry.loading else {
            return nil
        }
        return (entry.url, session.profileName)
    }

    /// Snapshot of cached `tabId -> url` entries for the matched profile (diagnostics & tests).
    func cachedTabURLs(profileQuery: String? = nil) -> [Int: String] {
        lock.lock()
        defer { lock.unlock() }
        guard let session = resolveSessionLocked(profileQuery: profileQuery) else { return [:] }
        return (tabUrlsByProfile[session.profileName.lowercased()] ?? [:]).mapValues(\.url)
    }

    /// The freshest cached frame for the tab or profile, never one of a page the user's rules block.
    public func latestFrame(profileQuery: String? = nil, tabId: Int? = nil) -> CachedBrowserFrame? {
        guard let frame = cachedFrame(profileQuery: profileQuery, tabId: tabId),
              !Self.targetRulesBlockFrame(url: frame.url, browser: frame.browser) else { return nil }
        return frame
    }

    private func cachedFrame(profileQuery: String?, tabId: Int?) -> CachedBrowserFrame? {
        lock.lock()
        defer { lock.unlock() }
        if let tabId {
            if let profileQuery, !profileQuery.isEmpty {
                let exactKey = "\(profileQuery.lowercased()):\(tabId)"
                if let match = cachedFramesByTab[exactKey] {
                    return match
                }
            }
            if let anyTabMatch = cachedFramesByTab.values.first(where: { $0.tabId == tabId }) {
                return anyTabMatch
            }
        }
        if let profileQuery, !profileQuery.isEmpty {
            let lower = profileQuery.lowercased()
            let matching = cachedFramesByTab.values
                .filter { $0.profileName.lowercased().contains(lower) }
                .sorted { $0.capturedAt > $1.capturedAt }
            if let freshest = matching.first {
                return freshest
            }
        }
        return latestCachedFrame
    }

    /// Closes the tabs UseMac opened itself (never the user's own tabs), keeping `keepTabIds`, the tab the
    /// user is looking at and tabs with a running download. With `closeTabIds`, extensions 0.6+ close only those;
    /// older ones ignore it and go by `keepTabIds`.
    public func closeOwnedTabs(profile: String?, keepTabIds: [Int], closeTabIds: [Int]? = nil) async -> BridgeResponse {
        await sendCommand(profileQuery: profile) { requestId in
            CloseOwnedTabsWireCommand(id: requestId, keepTabIds: keepTabIds, closeTabIds: closeTabIds)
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
    func unfilteredTabs(profile: String?, timeoutSeconds: TimeInterval) async -> BridgeResponse {
        await sendCommand(profileQuery: profile, timeoutSeconds: timeoutSeconds) { requestId in
            TabsWireCommand(id: requestId, query: nil)
        }
    }

    public func observe(_ params: BrowserObserveParams) async -> BridgeResponse {
        if let blocked = await targetRulesPreflight(profile: params.profile, tabId: params.tabId) {
            return blocked
        }
        return await sendCommand(profileQuery: params.profile) { requestId in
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
                deviceScaleFactor: params.deviceScaleFactor
            )
        }
    }

    public func extract(_ params: BrowserExtractParams) async -> BridgeResponse {
        let mode = params.normalizedMode
        let isEval = (mode == "eval")
        let tabId = params.isDownloads ? nil : params.tabId
        if let blocked = await targetRulesPreflight(profile: params.profile, tabId: tabId, checksTab: !params.isDownloads, isMutating: isEval) {
            return blocked
        }
        let timeoutSec: TimeInterval = (params.scanHorizontal == true || params.scanVertical == true) ? 30.0 : 18.0
        return await sendCommand(profileQuery: params.profile, timeoutSeconds: timeoutSec) { requestId in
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
                maxChars: params.maxChars ?? 16000
            )
        }
    }

    public func screenshot(_ params: BrowserScreenshotParams) async -> BridgeResponse {
        if let blocked = await targetRulesPreflight(profile: params.profile, tabId: params.tabId) {
            return blocked
        }
        return await sendCommand(profileQuery: params.profile, timeoutSeconds: 20) { requestId in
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
        let actIsMutating = params.steps.contains(where: Self.isMutatingStep) || params.dialogAction != nil
        // A batch that opens or navigates to a blocked or Read-only site never runs, nor one on a tab that is on one.
        for step in params.steps where step.action == .openURL || step.action == .navigate {
            if let blocked = await targetRulesPreflight(profile: params.profile, tabId: nil, url: step.url ?? step.text, checksTab: false, isMutating: true) {
                return blocked
            }
        }
        if let blocked = await targetRulesPreflight(profile: params.profile, tabId: params.tabId, isMutating: actIsMutating) {
            return blocked
        }
        if params.steps.contains(where: { $0.action == .openURL || $0.action == .navigate }) {
            invalidateCachedTabURL(profileQuery: params.profile, tabId: params.tabId)
        }
        let timeoutSec = computeStepsTimeoutSeconds(params.steps)

        return await sendCommand(
            profileQuery: params.profile,
            timeoutSeconds: timeoutSec,
            sendCancelOnTimeout: true,
            cancelTabId: params.tabId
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
                dialogPromptText: params.dialogPromptText
            )
        }
    }
}
