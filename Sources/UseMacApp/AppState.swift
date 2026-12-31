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
    var browserOperation: BrowserPreviewOperation?
    /// When the card first reached the deck, and when its browser operation was seen to end (nil while it runs).
    /// A card whose operation ended stays a moment so quick actions do not flash (PreviewCardLifecycle).
    var firstShownAt = Date()
    var browserOperationEndedAt: Date?
    var isBrowserInputBlocked = false
    public var browserUrl: String?
    public var appDescriptor: AppDescriptor?
    public var title: String
    public var previewImage: CGImage? {
        didSet { stablePreviewAspect = Self.stabilizedAspect(stablePreviewAspect, for: previewImage) }
    }
    /// The picture's aspect ratio, kept steady while frames of one viewport arrive at different resolutions
    /// (BrowserPreviewAspect). Nil while the card has no picture.
    private(set) var stablePreviewAspect: CGFloat?
    public var sourceBounds: ScreenRect?
    public var isBusy: Bool
    public var isCompleted: Bool
    public var caption: LiveActivityItem?
    public var cursorPoint: CGPoint?
    public var lastActivityDate: Date
    public var agentName: String?
    /// The task whose work the card shows, when UseMac could tell.
    public var taskId: String?
    public var isWaitingForHuman = false
    public var handoffId: String?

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
        isBusy: Bool = false,
        isCompleted: Bool = false,
        caption: LiveActivityItem? = nil,
        cursorPoint: CGPoint? = nil,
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
        self.stablePreviewAspect = Self.stabilizedAspect(nil, for: previewImage)
        self.sourceBounds = sourceBounds
        self.isBusy = isBusy
        self.isCompleted = isCompleted
        self.caption = caption
        self.cursorPoint = cursorPoint
        self.lastActivityDate = lastActivityDate
        self.agentName = agentName
    }

    /// The aspect ratio a card that shows `current` would show with `image`; nil without a picture.
    static func stabilizedAspect(_ current: CGFloat?, for image: CGImage?) -> CGFloat? {
        guard let image else { return nil }
        return BrowserPreviewAspect.stabilized(previous: current.map(Double.init), pixelWidth: image.width,
                                               pixelHeight: image.height).map { CGFloat($0) }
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
        static let hudOffset = "usemac.hud.offset"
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
        qos: .userInitiated,
        attributes: .concurrent
    )

    nonisolated static let stateRefreshQueue = DispatchQueue(
        label: "app.usemac.app.state-refresh",
        qos: .utility
    )

    struct PendingBrowserFrame: Sendable {
        let operation: BrowserPreviewOperation
        let frame: ChromeExtensionBridge.CachedBrowserFrame
        let receivedAt: TimeInterval
    }

    nonisolated let browserFrameCoalescer = LatestFrameCoalescer<String, PendingBrowserFrame>()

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
    var dismissedBrowserOperations: Set<BrowserPreviewOperation> = []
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

    @Published public internal(set) var activeHumanHandoff: HumanHandoffPrompt?
    @Published var skills: [SkillRecord] = []
    @Published var corruptedSkillCount = 0
    @Published var activeSkillDraft: SkillDraftPresentation?
    var queuedSkillDrafts: [SkillDraftPresentation] = []
    @Published var isChromeRecorderPickerPresented = false
    @Published var chromeRecorderState: ChromeRecorderUIState = .idle
    @Published var chromeRecorderNotice: String?
    @Published var isChangingChromeRecorder = false
    var chromeRecorderGeneration: UInt64 = 0

    // Live Activity HUD & PiP Stream state
    @Published public var liveActivities: [LiveActivityItem] = []
    @Published public var hudDeck: [HUDSessionCard] = [] {
        didSet {
            // Each live target appears at most once in the preview list.
            if hudDeck.count > 1 && PreviewDeckFocus.hasDuplicateIds(hudDeck.map(\.id)) {
                hudDeck = PreviewDeckFocus.firstOfEachId(hudDeck, id: \.id)
            }
            settleFrontFrame()
            refreshActiveAgentNames()
        }
    }
    /// The newest frame of the front browser card while it is newer than the card's `previewImage`. Front frames go
    /// straight to `videoSink` without republishing `hudDeck` (BrowserFrontFrame); this copy is written into the card
    /// when it leaves the front (`settleFrontFrame`) and dropped with every privacy boundary (`discardFrontFrame`).
    var frontFrame: FrontBrowserFrame?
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
    /// How far the preview sits inward from `hudCorner`, where the user dropped it.
    @Published public var hudOffset: CGSize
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
    @Published public internal(set) var highlightTarget: OverlayTargetWindow?
    @Published public internal(set) var restrictedWindowOverlay: RestrictedWindowOverlayState?
    @Published public var pulsePoint: OverlayPulse?
    @Published public var virtualAgentPoint: CGPoint?
    @Published public var virtualClickPulseId: UUID?
    @Published var virtualAgentEventTarget: OverlayTargetWindow?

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

    var highlightClearTask: Task<Void, Never>?
    var restrictedOverlayClearTask: Task<Void, Never>?
    var pulseClearTask: Task<Void, Never>?
    var captionClearTask: Task<Void, Never>?
    var virtualAgentFadeTask: Task<Void, Never>?
    var virtualAgentMoveTask: Task<Void, Never>?
    var activityIndicatorHoldTask: Task<Void, Never>?
    var hudAutoHideTask: Task<Void, Never>?
    /// Removes finished cards after the completion check. Separate from hudAutoHideTask so another agent's activity,
    /// which cancels auto-hide, never keeps a finished card in the deck.
    var completionCleanupTask: Task<Void, Never>?
    /// Wakes `reconcileBrowserPreview` when the last browser card that was held for a moment is due to leave.
    var browserLingerTask: Task<Void, Never>?
    /// An automatic hide fades the preview with its picture still on it, then clears the deck (`hideHUD`).
    /// `hudShowGeneration` changes whenever the preview is shown or hidden for good, which cancels a pending clear.
    var isHUDFadingOut = false
    var hudShowGeneration: UInt64 = 0
    var hudFadeOutTask: Task<Void, Never>?
    var taskIdleSettleTask: Task<Void, Never>?
    var refreshDebounceTask: Task<Void, Never>?
    static let refreshDebounceNanoseconds: UInt64 = 250_000_000
    var stateRefreshGeneration: UInt64 = 0
    var stateRefreshInFlight: Bool = false
    var stateRefreshPending: Bool = false
    var stateRefreshPendingIncludeApps: Bool = false
    var lastRunningAppsRefreshUptime: TimeInterval = 0
    static let runningAppsRefreshIntervalSeconds: TimeInterval = 3.0
    var lastBackTabFrameUpdateAt: [String: TimeInterval] = [:]
    static let visibleBackTabFrameIntervalSeconds: TimeInterval = 0.35
    static let hiddenBackTabFrameIntervalSeconds: TimeInterval = 1.0
    /// Ghost-card cleanup and background card stills (AppState+DeckHygiene.swift).
    var deckHygiene = DeckHygieneState()
    var isHUDManuallyPinned: Bool = false
    var isHUDShowingStoppedPill: Bool = false
    private var wasHUDCollapsedBeforeKillSwitch: Bool = false
    var showingFrozenBrowserFrame: Bool = false
    var dismissedDuringActiveRun: Bool = false
    var lastUserDismissDate: Date?
    var isStreamActive: Bool = false
    // Reject captures queued before the most recent privacy boundary, even if they arrive after resuming.
    var previewPrivacyBoundary: TimeInterval = 0
    var presentsHandoffPrompt: Bool {
        guard let prompt = activeHumanHandoff else { return false }
        return !prompt.userTookOver || prompt.target.kind != .browser
    }

    var isFrontBrowserOperationBlocked: Bool { hudDeck.first?.isBrowserInputBlocked == true }

    var isHandoffPreviewPrivate: Bool { activeHumanHandoff != nil || hudDeck.first?.isWaitingForHuman == true }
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
        self.lastRunningAppsRefreshUptime = ProcessInfo.processInfo.systemUptime
        self.auditEntries = engineService.recentAuditEntries(limit: 50)
        self.connectedBrowserProfiles = engineService.chromeBridge.connectedProfiles()
        self.pendingBrowserPairings = engineService.pendingBrowserPairings()
        self.isOptionSpaceShortcutEnabled = savedOptionSpace
        self.hasEverConnectedAgent = savedAgentConnected
        self.isOnboardingDismissed = savedOnboardingDismissed
        self.visionStatus = engineService.localVision.currentStatus()
        self.hudCorner = savedCorner
        let savedOffset = (defaults.array(forKey: DefaultsKeys.hudOffset) as? [Double]) ?? []
        self.hudOffset = savedOffset.count == 2 ? CGSize(width: max(0, savedOffset[0]), height: max(0, savedOffset[1])) : .zero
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
        hookSkillCallbacks()
        Task { [weak self, broker = engine.humanHandoffs] in
            await broker.setOnPromptChanged { [weak self] prompt in
                DispatchQueue.main.async { [weak self] in
                    self?.updateHumanHandoff(prompt)
                }
            }
        }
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
            discardFrontFrame()
            browserFrameCoalescer.clearPending()
            lastBackTabFrameUpdateAt.removeAll()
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
}
