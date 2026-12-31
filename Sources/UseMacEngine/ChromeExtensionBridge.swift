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
        /// Raw decoded JPEG bytes when the response included a screenshot, avoiding redundant base64 re-decoding.
        public var screenshotData: Data? = nil
        /// Non-nil when an extension with `site_rules` deferred inline `open` mutations after a redirect hit a governed rule (`denied`, `readOnly`, `ask`).
        public var deferredMutationsForRule: String? = nil
        /// Optional raw pre-filtered CDP Accessibility nodes returned by the extension.
        public var axNodes: [BrowserAXWireNode]? = nil
        /// Native Swift compacted AX outline/diff produced from `axNodes` by `BrowserAXCompactor`.
        public var axCompacted: BrowserCompactedAXResult? = nil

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
            createdTab: Bool? = nil,
            screenshotData: Data? = nil,
            deferredMutationsForRule: String? = nil,
            axNodes: [BrowserAXWireNode]? = nil,
            axCompacted: BrowserCompactedAXResult? = nil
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
            self.screenshotData = screenshotData
            self.deferredMutationsForRule = deferredMutationsForRule
            self.axNodes = axNodes
            self.axCompacted = axCompacted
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
        var extensionInstanceId: String? = nil
        /// The browser of the profile that sent it, so a frame cached before the user denied that browser is dropped.
        public var browser: NativeBrowserSiteRules.ChromiumBrowser = NativeBrowserSiteRules.googleChrome
    }

    static let maxUnreadySessions = 8
    private static let challengeTimeoutSeconds: UInt64 = 10
    static let maxActTimeoutSeconds: TimeInterval = 120.0
    static let notPairedMessage = "A Chrome profile is connected but not paired. Open the UseMac extension popup and paste the pairing key from UseMac → Settings → General → Chrome Extension."

    let configuredPort: UInt16
    private let pairingStore: BridgePairingStore
    let queue = DispatchQueue(label: "app.usemac.chrome-bridge", qos: .userInitiated)
    /// Dedicated background queue for live-preview JPEG base64 decoding + URL checks (never blocks RPCs on `queue`).
    let previewQueue = DispatchQueue(label: "app.usemac.chrome-bridge.preview", qos: .userInitiated)
    /// Concurrent I/O queue for atomic screenshot disk writes off `queue`.
    let ioQueue = DispatchQueue(label: "app.usemac.chrome-bridge.io", qos: .userInitiated, attributes: .concurrent)
    let lock = NSLock()
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    /// Native Swift CDP Accessibility compactor and incremental differ (per-bridge isolated state).
    public let axCompactor = BrowserAXCompactor()

    struct PendingPreviewFrame: Sendable {
        let payload: FramePayload
        let sessionId: String
        let epoch: UInt64
    }

    /// One listener per port: the extension's port first, then the legacy ports older extensions dial.
    /// Their fields are guarded by `lock`.
    let listenerSlots: [ListenerSlot]
    /// `start()` was called and `stop()` was not: a listener that fails is retried until one binds.
    var wantsListening = false
    var _listenerRetryInterval: TimeInterval = ChromeExtensionBridge.defaultListenerRetryInterval
    var _onListenerStateChanged: (@Sendable () -> Void)?
    var _portHolderLookup: @Sendable (UInt16) -> String? = { PortHolderLookup.describe(port: $0) }
    private var activeKey: BridgeKey?
    private var targetRulesObserver: NSObjectProtocol?
    var sessions: [String: ExtensionSession] = [:]
    var sessionOrder: [String] = []
    var pendingRequests: [String: PendingRequest] = [:]
    var cachedFramesByTab: [String: CachedBrowserFrame] = [:]
    /// Per-`(sessionId, tabId)` latest-frame coalescing state for `previewQueue` (guarded by `lock`).
    var activePreviewFrameKeys: Set<String> = []
    var pendingPreviewFramesByKey: [String: PendingPreviewFrame] = [:]
    /// Live `sessionId -> [tabId: CachedTabURL]` cache populated by `tabs_snapshot`, `tab_url`, and `tabs`/`open` responses.
    var tabUrlsBySession: [String: [Int: CachedTabURL]] = [:]
    /// Session IDs whose active connection has pushed `tabs_snapshot` or at least one `tab_url` event.
    var tabUrlPushSessions: Set<String> = []
    /// Last active/used tab ID per session (populated by `tabs_snapshot`, `tab_url`, and command responses) so untargeted (`tabId == nil`) preflights avoid extra `tabs` round-trips.
    var lastActiveTabIdBySession: [String: Int] = [:]
    var recordings: [String: Recording] = [:]
    var _onRecordedEvent: (@Sendable (ChromeRecordedEvent) -> Void)?
    var _onRecordingRevoked: (@Sendable (String, UInt64, Int, String) -> Void)?
    var _isTargetReserved: (@Sendable (String?, Int) -> Bool)?
    var _onUserCancelledDebugger: (@Sendable (String, Int) -> Void)?
    // Installed once by the engine before the bridge starts accepting connections.
    var onHandoffTargetLost: (@Sendable (String, Int) -> Void)?
    var reservationConflict: (@Sendable (String, Int?, String?) -> Bool)?
    var _onHandoffDecisionFromTab: (@Sendable (_ instanceId: String, _ tabId: Int, _ decision: String) -> Void)?
    private let originLog = ExtensionOriginLog()
    /// The extension copy inside UseMac.app: its version and the ID Chrome gives that folder when loaded unpacked.
    public let bundledExtension: BundledChromeExtension?

    var _listeningPort: UInt16 = 0
    var _baseCommandTimeoutSeconds: TimeInterval = 15.0
    var _onBrowserPreviewChanged: (@Sendable () -> Void)?
    var _onBrowserPreviewFrame: (@Sendable (BrowserPreviewOperation, CachedBrowserFrame) -> Void)?
    var _onBrowserPreviewCursor: (@Sendable (BrowserPreviewOperation, BrowserCursorEvent) -> Void)?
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

    /// `legacyPorts`: extra ports to listen on for extensions that dial an older port (the app passes 49222).
    /// They are ignored when `port` is 0 (any free port, in tests).
    public init(
        port: UInt16 = UseMacDefaults.defaultExtensionPort,
        legacyPorts: [UInt16] = [],
        pairingStore: BridgePairingStore = BridgePairingStore(),
        bundledExtension: BundledChromeExtension? = BundledChromeExtension.locate()
    ) {
        self.configuredPort = port
        var seen: Set<UInt16> = [port]
        let legacy = port == 0 ? [] : legacyPorts.filter { $0 != 0 && seen.insert($0).inserted }
        self.listenerSlots = [ListenerSlot(port: port, isLegacy: false)]
            + legacy.map { ListenerSlot(port: $0, isLegacy: true) }
        self.pairingStore = pairingStore
        self.bundledExtension = bundledExtension
        self.targetRulesObserver = NotificationCenter.default.addObserver(
            forName: TargetRulesStore.didChangeNotification,
            object: TargetRulesStore.shared,
            queue: nil
        ) { [weak self] _ in
            self?.pushSiteRulesToAllSessions()
        }
    }

    deinit {
        if let observer = targetRulesObserver {
            NotificationCenter.default.removeObserver(observer)
        }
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
        let previewHandler = activeSessions.contains { !$0.previewActivities.isEmpty } ? _onBrowserPreviewChanged : nil
        let streamingSessions = activeSessions.filter { $0.isReady && $0.streamingTabId != nil }
        sessions.removeAll()
        sessionOrder.removeAll()
        tabUrlsBySession.removeAll()
        tabUrlPushSessions.removeAll()
        lastActiveTabIdBySession.removeAll()
        cachedFramesByTab.removeAll()
        pendingPreviewFramesByKey.removeAll()

        let pending = pendingRequests
        pendingRequests.removeAll()
        let profilesHandler = _onProfilesChanged
        let pairingHandler = _onPairingStateChanged
        let stoppedHandler = _onBrowserStreamStopped
        let targetLost = onHandoffTargetLost
        lock.unlock()

        axCompactor.resetAll()

        previewHandler?()
        for session in activeSessions {
            session.cancelChallengeTimeout()
            session.connection.cancel()
            for tabId in session.privateTabs { targetLost?(session.targetInstanceId, tabId) }
            revokeRecording(sessionId: session.id, tabId: nil, reason: "disconnected")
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

    /// Starts listening on 127.0.0.1:`configuredPort` and on each legacy port. When a port cannot be bound (another
    /// process holds it, see docs/BRIDGE-PROTOCOL.md), the failure shows in `listenerStatus()` and the bridge retries
    /// that port every `listenerRetryInterval` until `stop()`.
    public func start() {
        lock.lock()
        wantsListening = true
        lock.unlock()
        for slot in listenerSlots {
            startListener(slot)
        }
    }

    func startListener(_ slot: ListenerSlot) {
        lock.lock()
        slot.retry?.cancel()
        slot.retry = nil
        if slot.listener != nil || !wantsListening {
            lock.unlock()
            return
        }
        lock.unlock()

        let loadedKey: BridgeKey
        let newListener: NWListener
        do {
            loadedKey = try pairingStore.loadOrCreateKey()
            newListener = try NWListener(using: makeListenerParameters(port: slot.port))
        } catch {
            listenerDidFail(slot, listener: nil, error: error)
            return
        }

        lock.lock()
        if slot.listener != nil || !wantsListening {
            lock.unlock()
            newListener.cancel()
            return
        }
        self.activeKey = loadedKey
        slot.listener = newListener
        slot.ready = false
        if !slot.isLegacy {
            self._listeningPort = configuredPort
        }
        lock.unlock()

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener else { return }
            switch state {
            case .ready:
                let assigned = newListener.port?.rawValue ?? slot.port
                self.lock.lock()
                guard slot.listener === newListener else {
                    self.lock.unlock()
                    return
                }
                if !slot.isLegacy {
                    self._listeningPort = assigned
                }
                slot.ready = true
                let recovered = slot.failure
                slot.failure = nil
                let handler = self._onListenerStateChanged
                self.lock.unlock()
                if let recovered {
                    Self.log.notice("Chrome bridge listening on 127.0.0.1:\(assigned, privacy: .public) after \(recovered.attempts, privacy: .public) failed attempt(s)")
                }
                handler?()
            case .failed(let error), .waiting(let error):
                // A listener that cannot bind does not recover by itself: drop it and bind a new one later.
                newListener.cancel()
                self.listenerDidFail(slot, listener: newListener, error: error)
            case .cancelled:
                self.lock.lock()
                if slot.listener === newListener {
                    slot.listener = nil
                    slot.ready = false
                    if !slot.isLegacy {
                        self._listeningPort = 0
                    }
                }
                self.lock.unlock()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self, weak newListener] connection in
            self?.acceptConnection(connection, bridgePort: newListener?.port?.rawValue ?? slot.port)
        }

        newListener.start(queue: queue)
    }

    private func makeListenerParameters(port: UInt16) -> NWParameters {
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

        let nwPort: NWEndpoint.Port = port == 0
            ? .any
            : (NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: nwPort
        )
        return parameters
    }

    public func stop() {
        lock.lock()
        var activeListeners: [NWListener] = []
        var hadListenerFailure = false
        for slot in listenerSlots {
            if let active = slot.listener {
                activeListeners.append(active)
            }
            slot.listener = nil
            slot.ready = false
            slot.retry?.cancel()
            slot.retry = nil
            hadListenerFailure = hadListenerFailure || slot.failure != nil
            slot.failure = nil
        }
        _listeningPort = 0
        wantsListening = false
        let listenerStateHandler = hadListenerFailure ? _onListenerStateChanged : nil

        let hadPendingPairing = !pendingPairingProfilesLocked().isEmpty
        let activeSessions = Array(sessions.values)
        let previewHandler = activeSessions.contains { !$0.previewActivities.isEmpty } ? _onBrowserPreviewChanged : nil
        sessions.removeAll()
        sessionOrder.removeAll()
        tabUrlsBySession.removeAll()
        tabUrlPushSessions.removeAll()
        lastActiveTabIdBySession.removeAll()
        cachedFramesByTab.removeAll()
        pendingPreviewFramesByKey.removeAll()

        let pending = pendingRequests
        pendingRequests.removeAll()
        let profilesHandler = _onProfilesChanged
        let pairingHandler = _onPairingStateChanged
        let targetLost = onHandoffTargetLost
        lock.unlock()

        axCompactor.resetAll()

        previewHandler?()
        activeListeners.forEach { $0.cancel() }
        listenerStateHandler?()
        for session in activeSessions {
            session.cancelChallengeTimeout()
            session.connection.cancel()
            for tabId in session.privateTabs { targetLost?(session.targetInstanceId, tabId) }
            revokeRecording(sessionId: session.id, tabId: nil, reason: "disconnected")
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
        session.capabilities = Set(payload.capabilities ?? [])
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

        // Fetch ownedTabIds BEFORE publishing `.ready` or sending `readyMessage`, so no concurrent
        // `TargetRules` update can race `site_rules` ahead of `ready` (or pin stale rules forever).
        let provider = _ownedTabIdsProvider
        let ownershipKey = session.ownershipKey
        lock.unlock()

        timeoutTask.cancel()
        let owned = provider?(ownershipKey)

        lock.lock()
        guard let currentSession = sessions[sessionId],
              currentSession === session,
              case .challenged = currentSession.authState else {
            lock.unlock()
            return
        }

        currentSession.authState = .ready
        let currentRules = TargetRulesStore.shared.rules
        currentSession.syncedSiteRules = currentRules
        var readyMessage = ReadyWireMessage(extensionStatus: currentSession.health.map {
            ReadyExtensionStatus(source: $0.source.rawValue, bundledVersion: $0.bundledVersion, outdated: $0.outdated, reloadable: $0.reloadable, note: $0.note)
        })
        readyMessage.browserName = currentSession.browser.appName
        readyMessage.browserBundleId = currentSession.browser.bundleId
        readyMessage.siteRules = WireSiteRules(rules: currentRules)
        if let owned, !owned.isEmpty {
            readyMessage.ownedTabIds = owned
        }
        // Enqueue `ready` on `NWConnection` while still holding `lock`, strictly before any concurrent
        // `pushSiteRulesToAllSessions` / `ensureSiteRulesSynced` / `sendCommand` can see `.ready`.
        sendEncodable(readyMessage, on: connection)
        let snapshot = readySessionsLocked().map(\.status)
        let profilesHandler = _onProfilesChanged
        lock.unlock()

        profilesHandler?(snapshot)
    }
}
