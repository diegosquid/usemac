import AppKit
import Combine
import CoreImage
import Foundation
import ImageIO
import IOSurface
import SwiftUI
import UseMacProtocol
import UseMacEngine
import UseMacIPC

public struct HUDSessionCard: Identifiable {
    public let id: String
    public var isBrowser: Bool
    public var browserProfile: String?
    public var browserTabId: Int?
    public var browserUrl: String?
    public var appDescriptor: AppDescriptor?
    public var title: String
    public var previewImage: CGImage?
    public var sourceBounds: ScreenRect?
    public var aspectRatio: CGFloat
    public var isBusy: Bool
    public var isCompleted: Bool
    public var caption: LiveActivityItem?
    public var cursorPoint: CGPoint?
    public var cursorLabel: String?
    public var lastActivityDate: Date
    public var agentName: String?
    /// The task whose work the card shows, when UseMac could tell.
    public var taskId: String?
    /// When the card's agent last did something there (a step, an observe, a screenshot). Frames don't count.
    public var lastStepDate: Date?
    /// When the card last left the front of the deck.
    public var lastShownDate: Date?
    /// Goes up on each step while the card is behind the front one: its edge flashes in the stack.
    public var backgroundStepCount: Int = 0

    public init(
        id: String,
        isBrowser: Bool,
        browserProfile: String? = nil,
        browserTabId: Int? = nil,
        browserUrl: String? = nil,
        appDescriptor: AppDescriptor? = nil,
        title: String,
        previewImage: CGImage? = nil,
        sourceBounds: ScreenRect? = nil,
        aspectRatio: CGFloat = 268.0 / 172.0,
        isBusy: Bool = false,
        isCompleted: Bool = false,
        caption: LiveActivityItem? = nil,
        cursorPoint: CGPoint? = nil,
        cursorLabel: String? = nil,
        lastActivityDate: Date = Date(),
        agentName: String? = nil
    ) {
        self.id = id
        self.isBrowser = isBrowser
        self.browserProfile = browserProfile
        self.browserTabId = browserTabId
        self.browserUrl = browserUrl
        self.appDescriptor = appDescriptor
        self.title = title
        self.previewImage = previewImage
        self.sourceBounds = sourceBounds
        self.aspectRatio = aspectRatio
        self.isBusy = isBusy
        self.isCompleted = isCompleted
        self.caption = caption
        self.cursorPoint = cursorPoint
        self.cursorLabel = cursorLabel
        self.lastActivityDate = lastActivityDate
        self.agentName = agentName
    }
}

public struct OverlayPulse: Equatable, Identifiable {
    public let id: UUID
    public let x: Double
    public let y: Double
    public let label: String?
    /// False when the target window is not visible at that point (other Space, covered, minimized).
    public let isVisibleOnScreen: Bool

    public init(id: UUID = UUID(), x: Double, y: Double, label: String?, isVisibleOnScreen: Bool = true) {
        self.id = id
        self.x = x
        self.y = y
        self.label = label
        self.isVisibleOnScreen = isVisibleOnScreen
    }
}

/// Window an overlay element belongs to, with the on-screen visibility checked once when the event arrived
/// (the check walks the window list, so it never runs per frame).
public struct OverlayTargetWindow: Equatable {
    public let pid: Int32
    public let windowId: UInt32?
    public let isVisibleOnScreen: Bool
    /// Point the virtual cursor was moved to for this event. The target only applies while the cursor is
    /// still there; other code paths (Chrome extension cursor, activity items) move it without a target.
    public let anchor: CGPoint?

    public init(pid: Int32, windowId: UInt32?, isVisibleOnScreen: Bool, anchor: CGPoint? = nil) {
        self.pid = pid
        self.windowId = windowId
        self.isVisibleOnScreen = isVisibleOnScreen
        self.anchor = anchor
    }
}

@MainActor
public final class AppState: ObservableObject {
    enum DefaultsKeys {
        static let hudCorner = "usemac.hud.corner"
        static let hudCollapsed = "usemac.hud.collapsed"
        static let autoShowHUDOnActivity = "usemac.hud.autoShowOnActivity"
        static let hudStreamMode = "usemac.hud.streamMode"
        static let hudIsLarge = "usemac.hud.isLarge"
        // The safety settings are saved only by `safetySettings` (SafetySettingsStore), always sealed.
        static let onboardingAgentConnected = "usemac.onboarding.agentConnected"
        static let onboardingDismissed = "usemac.onboarding.dismissed"
        static let setupGuideCompleted = "usemac.onboarding.setupGuideCompleted"
        static let setupGuideStep = "usemac.onboarding.setupGuideStep"
    }

    nonisolated static let browserFrameDecodeQueue = DispatchQueue(
        label: "app.usemac.app.browser-frame-decode",
        qos: .userInitiated
    )

    public let engine: UseMacEngineService
    public private(set) var server: UnixSocketServer?
    public let videoSink = LiveVideoSink()
    public let updater = UpdateController()

    @Published public var status: DaemonStatus
    @Published public var pairedApp: AppDescriptor?
    @Published public var runningApps: [AppDescriptor] = []
    @Published public var auditEntries: [AuditEntry] = []
    @Published public var isServerRunning: Bool = false
    @Published public var daemonError: String?
    /// Agents may capture UseMac's own windows (`debug_capture`). Only the user turns it on, in Settings → Developer.
    @Published public private(set) var isDebugCaptureEnabled: Bool
    /// Settings → History → Record typed text, as sealed (AppState+SafetySeal).
    @Published public internal(set) var recordsTypedText: Bool
    /// Set when the safety settings were changed outside UseMac, so it started paused (AppState+SafetySeal.swift).
    @Published public internal(set) var safetySealNotice: SafetySealNotice?
    /// Saves the execution mode, pause, Emergency stop and Debug capture, each time with a new seal.
    let safetySettings: SafetySettingsStore

    // Chrome Extension bridge state
    @Published public var isBrowserStreamActive: Bool = false
    /// True while the native preview of Chrome is withheld because its window is showing one of the user's own
    /// tabs (not a UseMac tab). The HUD shows a neutral placeholder instead of pixels.
    @Published public var chromePreviewHidden: Bool = false
    @Published public var connectedBrowserProfiles: [BrowserProfileStatus] = []
    @Published public var pendingBrowserPairings: [String] = []

    // Global shortcuts state
    @Published public var isOptionSpaceShortcutEnabled: Bool
    @Published public var failedShortcuts: [String] = []

    // Permissions & onboarding state
    @Published public var attemptedAccessibilityGrant: Bool = false
    @Published public var attemptedScreenRecordingGrant: Bool = false
    @Published public var hasEverConnectedAgent: Bool
    @Published public var isOnboardingDismissed: Bool

    // Local Vision Engine state
    @Published public var visionStatus: VisionStatus

    // Live Activity HUD & PiP Stream state
    @Published public var liveActivities: [LiveActivityItem] = []
    @Published public var hudDeck: [HUDSessionCard] = [] {
        didSet {
            // Each card id at most once: the preview draws cards by id, and two cards under one id put a card from
            // the back of the deck on top of the front one. Assigning here doesn't run didSet again.
            if PreviewDeckFocus.hasDuplicateIds(hudDeck.map(\.id)) {
                hudDeck = PreviewDeckFocus.firstOfEachId(hudDeck, id: \.id)
            }
            deckDidChange(from: oldValue)
            refreshActiveAgentNames()
        }
    }
    /// True while the pointer is over the preview: the deck doesn't shuffle under it.
    @Published public var isHUDHovered: Bool = false
    /// True for the short dip the front card makes before it goes to the back of the deck.
    @Published public internal(set) var isDeckFrontDipping: Bool = false
    @Published public var isAgentBusy: Bool = false {
        didSet { if oldValue != isAgentBusy { refreshActiveAgentNames() } }
    }
    @Published public var isActivityIndicatorLit: Bool = false {
        didSet { if oldValue != isActivityIndicatorLit { refreshActiveAgentNames() } }
    }
    @Published public private(set) var activeAgentNames: [String] = []
    @Published public var activeTargetApp: AppDescriptor?
    @Published public var streamStatus: LiveStreamStatus = .idle
    @Published public var hudCorner: HUDCorner
    @Published public var hudStreamMode: HUDStreamMode
    @Published public var isHUDCollapsed: Bool
    @Published public var isHUDLarge: Bool
    @Published public var isHUDVisible: Bool
    @Published public var autoShowHUDOnActivity: Bool
    @Published public var hasCompletedHUDAction: Bool = false
    @Published public var latestCaptionItem: LiveActivityItem? {
        didSet { if oldValue != latestCaptionItem { refreshActiveAgentNames() } }
    }
    public var lastControlTapUptime: TimeInterval = 0

    public var frontAgentName: String? {
        hudDeck.first?.agentName ?? latestCaptionItem?.agentName ?? activeAgentNames.first
    }

    func refreshActiveAgentNames() {
        var candidates = hudDeck.filter { !$0.isCompleted || $0.isBusy }.compactMap(\.agentName)
        if (isAgentBusy || isActivityIndicatorLit), let name = latestCaptionItem?.agentName {
            candidates.append(name)
        }
        candidates.append(contentsOf: engine.activeAgentNames(activeWithin: PreviewCardLifecycle.taskIdleTimeoutSeconds))
        var seen: Set<String> = []
        let names = candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        if names != activeAgentNames {
            activeAgentNames = names
        }
    }

    // Virtual agent cursor & overlay state
    @Published public var highlightedRect: ScreenRect?
    @Published public var highlightLabel: String?
    @Published public var highlightRole: String?
    /// Window of `highlightedRect`; nil when the event carried no pid (drawn everywhere, as before).
    @Published public private(set) var highlightTarget: OverlayTargetWindow?
    @Published public private(set) var restrictedWindowOverlay: RestrictedWindowOverlayState?
    @Published public var pulsePoint: OverlayPulse?
    @Published public var virtualAgentPoint: CGPoint?
    @Published public var virtualAgentLabel: String?
    @Published public var virtualClickPulseId: UUID?
    @Published private var virtualAgentEventTarget: OverlayTargetWindow?

    /// Window the virtual cursor's current point belongs to, when an overlay event placed it there.
    public var virtualAgentTarget: OverlayTargetWindow? {
        guard let target = virtualAgentEventTarget, let point = virtualAgentPoint, target.anchor == point else {
            return nil
        }
        return target
    }

    // Window / coordination callbacks
    public var onOpenControlCenter: (() -> Void)?
    public var onOpenControlCenterSection: ((ControlCenterSection) -> Void)?
    public var onShowPermissionHelper: ((PermissionKind) -> Void)?
    public var onShowHUD: (() -> Void)?
    public var onHideHUD: (() -> Void)?
    public var onSnapHUDCorner: ((HUDCorner) -> Void)?
    public var onSetOptionSpaceShortcutEnabled: ((Bool) -> Void)?

    private var highlightClearTask: Task<Void, Never>?
    private var restrictedOverlayClearTask: Task<Void, Never>?
    private var pulseClearTask: Task<Void, Never>?
    var captionClearTask: Task<Void, Never>?
    var virtualAgentFadeTask: Task<Void, Never>?
    var virtualAgentMoveTask: Task<Void, Never>?
    var activityIndicatorHoldTask: Task<Void, Never>?
    var hudAutoHideTask: Task<Void, Never>?
    /// Removes finished cards after the completion check. Separate from hudAutoHideTask so another agent's activity,
    /// which cancels auto-hide, never keeps a finished card in the deck.
    var completionCleanupTask: Task<Void, Never>?
    var taskIdleSettleTask: Task<Void, Never>?
    var refreshDebounceTask: Task<Void, Never>?
    static let refreshDebounceNanoseconds: UInt64 = 250_000_000
    /// Ghost-card cleanup and background card stills (AppState+DeckHygiene.swift).
    var deckHygiene = DeckHygieneState()
    var deckShuffle = DeckShuffleState()
    var isHUDManuallyPinned: Bool = false
    var isHUDShowingStoppedPill: Bool = false
    private var wasHUDCollapsedBeforeKillSwitch: Bool = false
    var showingFrozenBrowserFrame: Bool = false
    var dismissedDuringActiveRun: Bool = false
    var lastUserDismissDate: Date?
    var isStreamActive: Bool = false
    lazy var nativeThumbnailContext = CIContext()
    var lastNativeThumbnail: (cardId: String, time: TimeInterval)?
    var policyBeforePause: GovernancePolicy?

    public init(socketPath: String = UseMacDefaults.defaultSocketPath) {
        let engineService = UseMacEngineService(socketPath: socketPath, auditStore: AuditLogStore())
        let defaults = UserDefaults.standard

        // Nothing saved, or an unknown mode, starts in Autonomous with the Emergency stop off (StartupSafetyStateTests).
        // Values changed outside UseMac start Paused with Debug capture off (SafetySealTests).
        let safetySettings = SafetySettingsStore(defaults: defaults, secretStore: SafetySealKeychain())
        let safetyLaunch = safetySettings.load()
        let startupSafety = safetyLaunch.state
        startupSafety.apply(to: engineService)
        Self.applySealedSettings(safetyLaunch, store: safetySettings)
        engineService.recordSafetySealCheck(safetyLaunch)

        let savedCorner = defaults.string(forKey: DefaultsKeys.hudCorner)
            .flatMap(HUDCorner.init(rawValue:)) ?? .bottomTrailing
        let savedStreamMode = defaults.string(forKey: DefaultsKeys.hudStreamMode)
            .flatMap(HUDStreamMode.init(rawValue:)) ?? .autoWindow
        let savedLarge = defaults.object(forKey: DefaultsKeys.hudIsLarge) as? Bool ?? false
        let savedAutoShow = defaults.object(forKey: DefaultsKeys.autoShowHUDOnActivity) as? Bool ?? true
        let savedOptionSpace = defaults.object(forKey: HotKeyManager.optionSpaceDefaultsKey) as? Bool ?? true
        let savedAgentConnected = defaults.bool(forKey: DefaultsKeys.onboardingAgentConnected)
        let savedOnboardingDismissed = defaults.bool(forKey: DefaultsKeys.onboardingDismissed)

        self.engine = engineService
        self.policyBeforePause = startupSafety.policyBeforePause
        self.isDebugCaptureEnabled = startupSafety.debugCaptureEnabled
        self.recordsTypedText = safetyLaunch.recordsTypedText
        self.safetySettings = safetySettings
        self.safetySealNotice = SafetySealNotice(safetyLaunch.check)
        self.status = engineService.currentStatus()
        self.pairedApp = engineService.getPairedApp()
        self.runningApps = engineService.listRunningApps()
        self.auditEntries = engineService.recentAuditEntries(limit: 50)
        self.connectedBrowserProfiles = engineService.chromeBridge.connectedProfiles()
        self.pendingBrowserPairings = engineService.pendingBrowserPairings()
        self.isOptionSpaceShortcutEnabled = savedOptionSpace
        self.hasEverConnectedAgent = savedAgentConnected
        self.isOnboardingDismissed = savedOnboardingDismissed
        self.visionStatus = engineService.localVision.currentStatus()
        self.hudCorner = savedCorner
        self.hudStreamMode = savedStreamMode
        self.isHUDCollapsed = false
        self.isHUDLarge = savedLarge
        self.isHUDVisible = false
        self.autoShowHUDOnActivity = savedAutoShow

        self.server = UnixSocketServer(
            socketPath: socketPath,
            service: engineService,
            onClientCountChange: { [weak self] count in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.engine.updateActiveClientCount(count)
                    self.scheduleRefreshState()
                }
            }
        )

        hookEngineCallbacks()
    }

    public var resolvedCliPath: String {
        let executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let helper = executableURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Helpers/usemac")
        if FileManager.default.isExecutableFile(atPath: helper.path) {
            return helper.path
        }
        // A SwiftPM build folder (.build/<config>/) holds the CLI product next to the app as usemac-cli.
        let sibling = executableURL.deletingLastPathComponent().appendingPathComponent("usemac-cli")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling.path
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/local/bin/usemac") {
            return "/usr/local/bin/usemac"
        }
        if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/usemac") {
            return "/opt/homebrew/bin/usemac"
        }
        return "usemac"
    }

    public var resolvedAgentDocsDir: String {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("agent"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let bundleResources = executableURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/agent")
        if FileManager.default.fileExists(atPath: bundleResources.path) {
            return bundleResources.path
        }
        let repoAgents = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".agents")
        return repoAgents.path
    }

    public var resolvedChromeExtensionDir: String {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("chrome-extension"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let bundleResources = executableURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/chrome-extension")
        if FileManager.default.fileExists(atPath: bundleResources.path) {
            return bundleResources.path
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Extension")
            .path
    }

    public func revealAgentDocsInFinder() {
        let dirURL = URL(fileURLWithPath: resolvedAgentDocsDir, isDirectory: true)
        let skillURL = dirURL.appendingPathComponent("skills/usemac/SKILL.md")
        if FileManager.default.fileExists(atPath: skillURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([skillURL])
        } else {
            NSWorkspace.shared.open(dirURL)
        }
    }

    /// Copies the bundled extension folder path, to paste into Chrome's Load unpacked dialog with ⌘⇧G.
    @discardableResult
    public func copyChromeExtensionPath() -> Bool {
        let path = resolvedChromeExtensionDir
        guard FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent("manifest.json")) else {
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(path, forType: .string)
        return true
    }

    /// The browser the setup buttons open: Google Chrome when it is installed, else the first other Chromium
    /// browser UseMac knows that is installed (Brave, Edge, Arc, …).
    public var setupBrowser: NativeBrowserSiteRules.ChromiumBrowser {
        let workspace = NSWorkspace.shared
        if workspace.urlForApplication(withBundleIdentifier: TargetRules.chromeBundleId) != nil {
            return NativeBrowserSiteRules.googleChrome
        }
        return NativeBrowserSiteRules.knownBrowsers.first {
            workspace.urlForApplication(withBundleIdentifier: $0.bundleId) != nil
        } ?? NativeBrowserSiteRules.googleChrome
    }

    public func openChromeExtensionsPage() {
        let browser = setupBrowser
        openBrowserPage(browser.extensionsPage, in: browser)
    }

    /// Opens the extensions page of the browser `profile` runs in (Settings > Chrome Extension).
    public func openExtensionsPage(for profile: BrowserProfileStatus) {
        let browser = NativeBrowserSiteRules.browser(bundleId: profile.browserBundleId) ?? NativeBrowserSiteRules.googleChrome
        openBrowserPage(browser.extensionsPage, in: browser)
    }

    private func openBrowserPage(_ url: String, in browser: NativeBrowserSiteRules.ChromiumBrowser) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // Google Chrome keeps the arguments UseMac always used; other browsers are picked by bundle ID.
        process.arguments = browser == NativeBrowserSiteRules.googleChrome
            ? ["-a", "Google Chrome", url]
            : ["-b", browser.bundleId, url]
        try? process.run()
    }

    public var chromeWebStoreExtensionId: String? {
        UseMacDefaults.chromeWebStoreExtensionId
    }

    /// Opens the extension's Chrome Web Store page in Chrome (or `setupBrowser`), where the user clicks Add to Chrome.
    /// Returns false while no valid store ID is set (beta builds load the extension unpacked).
    @discardableResult
    public func installPublishedChromeExtension() -> Bool {
        guard let storeURL = UseMacDefaults.chromeWebStoreListingURL else {
            return false
        }
        openBrowserPage(storeURL.absoluteString, in: setupBrowser)
        return true
    }

    public func copyBridgePairingKey() -> Bool {
        guard let key = engine.bridgePairingKeyText(), !key.isEmpty else {
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(key, forType: .string)
        return true
    }

    public func confirmAndResetBridgePairingKey() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Reset the pairing key?")
        alert.informativeText = String(localized: "Every Chrome profile will disconnect until you paste the new key into its extension popup.")
        alert.addButton(withTitle: String(localized: "Reset key"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            _ = engine.resetBridgePairingKey()
            refreshState()
        }
    }

    public func updateShortcutState(optionSpaceEnabled: Bool, failedShortcuts: [String]) {
        self.isOptionSpaceShortcutEnabled = optionSpaceEnabled
        self.failedShortcuts = failedShortcuts
    }

    public func setOptionSpaceShortcutEnabled(_ enabled: Bool) {
        isOptionSpaceShortcutEnabled = enabled
        if let handler = onSetOptionSpaceShortcutEnabled {
            handler(enabled)
        } else {
            UserDefaults.standard.set(enabled, forKey: HotKeyManager.optionSpaceDefaultsKey)
        }
    }

    public var shouldShowOnboarding: Bool {
        if isOnboardingDismissed { return false }
        let perms = status.permissions
        return !(perms.accessibilityGranted && perms.screenRecordingGranted && hasEverConnectedAgent)
    }

    public func dismissOnboarding() {
        isOnboardingDismissed = true
        UserDefaults.standard.set(true, forKey: DefaultsKeys.onboardingDismissed)
    }

    public func relaunchApp() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        let appURL = Bundle.main.bundleURL
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
            guard error == nil else { return }
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }

    public func setPolicy(_ policy: GovernancePolicy) {
        let previous = engine.getGovernancePolicy()
        persistSafetyPolicy(policy, previous: previous)
        engine.setGovernancePolicy(policy)
        if policy != .paused {
            // The user resumed: the notice about the pause after a seal check has done its job.
            safetySealNotice = nil
        }
        if policy == .paused {
            clearRestrictedWindowOverlay()
            isAgentBusy = false
            clearActivityIndicator()
            scheduleCaptionClearIfIdle()
            if !isHUDManuallyPinned && isHUDVisible && !engine.isKillSwitchTripped() {
                hideHUD(userInitiated: false)
            }
        }
        refreshState()
    }

    /// Turns on Debug capture. Only the user's physical click on Turn On in Settings gets here: a `PhysicalClick`
    /// comes only from `ApprovalInputCheck.verifyClick` (DebugCaptureSettingsView.swift).
    public func turnOnDebugCapture(confirmedBy click: ApprovalInputCheck.PhysicalClick) {
        setDebugCapture(true)
    }

    public func turnOffDebugCapture() {
        setDebugCapture(false)
    }

    private func setDebugCapture(_ enabled: Bool) {
        safetySettings.saveDebugCapture(enabled)
        engine.setDebugCaptureEnabled(enabled)
        isDebugCaptureEnabled = enabled
    }

    public func setKillSwitch(_ tripped: Bool) {
        safetySettings.saveKillSwitch(tripped)
        engine.tripKillSwitch(tripped)
        if tripped {
            hudAutoHideTask?.cancel()
            hudAutoHideTask = nil
            taskIdleSettleTask?.cancel()
            taskIdleSettleTask = nil
            isAgentBusy = false
            isBrowserStreamActive = false
            showingFrozenBrowserFrame = false
            hasCompletedHUDAction = false
            clearActivityIndicator()
            scheduleCaptionClearIfIdle()
            clearOverlay()
            if !isHUDShowingStoppedPill {
                wasHUDCollapsedBeforeKillSwitch = isHUDCollapsed
            }
            hudDeck.removeAll()
            isHUDShowingStoppedPill = true
            isHUDCollapsed = true
            isHUDVisible = true
            refreshState()
            onShowHUD?()
            syncLiveStream()
        } else {
            refreshState()
            if isHUDShowingStoppedPill {
                isHUDShowingStoppedPill = false
                if isHUDManuallyPinned {
                    isHUDCollapsed = wasHUDCollapsedBeforeKillSwitch
                    syncLiveStream()
                } else {
                    hideHUD(userInitiated: false)
                }
            }
        }
    }

    public var isAutomationPaused: Bool {
        status.killSwitchTripped || status.policy == .paused
    }

    public func toggleKillSwitch() {
        if isAutomationPaused {
            if engine.isKillSwitchTripped() {
                setKillSwitch(false)
            }
            let current = engine.getGovernancePolicy()
            if current == .paused {
                let restored = GovernanceResume.policyAfterResume(
                    current: current,
                    beforePause: policyBeforePause
                )
                setPolicy(restored)
            }
        } else {
            setKillSwitch(true)
        }
    }

    public func pairApp(_ query: String?) {
        pairedApp = engine.setPairedApp(query)
        refreshState()
        syncLiveStream()
    }

    @discardableResult
    public func captureFrontmostExternalApp() -> AppDescriptor? {
        let app = engine.captureFrontmostExternalApp()
        refreshState()
        return app
    }

    struct ChromeWindowCheck {
        let key: String
        let allowed: Bool
        let checkedAt: Date
    }

    var chromeWindowCheck: ChromeWindowCheck?
    var chromeWindowCheckTask: Task<Void, Never>?

    // MARK: - Overlay Events

    func updateRestrictedWindowOverlay(
        for item: LiveActivityItem,
        app: AppDescriptor?,
        isChromeBridgeActivity: Bool,
        canAct: Bool
    ) {
        let isChromium = app.map(Self.isChromium)
            ?? NativeBrowserSiteRules.isChromiumApp(bundleId: item.bundleId, name: item.appName)
        switch RestrictedWindowIndicator.decide(
            for: item,
            isChromeBridgeActivity: isChromeBridgeActivity,
            isChromiumApp: isChromium,
            canAct: canAct,
            currentTaskId: restrictedWindowOverlay?.taskId
        ) {
        case .clear:
            clearRestrictedWindowOverlay()
        case .show(let step):
            guard let bounds = item.windowBounds, let pid = app?.pid ?? item.appPid, pid > 0 else { return }
            let windowId = item.windowId ?? app?.windowId ?? WindowResolver.withTaskPinScope(item.taskId) {
                WindowResolver.targetWindowID(pid: pid)
            }
            let frame = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
            guard Self.canDrawRestrictedWindowOverlay(frame: frame, pid: pid, windowId: windowId) else {
                clearRestrictedWindowOverlay()
                return
            }
            restrictedWindowOverlay = RestrictedWindowOverlayState(
                pid: pid, windowId: windowId, frame: bounds, step: step, taskId: item.taskId, isVisibleOnScreen: true
            )
            monitorRestrictedWindowOverlay(frame: frame, pid: pid, windowId: windowId)
        case .ignore:
            break
        }
    }

    private static func canDrawRestrictedWindowOverlay(frame: CGRect, pid: Int32, windowId: CGWindowID?) -> Bool {
        guard WindowResolver.isRectVisible(frame, pid: pid, windowId: windowId) else { return false }
        // A single visible probe is not enough for a panel above other apps. Recheck the frame and
        // reject overlapping windows in front of it, ignoring our own overlay and HUD panels.
        let level = NSWindow.Level.statusBar.rawValue
        let windows = WindowResolver.onScreenWindows(upToLayer: level)
        guard let targetIndex = windows.firstIndex(where: {
            $0.pid == pid && $0.layer == 0 && $0.frame.integral == frame.integral
                && (windowId == nil || $0.windowId == windowId)
        }) else { return false }
        let overlayPID = ProcessInfo.processInfo.processIdentifier
        return !windows[..<targetIndex].contains { window in
            !(window.pid == overlayPID && window.layer > 0) && !window.frame.intersection(frame).isEmpty
        }
    }

    private func monitorRestrictedWindowOverlay(frame: CGRect, pid: Int32, windowId: CGWindowID?) {
        restrictedOverlayClearTask?.cancel()
        restrictedOverlayClearTask = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            let expiresAt = clock.now + .seconds(RestrictedWindowIndicator.lingerSeconds)
            // The browser can move, minimize, or become covered between live activity events.
            while !Task.isCancelled {
                try? await clock.sleep(until: min(expiresAt, clock.now + .milliseconds(100)))
                guard !Task.isCancelled, let self else { return }
                if clock.now >= expiresAt || !Self.canDrawRestrictedWindowOverlay(frame: frame, pid: pid, windowId: windowId) {
                    self.clearRestrictedWindowOverlay()
                    return
                }
            }
        }
    }

    func clearRestrictedWindowOverlay() {
        restrictedOverlayClearTask?.cancel()
        restrictedOverlayClearTask = nil
        if restrictedWindowOverlay != nil {
            restrictedWindowOverlay = nil
        }
    }

    public func handleOverlayEvent(_ event: OverlayVisualEvent) {
        switch event {
        case .highlightElement(let rect, let label, let role, let durationMs, let pid, let windowId):
            highlightClearTask?.cancel()
            let cursorPoint = CGPoint(x: rect.centerX, y: rect.centerY)
            let target = pid.map { pid in
                OverlayTargetWindow(
                    pid: pid,
                    windowId: windowId,
                    isVisibleOnScreen: WindowResolver.isRectVisible(
                        CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
                        pid: pid,
                        windowId: windowId.map { CGWindowID($0) }
                    ),
                    anchor: cursorPoint
                )
            }
            highlightTarget = target
            highlightedRect = rect
            highlightLabel = label
            highlightRole = role
            virtualAgentMoveTask?.cancel()
            virtualAgentEventTarget = target
            virtualAgentPoint = cursorPoint
            virtualAgentLabel = friendlyCursorLabel(from: label) ?? String(localized: "Inspecting")
            scheduleVirtualAgentFade()

            let clampedMs = max(200, durationMs)
            highlightClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(clampedMs) * 1_000_000)
                guard !Task.isCancelled else { return }
                self?.highlightedRect = nil
                self?.highlightLabel = nil
                self?.highlightRole = nil
                self?.highlightTarget = nil
            }

        case .pulsePoint(let x, let y, let label, let pid, let windowId):
            pulseClearTask?.cancel()
            let point = CGPoint(x: x, y: y)
            let target = pid.map { pid in
                OverlayTargetWindow(
                    pid: pid,
                    windowId: windowId,
                    isVisibleOnScreen: WindowResolver.isPointVisible(
                        point,
                        pid: pid,
                        windowId: windowId.map { CGWindowID($0) }
                    ),
                    anchor: point
                )
            }
            let pulse = OverlayPulse(x: x, y: y, label: label, isVisibleOnScreen: target?.isVisibleOnScreen ?? true)
            pulsePoint = pulse
            virtualAgentMoveTask?.cancel()
            virtualAgentEventTarget = target
            virtualAgentPoint = point
            virtualAgentLabel = friendlyCursorLabel(from: label)
            virtualClickPulseId = UUID()
            scheduleVirtualAgentFade()

            pulseClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 950_000_000)
                guard !Task.isCancelled else { return }
                if self?.pulsePoint?.id == pulse.id {
                    self?.pulsePoint = nil
                }
            }

        case .agentBanner:
            break

        case .clear:
            clearOverlay()
        }
    }

    public func clearOverlay() {
        clearRestrictedWindowOverlay()
        highlightClearTask?.cancel()
        pulseClearTask?.cancel()
        virtualAgentFadeTask?.cancel()
        virtualAgentMoveTask?.cancel()
        highlightedRect = nil
        highlightLabel = nil
        highlightRole = nil
        highlightTarget = nil
        pulsePoint = nil
        virtualAgentPoint = nil
        virtualAgentLabel = nil
        virtualAgentEventTarget = nil
        virtualClickPulseId = nil
    }
}
