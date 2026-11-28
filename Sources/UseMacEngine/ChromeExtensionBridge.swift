import Foundation
import UseMacProtocol
import Network

/// Decides whether a Chrome window may appear in the UseMac preview: only when it is showing a UseMac tab.
public enum UsemacTabPrivacy {
    /// Chrome titles its window after the active tab (plus indicators such as a speaker emoji), so the window
    /// shows a UseMac tab when an active UseMac tab's title starts the window title.
    public static func windowShowsUsemacTab(windowTitle: String, tabs: [BrowserTabInfo]) -> Bool {
        let window = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !window.isEmpty else { return false }
        return tabs.contains { tab in
            guard tab.active, tab.usemac == true else { return false }
            let tabTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return !tabTitle.isEmpty && window.hasPrefix(tabTitle)
        }
    }
}

public final class ChromeExtensionBridge: @unchecked Sendable {
    public struct BridgeResponse: Sendable {
        public let ok: Bool
        public let tabId: Int?
        public let profileName: String?
        public let url: String?
        public let title: String?
        public let tabs: [BrowserTabInfo]?
        public let extractResult: BrowserExtractResult?
        public let screenshot: ScreenshotResult?
        public let snapshot: WindowSnapshot?
        public let actionResult: BatchActionResult?
        public let error: RPCErrorPayload?
        /// Chrome window of `tabId` (sent by `open`, including `newWindow`, and by restricted `act` answers).
        public let windowId: Int?
        /// True when the tab is on a page Chrome does not let extensions script (docs/BRIDGE-PROTOCOL.md).
        public let restricted: Bool?
        /// `close_owned_tabs`: tabs UseMac closed, and tabs it kept open with the reason.
        public let closedTabs: [OwnedTabOutcome]?
        public let keptTabs: [OwnedTabOutcome]?
        /// Stable extension instance identity, falling back to the session's profile name for older extensions.
        public var ownershipKey: String? = nil
        /// Whether an open command created a tab rather than navigating an existing one.
        public var createdTab: Bool? = nil

        public init(
            ok: Bool,
            tabId: Int? = nil,
            profileName: String? = nil,
            url: String? = nil,
            title: String? = nil,
            tabs: [BrowserTabInfo]? = nil,
            extractResult: BrowserExtractResult? = nil,
            screenshot: ScreenshotResult? = nil,
            snapshot: WindowSnapshot? = nil,
            actionResult: BatchActionResult? = nil,
            error: RPCErrorPayload? = nil,
            windowId: Int? = nil,
            restricted: Bool? = nil,
            closedTabs: [OwnedTabOutcome]? = nil,
            keptTabs: [OwnedTabOutcome]? = nil,
            ownershipKey: String? = nil,
            createdTab: Bool? = nil
        ) {
            self.ok = ok
            self.tabId = tabId
            self.profileName = profileName
            self.url = url
            self.title = title
            self.tabs = tabs
            self.extractResult = extractResult
            self.screenshot = screenshot
            self.snapshot = snapshot
            self.actionResult = actionResult
            self.error = error
            self.windowId = windowId
            self.restricted = restricted
            self.closedTabs = closedTabs
            self.keptTabs = keptTabs
            self.ownershipKey = ownershipKey
            self.createdTab = createdTab
        }
    }

    public struct OwnedTabOutcome: Decodable, Sendable, Equatable {
        public let tabId: Int
        public let title: String?
        public let reason: String?
    }

    public struct CachedBrowserFrame: Sendable {
        public let jpegData: Data
        public let viewportWidth: Int
        public let viewportHeight: Int
        public let profileName: String
        public let tabId: Int?
        public let url: String?
        public let title: String
        public let capturedAt: Date
        /// The frame shows UseMac's tab indicator (border and pill), so agents must not get it as a screenshot.
        public var showsIndicator: Bool = false
        /// The browser of the profile that sent it, so a frame cached before the user denied that browser is dropped.
        public var browser: NativeBrowserSiteRules.ChromiumBrowser = NativeBrowserSiteRules.googleChrome
    }

    static let maxUnreadySessions = 8
    private static let challengeTimeoutSeconds: UInt64 = 10
    static let maxActTimeoutSeconds: TimeInterval = 120.0
    static let notPairedMessage = "A Chrome profile is connected but not paired. Open the UseMac extension popup and paste the pairing key from UseMac → Settings → General → Chrome Extension."

    private let configuredPort: UInt16
    private let pairingStore: BridgePairingStore
    let queue = DispatchQueue(label: "app.usemac.chrome-bridge", qos: .userInitiated)
    let lock = NSLock()
    private let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    private var listener: NWListener?
    private var activeKey: BridgeKey?
    var sessions: [String: ExtensionSession] = [:]
    var sessionOrder: [String] = []
    var pendingRequests: [String: PendingRequest] = [:]
    var cachedFramesByTab: [String: CachedBrowserFrame] = [:]
    var latestCachedFrame: CachedBrowserFrame?
    /// Live `lowercased(profileName) -> [tabId: CachedTabURL]` cache populated by `tab_url` push events and `tabs`/`open` responses.
    var tabUrlsByProfile: [String: [Int: CachedTabURL]] = [:]
    /// Lowercased profile names whose active session has pushed at least one `tab_url` event.
    var tabUrlPushProfiles: Set<String> = []
    private let originLog = ExtensionOriginLog()
    /// The extension copy inside UseMac.app: its version and the ID Chrome gives that folder when loaded unpacked.
    public let bundledExtension: BundledChromeExtension?

    private var _listeningPort: UInt16 = 0
    private var _baseCommandTimeoutSeconds: TimeInterval = 15.0
    var _onBrowserFrame: (@Sendable (_ tabId: Int?, _ jpegData: Data, _ viewportWidth: Int, _ viewportHeight: Int, _ profileName: String, _ title: String) -> Void)?
    var _onBrowserCursor: (@Sendable (BrowserCursorEvent) -> Void)?
    var _onBrowserStreamStopped: (@Sendable (_ profileName: String, _ tabId: Int?) -> Void)?
    var _onBrowserStreamPaused: (@Sendable (_ profileName: String, _ tabId: Int) -> Void)?
    var _onProfilesChanged: (@Sendable ([BrowserProfileStatus]) -> Void)?
    var _ownedTabIdsProvider: (@Sendable (String) -> [Int])?
    var _onPairingStateChanged: (@Sendable () -> Void)?
    var _onTabStreamEnded: (@Sendable (_ profileName: String, _ tabId: Int, _ reason: String?) -> Void)?
    private var _runningBundleIds: @Sendable () -> Set<String> = { WorkspaceMonitor.runningBundleIds() }

    /// The running apps' bundle IDs, read at each hello to tell which browser the extension runs in. Tests replace it.
    internal var runningBundleIds: @Sendable () -> Set<String> {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _runningBundleIds
        }
        set {
            lock.lock()
            _runningBundleIds = newValue
            lock.unlock()
        }
    }

    internal var baseCommandTimeoutSeconds: TimeInterval {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _baseCommandTimeoutSeconds
        }
        set {
            lock.lock()
            _baseCommandTimeoutSeconds = newValue
            lock.unlock()
        }
    }

    public var listeningPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return _listeningPort
    }

    public var onBrowserFrame: (@Sendable (_ tabId: Int?, _ jpegData: Data, _ viewportWidth: Int, _ viewportHeight: Int, _ profileName: String, _ title: String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onBrowserFrame
        }
        set {
            lock.lock()
            _onBrowserFrame = newValue
            lock.unlock()
        }
    }

    public var onBrowserCursor: (@Sendable (BrowserCursorEvent) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onBrowserCursor
        }
        set {
            lock.lock()
            _onBrowserCursor = newValue
            lock.unlock()
        }
    }

    /// The tab is still open but its live stream stopped (idle timeout, or another tab took its streaming slot).
    public var onBrowserStreamPaused: (@Sendable (_ profileName: String, _ tabId: Int) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onBrowserStreamPaused
        }
        set {
            lock.lock()
            _onBrowserStreamPaused = newValue
            lock.unlock()
        }
    }

    public var onBrowserStreamStopped: (@Sendable (_ profileName: String, _ tabId: Int?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onBrowserStreamStopped
        }
        set {
            lock.lock()
            _onBrowserStreamStopped = newValue
            lock.unlock()
        }
    }

    /// Every `stream_stopped` that names a tab, with the extension's reason ("closed" when the tab is gone; older
    /// extensions send none). The engine forgets closed tabs with it; the preview uses onBrowserStreamStopped/Paused.
    public var onTabStreamEnded: (@Sendable (_ profileName: String, _ tabId: Int, _ reason: String?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onTabStreamEnded
        }
        set {
            lock.lock()
            _onTabStreamEnded = newValue
            lock.unlock()
        }
    }

    public var onProfilesChanged: (@Sendable ([BrowserProfileStatus]) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onProfilesChanged
        }
        set {
            lock.lock()
            _onProfilesChanged = newValue
            lock.unlock()
        }
    }

    public var onPairingStateChanged: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onPairingStateChanged
        }
        set {
            lock.lock()
            _onPairingStateChanged = newValue
            lock.unlock()
        }
    }

    public func setOwnedTabIdsProvider(_ provider: (@Sendable (String) -> [Int])?) {
        lock.lock()
        _ownedTabIdsProvider = provider
        lock.unlock()
    }

    /// Restores owned tabs on the named profile; never falls back to an unrelated session.
    public func sendOwnedTabsSync(profile: String, tabIds: [Int]) {
        lock.lock()
        let connection = readySessionsLocked().first {
            $0.profileName.caseInsensitiveCompare(profile) == .orderedSame
        }?.connection
        lock.unlock()
        if let connection {
            sendEncodable(SyncOwnedTabsWireMessage(tabIds: tabIds), on: connection)
        }
    }

    public init(
        port: UInt16 = UseMacDefaults.defaultExtensionPort,
        pairingStore: BridgePairingStore = BridgePairingStore(),
        bundledExtension: BundledChromeExtension? = BundledChromeExtension.locate()
    ) {
        self.configuredPort = port
        self.pairingStore = pairingStore
        self.bundledExtension = bundledExtension
    }

    deinit {
        stop()
    }

    public func pairingKeyText() -> String? {
        lock.lock()
        if let key = activeKey {
            lock.unlock()
            return key.text
        }
        lock.unlock()

        guard let loaded = try? pairingStore.loadOrCreateKey() else {
            return nil
        }

        lock.lock()
        if activeKey == nil {
            activeKey = loaded
        }
        let resolved = activeKey ?? loaded
        lock.unlock()
        return resolved.text
    }

    public func resetPairingKey() -> String? {
        guard let newKey = try? pairingStore.resetKey() else {
            return nil
        }

        lock.lock()
        activeKey = newKey
        let hadReadyProfiles = !readySessionsLocked().isEmpty
        let hadPendingPairing = !pendingPairingProfilesLocked().isEmpty
        let activeSessions = Array(sessions.values)
        let streamingSessions = activeSessions.filter { $0.isReady && $0.streamingTabId != nil }
        sessions.removeAll()
        sessionOrder.removeAll()
        tabUrlsByProfile.removeAll()
        tabUrlPushProfiles.removeAll()

        let pending = pendingRequests
        pendingRequests.removeAll()
        let profilesHandler = _onProfilesChanged
        let pairingHandler = _onPairingStateChanged
        let stoppedHandler = _onBrowserStreamStopped
        lock.unlock()

        for session in activeSessions {
            session.cancelChallengeTimeout()
            session.connection.cancel()
        }
        for entry in pending.values {
            entry.timeoutTask.cancel()
            entry.continuation.resume(returning: BridgeResponse(
                ok: false,
                error: RPCErrorPayload(
                    code: "EXTENSION_NOT_CONNECTED",
                    message: "Chrome extension pairing key was reset"
                )
            ))
        }
        for session in streamingSessions {
            stoppedHandler?(session.profileName, session.streamingTabId)
        }
        if hadReadyProfiles {
            profilesHandler?([])
        }
        if hadPendingPairing {
            pairingHandler?()
        }
        return newKey.text
    }

    public func pendingPairingProfiles() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return pendingPairingProfilesLocked()
    }

    public func start() {
        lock.lock()
        if listener != nil {
            lock.unlock()
            return
        }
        lock.unlock()

        guard let loadedKey = try? pairingStore.loadOrCreateKey() else {
            return
        }

        let originLog = self.originLog
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = 32 * 1024 * 1024
        wsOptions.setClientRequestHandler(queue) { _, headers in
            guard let originHeader = headers.first(where: { $0.name.caseInsensitiveCompare("Origin") == .orderedSame })?.value else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: [("Connection", "close")])
            }
            guard let extId = BridgeOriginPolicy.extensionId(fromOrigin: originHeader) else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: [("Connection", "close")])
            }

            // Store builds accept the store ID and the app's own unpacked folder; beta builds accept any extension.
            let allowed = BridgeOriginPolicy.allowedExtensionIds()
            if !allowed.isEmpty && !allowed.contains(extId) {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: [("Connection", "close")])
            }
            if ChromeExtensionID.isValid(extId) {
                originLog.record(extId)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil, additionalHeaders: nil)
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let nwPort: NWEndpoint.Port = configuredPort == 0
            ? .any
            : (NWEndpoint.Port(rawValue: configuredPort) ?? .any)
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: nwPort
        )

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            return
        }

        lock.lock()
        if listener != nil {
            lock.unlock()
            newListener.cancel()
            return
        }
        self.activeKey = loadedKey
        self.listener = newListener
        self._listeningPort = configuredPort
        lock.unlock()

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener else { return }
            switch state {
            case .ready:
                let assigned = newListener.port?.rawValue ?? self.configuredPort
                self.lock.lock()
                if self.listener === newListener {
                    self._listeningPort = assigned
                }
                self.lock.unlock()
            case .failed, .cancelled:
                self.lock.lock()
                if self.listener === newListener {
                    self.listener = nil
                    self._listeningPort = 0
                }
                self.lock.unlock()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.acceptConnection(connection)
        }

        newListener.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let activeListener = listener
        listener = nil
        _listeningPort = 0

        let hadPendingPairing = !pendingPairingProfilesLocked().isEmpty
        let activeSessions = Array(sessions.values)
        sessions.removeAll()
        sessionOrder.removeAll()
        tabUrlsByProfile.removeAll()
        tabUrlPushProfiles.removeAll()

        let pending = pendingRequests
        pendingRequests.removeAll()
        let profilesHandler = _onProfilesChanged
        let pairingHandler = _onPairingStateChanged
        lock.unlock()

        activeListener?.cancel()
        for session in activeSessions {
            session.cancelChallengeTimeout()
            session.connection.cancel()
        }
        for entry in pending.values {
            entry.timeoutTask.cancel()
            entry.continuation.resume(returning: BridgeResponse(
                ok: false,
                error: RPCErrorPayload(
                    code: "EXTENSION_NOT_CONNECTED",
                    message: "Chrome extension bridge stopped"
                )
            ))
        }
        profilesHandler?([])
        if hadPendingPairing {
            pairingHandler?()
        }
    }

    public func connectedProfiles() -> [BrowserProfileStatus] {
        lock.lock()
        defer { lock.unlock() }
        return readySessionsLocked().map(\.status)
    }

    /// The browser of the profile that `profileQuery` picks (matched as for browser commands), or Google Chrome
    /// when no connected profile matches.
    public func browser(forProfile profileQuery: String?) -> NativeBrowserSiteRules.ChromiumBrowser {
        lock.lock()
        defer { lock.unlock() }
        return resolveSessionLocked(profileQuery: profileQuery)?.browser ?? NativeBrowserSiteRules.googleChrome
    }

    public func cancelActiveCommands(tabId: Int? = nil) {
        lock.lock()
        let targets = readySessionsLocked().map(\.connection)
        lock.unlock()

        let cancelMsg = CancelWireMessage(tabId: tabId)
        for connection in targets {
            sendEncodable(cancelMsg, on: connection)
        }
    }

    var _onUserStopRequested: (@Sendable (_ profileName: String, _ tabId: Int?) -> Void)?

    func handleHello(_ payload: HelloPayload?, sessionId: String) {
        let running = runningBundleIds()
        lock.lock()
        guard let session = sessions[sessionId] else {
            lock.unlock()
            return
        }

        switch session.authState {
        case .ready:
            lock.unlock()
            return
        case .challenged:
            let connection = session.connection
            sessions.removeValue(forKey: sessionId)
            sessionOrder.removeAll { $0 == sessionId }
            lock.unlock()
            session.cancelChallengeTimeout()
            sendAuthFailedAndClose(reason: "bad_hello", on: connection)
            return
        case .awaitingHello, .pairingRequired:
            break
        }

        let prevPending = pendingPairingProfilesLocked()

        guard let payload,
              payload.protocol == 2,
              let clientNonce = payload.clientNonce,
              BridgeAuth.isNonceHex(clientNonce) else {
            let connection = session.connection
            sessions.removeValue(forKey: sessionId)
            sessionOrder.removeAll { $0 == sessionId }
            let pairingChanged = prevPending != pendingPairingProfilesLocked()
            let pairingHandler = pairingChanged ? _onPairingStateChanged : nil
            lock.unlock()
            sendAuthFailedAndClose(reason: "bad_hello", on: connection)
            pairingHandler?()
            return
        }

        if let rawName = payload.profileName {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            session.profileName = trimmed.isEmpty ? "Chrome" : trimmed
        }
        // The extension can't tell Chrome's channels or Arc from Chrome; the running apps can (see browser(reported:)).
        session.browser = NativeBrowserSiteRules.browser(reported: payload.browser, runningBundleIds: running)
        let instanceId = payload.extensionInstanceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        session.instanceId = instanceId?.isEmpty == false ? instanceId : nil
        if let version = payload.extensionVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty {
            session.extensionVersion = version
        }
        let helloId = payload.extensionId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let reportsId = helloId.map(ChromeExtensionID.isValid) ?? false
        session.extensionId = reportsId ? helloId : originLog.unambiguousId(since: session.acceptedAt)
        session.health = ChromeExtensionHealth.evaluate(
            extensionVersion: session.extensionVersion,
            extensionId: session.extensionId,
            reloadable: reportsId,
            bundled: bundledExtension,
            webStoreId: UseMacDefaults.chromeWebStoreExtensionId
        )

        let connection = session.connection
        let hasKey = payload.hasKey ?? false

        if !hasKey {
            session.authState = .pairingRequired
            let pairingChanged = prevPending != pendingPairingProfilesLocked()
            let pairingHandler = pairingChanged ? _onPairingStateChanged : nil
            lock.unlock()

            sendEncodable(PairingRequiredWireMessage(), on: connection)
            pairingHandler?()
            return
        }

        guard let key = activeKey else {
            sessions.removeValue(forKey: sessionId)
            sessionOrder.removeAll { $0 == sessionId }
            let pairingChanged = prevPending != pendingPairingProfilesLocked()
            let pairingHandler = pairingChanged ? _onPairingStateChanged : nil
            lock.unlock()

            connection.cancel()
            pairingHandler?()
            return
        }

        let serverNonce = BridgeAuth.randomNonceHex()
        let serverProof = BridgeAuth.serverProof(key: key, clientNonce: clientNonce, serverNonce: serverNonce)
        let timeoutSeconds = Self.challengeTimeoutSeconds
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.expireChallenge(sessionId: sessionId)
        }
        session.authState = .challenged(
            clientNonce: clientNonce,
            serverNonce: serverNonce,
            timeoutTask: timeoutTask
        )
        let pairingChanged = prevPending != pendingPairingProfilesLocked()
        let pairingHandler = pairingChanged ? _onPairingStateChanged : nil
        lock.unlock()

        sendEncodable(ChallengeWireMessage(serverNonce: serverNonce, serverProof: serverProof), on: connection)
        pairingHandler?()
    }

    func handleAuth(_ payload: AuthPayload?, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId] else {
            lock.unlock()
            return
        }

        guard case .challenged(let clientNonce, let serverNonce, let timeoutTask) = session.authState else {
            lock.unlock()
            return
        }

        let connection = session.connection
        guard let key = activeKey,
              let clientProof = payload?.clientProof else {
            sessions.removeValue(forKey: sessionId)
            sessionOrder.removeAll { $0 == sessionId }
            lock.unlock()
            timeoutTask.cancel()
            sendAuthFailedAndClose(reason: "bad_proof", on: connection)
            return
        }

        let expectedProof = BridgeAuth.clientProof(key: key, clientNonce: clientNonce, serverNonce: serverNonce)
        guard BridgeAuth.constantTimeEquals(clientProof, expectedProof) else {
            sessions.removeValue(forKey: sessionId)
            sessionOrder.removeAll { $0 == sessionId }
            lock.unlock()
            timeoutTask.cancel()
            sendAuthFailedAndClose(reason: "bad_proof", on: connection)
            return
        }

        session.authState = .ready
        let snapshot = readySessionsLocked().map(\.status)
        let profilesHandler = _onProfilesChanged
        let provider = _ownedTabIdsProvider
        let ownershipKey = session.ownershipKey
        var readyMessage = ReadyWireMessage(extensionStatus: session.health.map {
            ReadyExtensionStatus(source: $0.source.rawValue, bundledVersion: $0.bundledVersion, outdated: $0.outdated, reloadable: $0.reloadable, note: $0.note)
        })
        readyMessage.browserName = session.browser.appName
        readyMessage.browserBundleId = session.browser.bundleId
        lock.unlock()

        timeoutTask.cancel()
        if let owned = provider?(ownershipKey), !owned.isEmpty {
            readyMessage.ownedTabIds = owned
        }
        sendEncodable(readyMessage, on: connection)
        profilesHandler?(snapshot)
    }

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
        let ordered = readySessionsLocked()
        guard !ordered.isEmpty else { return nil }

        let trimmed = profileQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let query = trimmed, !query.isEmpty else {
            return ordered.first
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
        buildCommand: (String) -> Command
    ) async -> BridgeResponse {
        let requestId = UUID().uuidString
        let command = buildCommand(requestId)

        guard let payloadData = try? encoder.encode(command) else {
            return BridgeResponse(
                ok: false,
                error: RPCErrorPayload(code: "ENCODING_FAILED", message: "Failed to encode browser command")
            )
        }

        return await withCheckedContinuation { continuation in
            lock.lock()
            let effectiveTimeout = timeoutSeconds ?? _baseCommandTimeoutSeconds
            let target: ExtensionSession?
            if let targetSessionId {
                target = sessions[targetSessionId].flatMap { $0.isReady ? $0 : nil }
            } else {
                target = resolveSessionLocked(profileQuery: profileQuery)
            }
            guard let session = target else {
                let readyCount = readySessionsLocked().count
                let hasPairingRequired = sessions.values.contains { $0.isPairingRequired }
                let port = _listeningPort == 0 ? configuredPort : _listeningPort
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
                if readyCount == 0 {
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
                timeoutTask: timeoutTask
            )
            lock.unlock()

            sendTextData(payloadData, on: connection)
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
        let cancelConnection: NWConnection?
        if entry != nil && sendCancel, let session = sessions[sessionId], session.isReady {
            cancelConnection = session.connection
        } else {
            cancelConnection = nil
        }
        lock.unlock()

        guard let entry else { return }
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
        lock.unlock()

        entry.timeoutTask.cancel()
        entry.continuation.resume(returning: response)
    }

    private func sendAuthFailedAndClose(reason: String, on connection: NWConnection) {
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
