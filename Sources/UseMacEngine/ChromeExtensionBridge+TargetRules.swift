import Foundation
import Network
import UseMacProtocol

/// The user's site rules (TargetRules) on the daemon side of the bridge, so they hold with any extension version:
/// a command is checked against the tab it would run on before it is sent, every result against its page's URL
/// before anything is written or handed back, and stream frames of blocked pages are dropped.
extension ChromeExtensionBridge {
    /// Pushes updated compact `siteRules` to every ready extension session advertising `"site_rules"`.
    public func pushSiteRulesToAllSessions(_ rules: TargetRules = TargetRulesStore.shared.rules) {
        let targets: [NWConnection] = lock.withLock {
            var conns: [NWConnection] = []
            for session in readySessionsLocked() where session.supportsSiteRules && session.syncedSiteRules != rules {
                session.syncedSiteRules = rules
                conns.append(session.connection)
            }
            return conns
        }
        guard !targets.isEmpty else { return }
        let msg = SiteRulesWireMessage(siteRules: WireSiteRules(rules: rules))
        for connection in targets {
            sendEncodable(msg, on: connection)
        }
    }

    /// True when the matched ready session advertises `"site_rules"`, ensuring its synced `siteRules` snapshot
    /// matches `rules` (synchronously pushing a `site_rules` frame first if needed so WebSocket FIFO ordering
    /// guarantees the extension sees the latest rules before the immediately following command).
    func ensureSiteRulesSynced(
        profileQuery: String?,
        targetSessionId: String? = nil,
        rules: TargetRules = TargetRulesStore.shared.rules
    ) -> Bool {
        let syncTarget: (supported: Bool, connectionToPush: NWConnection?) = lock.withLock {
            let session: ExtensionSession?
            if let targetSessionId = targetSessionId ?? UseMacEngineService.activeHandoffBrowserSessionId {
                session = sessions[targetSessionId].flatMap { $0.isReady ? $0 : nil }
            } else {
                session = resolveSessionLocked(profileQuery: profileQuery)
            }
            guard let session, session.supportsSiteRules else {
                return (false, nil)
            }
            if session.syncedSiteRules != rules {
                session.syncedSiteRules = rules
                return (true, session.connection)
            }
            return (true, nil)
        }
        if let connection = syncTarget.connectionToPush {
            sendEncodable(SiteRulesWireMessage(siteRules: WireSiteRules(rules: rules)), on: connection)
        }
        return syncTarget.supported
    }

    /// True when the matched ready session advertises `"site_rules"`.
    public func supportsSiteRules(forProfileQuery profileQuery: String? = nil) -> Bool {
        lock.withLock { resolveSessionLocked(profileQuery: profileQuery)?.supportsSiteRules == true }
    }

    /// True when the matched ready session advertises `"cdp_ax"`.
    public func supportsCDPAX(forProfileQuery profileQuery: String? = nil) -> Bool {
        lock.withLock { resolveSessionLocked(profileQuery: profileQuery)?.supportsCDPAX == true }
    }
    /// How long the tab lookup before a command may take (capped by the bridge's base timeout). The extension
    /// answers it in milliseconds.
    static let targetRulesLookupTimeoutSeconds: TimeInterval = 2.0

    /// Lookup failures where the command itself could not be sent either, so its own error is the answer.
    static let targetRulesUnreachableCodes: Set<String> = ["EXTENSION_NOT_CONNECTED", "EXTENSION_NOT_PAIRED"]

    static func targetBlockedResponse(_ message: String, tabId: Int? = nil, profileName: String? = nil) -> BridgeResponse {
        BridgeResponse(
            ok: false,
            tabId: tabId,
            profileName: profileName,
            error: RPCErrorPayload(code: TargetRules.errorCode, message: message)
        )
    }

    /// The refusal when the user denied the browser a profile runs in: Google Chrome, which blocks every profile
    /// (`blocksBrowser`, as always), or that profile's own browser (`blocksBrowserApp`). Nil when neither is denied.
    static func browserRefusalMessage(browser: NativeBrowserSiteRules.ChromiumBrowser, rules: TargetRules) -> String? {
        if rules.blocksBrowser { return TargetRules.blockedBrowserMessage }
        return rules.blocksBrowserApp(bundleId: browser.bundleId) ? TargetRules.blockedAppMessage(browser.appName) : nil
    }

    /// The same for the profile `profile` picks, matched as for browser commands.
    func browserRefusalMessage(profile: String?, rules: TargetRules) -> String? {
        Self.browserRefusalMessage(browser: self.browser(forProfile: profile), rules: rules)
    }

    static func targetReadOnlyResponse(_ message: String, tabId: Int? = nil, profileName: String? = nil) -> BridgeResponse {
        BridgeResponse(
            ok: false,
            tabId: tabId,
            profileName: profileName,
            error: RPCErrorPayload(code: "POLICY_BLOCKED", message: message, hint: TargetRules.stopHint)
        )
    }

    /// Checks the destination URL (if given) and the tab a command would use. Reads still work on Read-only
    /// sites. `checksTab` false is for commands that do not act on an existing tab, such as opening a new tab.
    /// When `verifiedDecision` is provided from an immediately preceding `governedSiteDecision` / `approvalRefusal`
    /// under the exact same `TargetRules` and tab, skips the redundant second `lookupRulesTab` round-trip.
    func targetRulesPreflight(
        profile: String?,
        tabId: Int?,
        url: String? = nil,
        checksTab: Bool = true,
        isMutating: Bool = false,
        verifiedDecision: GovernedSiteDecision? = nil
    ) async -> BridgeResponse? {
        let rules = TargetRulesStore.shared.rules
        if let message = browserRefusalMessage(profile: profile, rules: rules) {
            return Self.targetBlockedResponse(message)
        }
        if let url, rules.blocksURL(url) {
            return Self.targetBlockedResponse(TargetRules.blockedSiteMessage(host: TargetRules.host(ofURL: url)))
        }
        if isMutating, rules.effectiveSitePolicy(url: url) == .readOnly {
            return Self.targetReadOnlyResponse(TargetRules.readOnlySiteMessage(host: TargetRules.host(ofURL: url)))
        }
        guard checksTab, rules.hasSiteRules || (isMutating && !rules.readOnlySites.isEmpty) else { return nil }

        if let verified = verifiedDecision,
           verified.checkedTab,
           verified.rules == rules,
           verified.failure == nil,
           verified.policy != .block,
           (!isMutating || verified.policy != .readOnly),
           (tabId == nil ? verified.tabId != nil : verified.tabId == tabId) {
            return nil
        }

        let tab = await lookupRulesTab(profile: profile, tabId: tabId, requiresTab: false)
        if let failure = tab.failure { return failure }
        switch rules.effectiveSitePolicy(url: tab.url) {
        case .block:
            return Self.targetBlockedResponse(TargetRules.blockedSiteMessage(host: nil), tabId: tab.tabId, profileName: tab.profile)
        case .readOnly where isMutating:
            return Self.targetReadOnlyResponse(
                TargetRules.readOnlySiteMessage(host: TargetRules.host(ofURL: tab.url)),
                tabId: tab.tabId,
                profileName: tab.profile
            )
        default:
            return nil
        }
    }

    /// Resolves the tab and any navigation destinations a mutating command could reach. Unknown tab URLs
    /// fail closed when site rules apply. The caller can use the resolved tab ID and profile to keep the
    /// command on the tab it checked rather than resolving a default tab again after approval.
    public func resolveGovernedTabSitePolicy(
        profile: String?, tabId: Int?, candidateURLs: [String] = []
    ) async -> (policy: TargetRules.AccessPolicy, host: String?, resolvedTabId: Int?, resolvedProfile: String?, failure: BridgeResponse?) {
        let result = await governedSiteDecision(profile: profile, tabId: tabId, candidateURLs: candidateURLs, checksTab: true)
        return (result.policy, result.site?.host, result.tabId, result.profile, result.failure)
    }

    struct GovernedSiteDecision {
        var policy: TargetRules.AccessPolicy = .allow
        var site: TargetRules.Site?
        var tabId: Int?
        var profile: String?
        var failure: BridgeResponse?
        var rules: TargetRules? = nil
        var checkedTab: Bool = false
    }

    // An explicit new-tab open has no current tab to look up; it checks its URL and inline destinations.
    func governedSiteDecision(
        profile: String?, tabId: Int?, candidateURLs: [String], checksTab: Bool
    ) async -> GovernedSiteDecision {
        let rules = TargetRulesStore.shared.rules
        var result = GovernedSiteDecision(tabId: tabId, profile: profile, rules: rules, checkedTab: false)
        // Before the site-rules guard: denying a profile's browser blocks it even when no site rule is set.
        if let message = browserRefusalMessage(profile: profile, rules: rules) {
            result.policy = .block
            result.failure = Self.targetBlockedResponse(message, tabId: tabId, profileName: profile)
            return result
        }
        guard rules.hasGovernedSiteRules else { return result }

        func consider(_ url: String) {
            let policy = rules.effectiveSitePolicy(url: url)
            let combined = result.policy.combined(with: policy)
            guard combined != result.policy else { return }
            result.policy = combined
            result.site = TargetRules.site(ofURL: url.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        for url in candidateURLs { consider(url) }
        let candidateBlocked = result.policy == .block
        if checksTab, !candidateBlocked {
            let tab = await lookupRulesTab(profile: profile, tabId: tabId, requiresTab: true)
            result.tabId = tab.tabId
            result.profile = tab.profile
            result.failure = tab.failure
            result.checkedTab = (tab.failure == nil && tab.url != nil)
            if let url = tab.url { consider(url) }
        } else if !candidateBlocked,
                  !candidateURLs.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            result.failure = Self.targetBlockedResponse(
                TargetRules.unconfirmedSiteMessage(reason: "the destination address is not known yet"),
                tabId: tabId,
                profileName: profile
            )
        }
        if result.policy == .block {
            result.failure = Self.targetBlockedResponse(
                TargetRules.blockedSiteMessage(host: candidateBlocked ? result.site?.host : nil),
                tabId: result.tabId,
                profileName: result.profile
            )
        }
        return result
    }

    private func lookupRulesTab(
        profile: String?, tabId: Int?, requiresTab: Bool
    ) async -> (url: String?, tabId: Int?, profile: String?, failure: BridgeResponse?) {
        // The extension's live URL cache (`tabs_snapshot` / `tab_url`) avoids an all-tabs round trip
        // for explicit tabs AND untargeted (`tabId == nil`) calls once `lastActiveTabIdBySession` is known.
        if let resolvedTabId = tabId ?? liveLastActiveTabId(profileQuery: profile),
           let cached = liveCachedTabURL(profileQuery: profile, tabId: resolvedTabId) {
            if let url = Self.confirmedTabURL(cached.url, requiresTab: requiresTab) {
                return (url, resolvedTabId, cached.profileName, nil)
            }
        }

        let timeout = min(Self.targetRulesLookupTimeoutSeconds, max(0.05, baseCommandTimeoutSeconds))
        let listing = await unfilteredTabs(profile: profile, timeoutSeconds: timeout)
        guard listing.ok else {
            if let code = listing.error?.code, Self.targetRulesUnreachableCodes.contains(code) {
                return (nil, tabId, listing.profileName ?? profile, listing)
            }
            let reason = listing.error?.code == "EXTENSION_TIMEOUT" ? "the tab lookup timed out" : "the tab lookup failed"
            return (nil, tabId, listing.profileName ?? profile, Self.targetBlockedResponse(
                TargetRules.unconfirmedSiteMessage(reason: reason), tabId: tabId
            ))
        }
        let resolvedProfile = listing.profileName ?? profile
        guard let tabs = listing.tabs else {
            return (nil, tabId, resolvedProfile, Self.targetBlockedResponse(
                TargetRules.unconfirmedSiteMessage(reason: "Chrome did not list its tabs"), tabId: tabId
            ))
        }
        guard let target = Self.commandTargetTab(requested: tabId, lastTabId: listing.tabId, in: tabs) else {
            // Reads preserve the extension's own error if their requested or fallback tab does not exist.
            let failure = requiresTab ? Self.targetBlockedResponse(
                TargetRules.unconfirmedSiteMessage(reason: "Chrome did not find the target tab"),
                tabId: tabId, profileName: resolvedProfile
            ) : nil
            return (nil, tabId, resolvedProfile, failure)
        }
        guard let url = Self.confirmedTabURL(target.url, requiresTab: requiresTab) else {
            return (nil, target.tabId, resolvedProfile, Self.targetBlockedResponse(
                TargetRules.unconfirmedSiteMessage(reason: "the tab's address is not known yet"),
                tabId: target.tabId, profileName: resolvedProfile
            ))
        }
        return (url, target.tabId, resolvedProfile, nil)
    }

    private static func confirmedTabURL(_ raw: String, requiresTab: Bool) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard requiresTab else { return text }
        guard let url = URL(string: text, encodingInvalidCharacters: false), let scheme = url.scheme else { return nil }
        if ["http", "https", "ws", "wss"].contains(scheme.lowercased()), TargetRules.host(ofURL: text) == nil {
            return nil
        }
        return text
    }

    /// vision_query reads a Chrome tab when it names one, or names no app while Chrome is connected
    /// (UseMacEngineService.resolveVisionInputImage): the same check as a screenshot of that tab. Only a
    /// TARGET_BLOCKED answer is returned; with Chrome unreachable, vision falls back as before.
    func targetRulesVisionPreflight(_ params: VisionQueryParams) async -> BridgeResponse? {
        let explicitImage = !(params.imagePath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let readsTab = params.profile != nil || params.tabId != nil || params.selector != nil || params.elementId != nil
            || (params.app == nil && !connectedProfiles().isEmpty)
        guard !explicitImage, readsTab,
              let refusal = await targetRulesPreflight(profile: params.profile, tabId: params.tabId),
              refusal.error?.code == TargetRules.errorCode else {
            return nil
        }
        return refusal
    }

    /// The tab the extension runs a command on (Extension/background.js, resolveTargetTab): the requested tab,
    /// else the last tab it used, else the UseMac group's active tab, else its last tab.
    static func commandTargetTab(requested: Int?, lastTabId: Int?, in tabs: [BrowserTabInfo]) -> BrowserTabInfo? {
        if let requested {
            return tabs.first { $0.tabId == requested }
        }
        if let lastTabId, let last = tabs.first(where: { $0.tabId == lastTabId }) {
            return last
        }
        let usemacTabs = tabs.filter { $0.usemac == true }
        return usemacTabs.first(where: { $0.active }) ?? usemacTabs.last
    }

    /// The refusal that replaces a result whose page is on a blocked site, or that came from a profile whose
    /// browser is denied, or nil to pass it on.
    static func targetRulesResultRefusal(
        url: String?, tabId: Int?, profileName: String?, rules: TargetRules,
        browser: NativeBrowserSiteRules.ChromiumBrowser = NativeBrowserSiteRules.googleChrome
    ) -> BridgeResponse? {
        if let message = browserRefusalMessage(browser: browser, rules: rules) {
            return targetBlockedResponse(message, tabId: tabId, profileName: profileName)
        }
        guard rules.blocksURL(url) else { return nil }
        return targetBlockedResponse(TargetRules.blockedSiteMessage(host: nil, afterResult: true), tabId: tabId, profileName: profileName)
    }

    /// A download may cross sites between its initiating page, original URL and final URL.
    static func targetRulesPermitDownload(urls: [String?], rules: TargetRules) -> Bool {
        guard rules.hasSiteRules else { return true }
        guard !urls.contains(where: rules.blocksURL) else { return false }
        return rules.mode != .allow || urls.contains { TargetRules.sanitizeDownloadURL($0) != nil }
    }

    static func filteredBatchConsole(_ lines: [String]?, pageURL: String?, rules: TargetRules) -> [String]? {
        // The batch wire format carries strings, not per-frame provenance. With site rules active we cannot
        // prove that a line did not originate in a blocked iframe. Console extract carries that provenance.
        guard !rules.blocksBrowser, !rules.hasSiteRules, !rules.blocksURL(pageURL) else { return nil }
        return lines?.map(AuditRedactor.sanitizeConsoleText)
    }

    static func filteredConsoleResult(_ result: BrowserExtractResult, rules: TargetRules) -> BrowserExtractResult {
        let payload = result.jsonResult.flatMap {
            try? JSONDecoder().decode(BrowserConsoleExtractPayload.self, from: Data($0.utf8))
        }
        let entries = (payload?.entries ?? []).compactMap { entry -> BrowserConsoleEntry? in
            let sources = [entry.frameOrigin, entry.url].compactMap { $0 }.filter { !$0.isEmpty }
            guard !rules.blocksBrowser, !sources.contains(where: rules.blocksURL),
                  !rules.hasSiteRules || (entry.frameOrigin.map { TargetRules.host(ofURL: $0) != nil } == true
                    && sources.allSatisfy { TargetRules.host(ofURL: $0) != nil }) else { return nil }
            var clean = entry
            clean.text = AuditRedactor.sanitizeConsoleText(entry.text)
            clean.url = entry.url.map(AuditRedactor.sanitizeConsoleText)
            clean.stack = entry.stack.map(AuditRedactor.sanitizeConsoleText)
            clean.frameOrigin = entry.frameOrigin.map(AuditRedactor.sanitizeConsoleText)
            return clean
        }
        let filtered = BrowserConsoleExtractPayload(entries: entries, droppedCount: payload?.droppedCount ?? 0,
                                                    repeatedCount: payload?.repeatedCount ?? 0)
        var safe = BrowserExtractResult(mode: "console", tabId: result.tabId, url: result.url, title: result.title,
                                        latencyMs: result.latencyMs, rowCount: entries.count)
        safe.jsonResult = (try? JSONEncoder().encode(filtered)).map { String(decoding: $0, as: UTF8.self) }
        return safe
    }

    /// True when a stream frame (or cached frame) shows a page the rules block, or comes from a denied browser.
    static func targetRulesBlockFrame(
        url: String?, browser: NativeBrowserSiteRules.ChromiumBrowser = NativeBrowserSiteRules.googleChrome
    ) -> Bool {
        let rules = TargetRulesStore.shared.rules
        return browserRefusalMessage(browser: browser, rules: rules) != nil || rules.blocksURL(url)
    }

    /// A tab list without the tabs on blocked sites (TARGET_BLOCKED when Chrome itself, or the profile's browser,
    /// is denied).
    static func hidingBlockedTabs(
        _ response: BridgeResponse, browser: NativeBrowserSiteRules.ChromiumBrowser = NativeBrowserSiteRules.googleChrome
    ) -> BridgeResponse {
        let rules = TargetRulesStore.shared.rules
        if let message = browserRefusalMessage(browser: browser, rules: rules) {
            return targetBlockedResponse(message, profileName: response.profileName)
        }
        guard let tabs = response.tabs else { return response }
        let visible = rules.visibleTabs(tabs)
        guard visible.count != tabs.count else { return response }
        return BridgeResponse(
            ok: response.ok,
            tabId: response.tabId,
            profileName: response.profileName,
            url: response.url,
            title: response.title,
            tabs: visible,
            extractResult: response.extractResult,
            screenshot: response.screenshot,
            snapshot: response.snapshot,
            actionResult: response.actionResult,
            error: response.error,
            windowId: response.windowId,
            restricted: response.restricted,
            closedTabs: response.closedTabs,
            keptTabs: response.keptTabs,
            ownershipKey: response.ownershipKey,
            createdTab: response.createdTab,
            screenshotData: response.screenshotData,
            deferredMutationsForRule: response.deferredMutationsForRule,
            axNodes: response.axNodes,
            axCompacted: response.axCompacted
        )
    }
}
