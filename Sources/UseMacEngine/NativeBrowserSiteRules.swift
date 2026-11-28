import ApplicationServices
import Foundation
import UseMacProtocol

/// Site-rule preflight for native requests on Chromium windows.
public enum NativeBrowserSiteRules {
    public struct ProbeResult: Equatable, Sendable {
        public var axURL: String?
        public var bridgeURL: String?
        public var bridgeAmbiguous: Bool
        public var bridgeAvailable: Bool
        public var bridgeFailureReason: String?

        public init(
            axURL: String? = nil,
            bridgeURL: String? = nil,
            bridgeAmbiguous: Bool = false,
            bridgeAvailable: Bool = false,
            bridgeFailureReason: String? = nil
        ) {
            self.axURL = axURL
            self.bridgeURL = bridgeURL
            self.bridgeAmbiguous = bridgeAmbiguous
            self.bridgeAvailable = bridgeAvailable
            self.bridgeFailureReason = bridgeFailureReason
        }
    }

    public struct BridgeMatch: Equatable, Sendable {
        public var url: String?
        public var ambiguous: Bool
        /// True when any candidate active tab that could belong to this window is on a blocked site.
        public var blockedCandidateFound: Bool
    }

    /// A Chromium browser UseMac knows. `family` is what the extension can tell from inside the browser (its
    /// hello `browser`): it can't tell Chrome's release channels, Arc or Chromium from Google Chrome.
    public struct ChromiumBrowser: Equatable, Sendable {
        public let bundleId: String
        /// The app's name, as `list_apps` shows it and native observe/act take it.
        public let appName: String
        public let family: String
        /// The page that lists the browser's extensions.
        public let extensionsPage: String
    }

    public static let googleChrome = ChromiumBrowser(
        bundleId: "com.google.Chrome", appName: "Google Chrome", family: "chrome", extensionsPage: "chrome://extensions"
    )

    /// The Chromium browsers UseMac knows. The first browser of a family is the one an extension of that family
    /// means unless the running apps say otherwise (`browser(reported:runningBundleIds:)`). `isChromiumApp` matches
    /// each bundle ID as a prefix, so other builds (`com.brave.Browser.beta`, `com.operasoftware.OperaGX`) count too.
    public static let knownBrowsers: [ChromiumBrowser] = [
        googleChrome,
        ChromiumBrowser(bundleId: "com.google.Chrome.beta", appName: "Google Chrome Beta", family: "chrome", extensionsPage: "chrome://extensions"),
        ChromiumBrowser(bundleId: "com.google.Chrome.dev", appName: "Google Chrome Dev", family: "chrome", extensionsPage: "chrome://extensions"),
        ChromiumBrowser(bundleId: "com.google.Chrome.canary", appName: "Google Chrome Canary", family: "chrome", extensionsPage: "chrome://extensions"),
        ChromiumBrowser(bundleId: "company.thebrowser.Browser", appName: "Arc", family: "chrome", extensionsPage: "chrome://extensions"),
        ChromiumBrowser(bundleId: "org.chromium.Chromium", appName: "Chromium", family: "chrome", extensionsPage: "chrome://extensions"),
        ChromiumBrowser(bundleId: "com.brave.Browser", appName: "Brave Browser", family: "brave", extensionsPage: "brave://extensions"),
        ChromiumBrowser(bundleId: "com.brave.Browser.beta", appName: "Brave Browser Beta", family: "brave", extensionsPage: "brave://extensions"),
        ChromiumBrowser(bundleId: "com.brave.Browser.nightly", appName: "Brave Browser Nightly", family: "brave", extensionsPage: "brave://extensions"),
        ChromiumBrowser(bundleId: "com.microsoft.edgemac", appName: "Microsoft Edge", family: "edge", extensionsPage: "edge://extensions"),
        ChromiumBrowser(bundleId: "com.microsoft.edgemac.Beta", appName: "Microsoft Edge Beta", family: "edge", extensionsPage: "edge://extensions"),
        ChromiumBrowser(bundleId: "com.microsoft.edgemac.Dev", appName: "Microsoft Edge Dev", family: "edge", extensionsPage: "edge://extensions"),
        ChromiumBrowser(bundleId: "com.microsoft.edgemac.Canary", appName: "Microsoft Edge Canary", family: "edge", extensionsPage: "edge://extensions"),
        ChromiumBrowser(bundleId: "com.operasoftware.Opera", appName: "Opera", family: "opera", extensionsPage: "opera://extensions"),
        ChromiumBrowser(bundleId: "com.operasoftware.OperaGX", appName: "Opera GX", family: "opera", extensionsPage: "opera://extensions")
    ]

    /// The browser a connected extension runs in. `reported` is its hello `browser` (`chrome`, `edge`, `brave` or
    /// `opera`). None (an older extension) or an unknown value means Google Chrome. For a known family the running
    /// apps pick: its first browser when that one runs, else the one other browser of the family that runs (Chrome
    /// Beta, Arc, …). When that is not certain, the family's first browser (Google Chrome for `chrome`).
    public static func browser(reported: String?, runningBundleIds: Set<String> = []) -> ChromiumBrowser {
        let family = reported?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let members = knownBrowsers.filter { $0.family == family }
        guard let primary = members.first else { return googleChrome }
        let running = Set(runningBundleIds.map { $0.lowercased() })
        if running.contains(primary.bundleId.lowercased()) { return primary }
        let others = members.filter { $0 != primary && running.contains($0.bundleId.lowercased()) }
        if others.count == 1, let only = others.first { return only }
        return primary
    }

    /// The known browser with exactly this bundle ID (any case), or nil.
    public static func browser(bundleId: String?) -> ChromiumBrowser? {
        guard let id = nonempty(bundleId) else { return nil }
        return knownBrowsers.first { $0.bundleId.caseInsensitiveCompare(id) == .orderedSame }
    }

    /// The connected profile to ask about a native window of the app with `bundleId`: the only profile running in
    /// that browser, when no other profile has its name (the bridge picks profiles by name). Nil leaves the choice
    /// to the bridge, as before.
    public static func profileName(forAppBundleId bundleId: String?, in profiles: [BrowserProfileStatus]) -> String? {
        guard let id = nonempty(bundleId) else { return nil }
        let matches = profiles.filter { $0.browserBundleId?.caseInsensitiveCompare(id) == .orderedSame }
        guard matches.count == 1, let profile = matches.first else { return nil }
        let name = profile.profileName.lowercased()
        guard profiles.filter({ $0.profileName.lowercased() == name }).count == 1 else { return nil }
        return profile.profileName
    }

    /// True for Chromium-family desktop browsers, including the Chrome release channels.
    public static func isChromiumApp(bundleId: String?, name: String?) -> Bool {
        if let bundleId = nonempty(bundleId)?.lowercased() {
            return knownBrowsers.contains { bundleId.hasPrefix($0.bundleId.lowercased()) }
        }
        guard let name = nonempty(name)?.lowercased() else { return false }
        return name == "arc" || ["chrome", "chromium", "brave", "microsoft edge", "opera"].contains(where: name.contains)
    }

    /// True when `url` is a browser-restricted page that extensions cannot script (chrome://, Web Store, etc.).
    /// The Chrome Web Store counts in every browser; Edge Add-ons and Opera's add-ons site only in that browser
    /// when `browserBundleId` names a known one (the extension's `restrictedPageReason` does the same), and in every
    /// browser otherwise.
    public static func isRestrictedBrowserURL(_ url: String?, browserBundleId: String? = nil) -> Bool {
        guard let text = nonempty(url), let parsed = URL(string: text, encodingInvalidCharacters: false) else {
            return false
        }
        let browserFamily = nonempty(browserBundleId).flatMap { id in
            knownBrowsers.first { id.lowercased().hasPrefix($0.bundleId.lowercased()) }?.family
        }
        let storeApplies = { (family: String) in browserFamily == nil || browserFamily == family }
        let path = parsed.path.lowercased()
        switch parsed.scheme?.lowercased() {
        case "chrome", "chrome-extension", "chrome-untrusted", "edge", "brave", "arc", "opera", "devtools", "view-source":
            return true
        case "about":
            // Foundation exposes no path for opaque about: URLs.
            let page = text.dropFirst("about:".count).prefix { $0 != "?" && $0 != "#" }.lowercased()
            return page != "blank" && page != "srcdoc"
        default:
            break
        }
        switch parsed.host?.lowercased() {
        case "chromewebstore.google.com":
            return true
        case "addons.opera.com":
            return storeApplies("opera")
        case "chrome.google.com":
            return path == "/webstore" || path.hasPrefix("/webstore/")
        case "microsoftedge.microsoft.com":
            return storeApplies("edge") && (path == "/addons" || path.hasPrefix("/addons/"))
        default:
            return false
        }
    }

    /// Matches the window title against active tabs returned by the extension.
    public static func matchActiveTab(windowTitle: String?, tabs: [BrowserTabInfo], rules: TargetRules) -> BridgeMatch {
        let activeTabs = tabs.filter(\.active)
        let matches: [BrowserTabInfo]
        if let windowTitle = nonempty(windowTitle) {
            let title = pageTitle(from: windowTitle)
            matches = activeTabs.filter { tab in
                guard let tabTitle = nonempty(tab.title)?.lowercased() else { return false }
                return title == tabTitle || isTruncatedTitle(title, of: tabTitle) || isTruncatedTitle(tabTitle, of: title)
            }
        } else {
            matches = []
        }

        guard let first = matches.first else {
            return BridgeMatch(url: nil, ambiguous: !activeTabs.isEmpty, blockedCandidateFound: false)
        }
        let ambiguous = matches.contains { $0.url != first.url }
        return BridgeMatch(
            url: ambiguous || nonempty(first.url) == nil ? nil : first.url,
            ambiguous: ambiguous,
            blockedCandidateFound: matches.contains { rules.blocksURL($0.url) }
        )
    }

    /// Returns a refusal when the window's site is blocked or cannot be confirmed.
    public static func evaluate(rules: TargetRules, probe: ProbeResult, blockedCandidateFound: Bool = false) -> String? {
        guard rules.hasSiteRules else { return nil }
        return decision(rules: rules, probe: probe, blockedCandidateFound: blockedCandidateFound).blockedMessage
    }

    struct WindowSiteDecision {
        var policy: TargetRules.AccessPolicy = .allow
        var site: TargetRules.Site?
        var unconfirmedMessage: String?
        var blockedMessage: String?
    }

    static func decision(rules: TargetRules, probe: ProbeResult, blockedCandidateFound: Bool = false) -> WindowSiteDecision {
        if rules.blocksBrowser {
            return WindowSiteDecision(policy: .block, blockedMessage: TargetRules.blockedBrowserMessage)
        }
        let axURL = validURL(probe.axURL)
        let bridgeURL = validURL(probe.bridgeURL)
        let axPolicy = rules.effectiveSitePolicy(url: axURL)
        let bridgePolicy = rules.effectiveSitePolicy(url: bridgeURL)
        let policy = axPolicy.combined(with: bridgePolicy)
        if policy == .block || blockedCandidateFound {
            let url = axPolicy == .block ? axURL : bridgeURL
            let site = url.flatMap(TargetRules.site(ofURL:))
            return WindowSiteDecision(policy: .block, site: site, blockedMessage: TargetRules.blockedSiteMessage(host: nil))
        }
        if axURL != nil || (bridgeURL != nil && !probe.bridgeAmbiguous) {
            let url = axPolicy == policy ? axURL ?? bridgeURL : bridgeURL
            return WindowSiteDecision(policy: policy, site: url.flatMap(TargetRules.site(ofURL:)))
        }

        let reason: String
        if probe.bridgeAmbiguous {
            reason = "multiple Chrome windows matched the window title"
        } else if let failure = probe.bridgeFailureReason, !failure.isEmpty {
            reason = failure
        } else if !probe.bridgeAvailable {
            reason = "the window's active URL could not be read via Accessibility and the Chrome extension is not connected"
        } else {
            reason = "the window's active tab URL is not known yet"
        }
        let message = TargetRules.unconfirmedSiteMessage(reason: reason)
        return WindowSiteDecision(policy: .block, unconfirmedMessage: message, blockedMessage: message)
    }

    /// Reads the active document URL from the window's accessibility tree, not from browser chrome text.
    public static func axWebAreaURL(pid: pid_t, windowTitle: String? = nil) -> String? {
        guard pid > 0 else { return nil }
        let window = WindowResolver.focusedWindow(pid: pid)?.element
            ?? nonempty(windowTitle).flatMap { WindowResolver.window(pid: pid, titleContains: $0) }
        guard let window else { return nil }

        let maxNodes = 80
        let maxDepth = 10
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var next = 0
        var foundWebArea = false

        while next < queue.count {
            let (element, depth) = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(element, 0.35)
            if attribute(kAXRoleAttribute, of: element) as? String == "AXWebArea" {
                foundWebArea = true
                if let url = documentURL(kAXURLAttribute, of: element) ?? documentURL(kAXDocumentAttribute, of: element) {
                    return url
                }
                // A frame inside the web area is not the active tab's document.
                continue
            }

            guard depth < maxDepth, queue.count < maxNodes,
                  let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] else { continue }
            let count = maxNodes - queue.count
            queue.append(contentsOf: children.prefix(count).map { ($0, depth + 1) })
        }

        return foundWebArea ? nil : documentURL(kAXDocumentAttribute, of: window)
    }

    /// Checks the selected Chromium app before a native request can read or act on it.
    public static func blockedMessage(
        for app: AppDescriptor,
        rules: TargetRules = TargetRulesStore.shared.rules,
        chromeBridge: ChromeExtensionBridge? = nil
    ) async -> String? {
        guard rules.hasSiteRules else { return nil }
        return await windowSiteDecision(for: app, rules: rules, chromeBridge: chromeBridge).blockedMessage
    }

    /// Refuses native mutations on blocked, unconfirmed or Read-only Chromium sites.
    public static func mutatingPolicyRefusal(
        for app: AppDescriptor,
        rules: TargetRules = TargetRulesStore.shared.rules,
        chromeBridge: ChromeExtensionBridge? = nil
    ) async -> (code: String, message: String)? {
        let result = await windowSiteDecision(for: app, rules: rules, chromeBridge: chromeBridge)
        if let message = result.blockedMessage {
            return (TargetRules.errorCode, message)
        }
        if result.policy == .readOnly {
            return ("POLICY_BLOCKED", TargetRules.readOnlySiteMessage(host: result.site?.host))
        }
        return nil
    }

    /// Resolves the active document's site policy for native Chromium automation.
    public static func effectiveWindowSitePolicy(
        for app: AppDescriptor,
        rules: TargetRules = TargetRulesStore.shared.rules,
        chromeBridge: ChromeExtensionBridge? = nil
    ) async -> (policy: TargetRules.AccessPolicy, host: String?, unconfirmedMessage: String?) {
        let result = await windowSiteDecision(for: app, rules: rules, chromeBridge: chromeBridge)
        return (result.policy, result.site?.host, result.unconfirmedMessage)
    }

    static func windowSiteDecision(
        for app: AppDescriptor, rules: TargetRules, chromeBridge: ChromeExtensionBridge?
    ) async -> WindowSiteDecision {
        guard isChromiumApp(bundleId: app.bundleId, name: app.name), rules.hasGovernedSiteRules else {
            return WindowSiteDecision()
        }
        if rules.blocksBrowser { return decision(rules: rules, probe: ProbeResult()) }

        let axURL = axWebAreaURL(pid: app.pid, windowTitle: app.windowTitle)
        var probe = ProbeResult(axURL: axURL)
        guard axURL == nil, let chromeBridge else { return decision(rules: rules, probe: probe) }

        let profiles = chromeBridge.connectedProfiles()
        guard !profiles.isEmpty else { return decision(rules: rules, probe: probe) }
        probe.bridgeAvailable = true

        guard Set(profiles.map { $0.profileName.lowercased() }).count == profiles.count else {
            probe.bridgeFailureReason = "multiple Chrome profiles share the same name"
            return decision(rules: rules, probe: probe)
        }
        let profileQueries: [String?] = profiles.count == 1 ? [nil] : profiles.map { $0.profileName }

        var tabs: [BrowserTabInfo] = []
        for profile in profileQueries {
            let listing = await chromeBridge.unfilteredTabs(
                profile: profile,
                timeoutSeconds: ChromeExtensionBridge.targetRulesLookupTimeoutSeconds
            )
            if !listing.ok {
                probe.bridgeFailureReason = "the tab lookup failed"
            } else if let profileTabs = listing.tabs {
                tabs.append(contentsOf: profileTabs)
            } else {
                probe.bridgeFailureReason = "Chrome did not list its tabs"
            }
        }

        let match = matchActiveTab(windowTitle: app.windowTitle, tabs: tabs, rules: rules)
        // A partial list can identify a blocked candidate but cannot confirm a unique allowed tab.
        if probe.bridgeFailureReason == nil { probe.bridgeURL = match.url }
        probe.bridgeAmbiguous = match.ambiguous
        return decision(rules: rules, probe: probe, blockedCandidateFound: match.blockedCandidateFound)
    }

    private static func nonempty(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func pageTitle(from windowTitle: String) -> String {
        // The greedy first group preserves browser names occurring in the page title itself.
        let browserSuffix = #"^(.+)\s+[-—–]\s+(?:Google Chrome(?: (?:Beta|Canary|Dev))?|Chromium|Brave(?: Browser)?|Microsoft Edge(?: (?:Beta|Canary|Dev))?|Arc|Opera(?: GX)?)(?:\s+[-—–]\s+.+)?$"#
        return windowTitle.replacingOccurrences(of: browserSuffix, with: "$1", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func isTruncatedTitle(_ title: String, of fullTitle: String) -> Bool {
        guard let ellipsis = ["…", "..."].first(where: title.hasSuffix),
              let prefix = nonempty(String(title.dropLast(ellipsis.count))) else { return false }
        return fullTitle.hasPrefix(prefix)
    }

    private static func validURL(_ raw: String?) -> String? {
        guard let text = nonempty(raw), let url = URL(string: text, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased() else { return nil }
        let address = text.dropFirst(scheme.count + 1)
        switch scheme {
        case "http", "https", "ws", "wss", "chrome", "chrome-extension", "chrome-untrusted", "edge", "brave", "arc", "opera", "devtools":
            guard address.hasPrefix("//"), url.host?.isEmpty == false else { return nil }
        case "file":
            guard address.hasPrefix("//"), url.path.hasPrefix("/") else { return nil }
        case "about":
            guard !address.isEmpty else { return nil }
        case "blob":
            let hasOpaqueOrigin = address.hasPrefix("null/") && address.count > "null/".count
            let hasFileOrigin = address.hasPrefix("file:///") && address.count > "file:///".count
            guard hasOpaqueOrigin || hasFileOrigin || TargetRules.host(ofURL: text) != nil else { return nil }
        default:
            return nil
        }
        return text
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func documentURL(_ name: String, of element: AXUIElement) -> String? {
        let value = attribute(name, of: element)
        if let url = value as? URL { return validURL(url.absoluteString) }
        return validURL(value as? String)
    }
}
