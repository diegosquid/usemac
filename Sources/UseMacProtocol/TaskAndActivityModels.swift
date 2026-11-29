import Foundation

public struct AuditEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var timestampMs: Int64
    public var method: String
    public var targetApp: String?
    public var summary: String
    public var latencyMs: Double
    public var success: Bool
    /// The task the request belonged to (from `task_start`), when UseMac could tell.
    public var taskId: String?
    /// The agent that made the request, when UseMac could tell.
    public var agent: String?

    public init(
        id: String = UUID().uuidString,
        timestampMs: Int64,
        method: String,
        targetApp: String? = nil,
        summary: String,
        latencyMs: Double,
        success: Bool,
        taskId: String? = nil,
        agent: String? = nil
    ) {
        self.id = id
        self.timestampMs = timestampMs
        self.method = method
        self.targetApp = targetApp
        self.summary = summary
        self.latencyMs = latencyMs
        self.success = success
        self.taskId = taskId
        self.agent = agent
    }
}

public enum OverlayVisualEvent: Codable, Equatable, Sendable {
    /// `pid`/`windowId` identify the window the rect belongs to, so the app can draw the highlight on screen
    /// only when that window is actually visible there (otherwise inside the preview).
    case highlightElement(rect: ScreenRect, label: String, role: String?, durationMs: Int, pid: Int32? = nil, windowId: UInt32? = nil)
    case pulsePoint(x: Double, y: Double, label: String?, pid: Int32? = nil, windowId: UInt32? = nil, isClick: Bool? = nil)
    case agentBanner(appName: String, message: String, active: Bool)
    case clear
}

public enum HUDCorner: String, Codable, CaseIterable, Identifiable, Sendable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .topLeading: return "Top Left"
        case .topTrailing: return "Top Right"
        case .bottomLeading: return "Bottom Left"
        case .bottomTrailing: return "Bottom Right"
        }
    }

    public var symbolName: String {
        switch self {
        case .topLeading: return "inset.filled.topleft.rectangle"
        case .topTrailing: return "inset.filled.topright.rectangle"
        case .bottomLeading: return "inset.filled.bottomleft.rectangle"
        case .bottomTrailing: return "inset.filled.bottomright.rectangle"
        }
    }
}

public struct TaskStartParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var tabId: Int?
    public var app: String?
    public var summary: String?
    /// Optional id for the task; UseMac makes one when omitted. The response's `taskId` is the one to pass on.
    public var taskId: String?
    /// Optional agent or client name shown on the task's preview cards (MCP: the client's name by default).
    public var agent: String?

    public init(
        profile: String? = nil,
        tabId: Int? = nil,
        app: String? = nil,
        summary: String? = nil,
        taskId: String? = nil,
        agent: String? = nil
    ) {
        self.profile = profile
        self.tabId = tabId
        self.app = app
        self.summary = summary
        self.taskId = taskId
        self.agent = agent
    }
}

public struct TaskCompleteParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var tabId: Int?
    public var app: String?
    public var summary: String?
    /// Keep every Chrome tab UseMac opened during the task. By default they are closed shortly after the
    /// completion animation (never tabs the user had open, the tab the user is looking at, or tabs with a
    /// running download).
    public var keepTabs: Bool?
    /// Keep only these tabs open (e.g. the page that shows the result the user should see).
    public var keepTabIds: [Int]?
    /// The task to finish (from `task_start`). Only this task's tabs are closed and only its cards marked done;
    /// tabs other running tasks opened are never closed.
    public var taskId: String?

    public init(
        profile: String? = nil,
        tabId: Int? = nil,
        app: String? = nil,
        summary: String? = nil,
        keepTabs: Bool? = nil,
        keepTabIds: [Int]? = nil,
        taskId: String? = nil
    ) {
        self.profile = profile
        self.tabId = tabId
        self.app = app
        self.summary = summary
        self.keepTabs = keepTabs
        self.keepTabIds = keepTabIds
        self.taskId = taskId
    }
}

public enum LiveActivityKind: String, Codable, Equatable, Sendable {
    case observe
    case taskStart
    case actionStart
    case actionStep
    case actionComplete
    case taskComplete
    case screenshot
    case highlight
    case policyOrSafety
}

public struct LiveActivityItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var timestampMs: Int64
    public var kind: LiveActivityKind
    public var appName: String?
    public var appPid: Int32?
    public var bundleId: String?
    public var windowTitle: String?
    public var windowBounds: ScreenRect?
    public var title: String
    public var subtitle: String?
    public var elementId: String?
    public var elementFrame: ScreenRect?
    public var mechanism: String?
    public var latencyMs: Double?
    public var success: Bool
    public var isInProgress: Bool
    public var browserTabId: Int?
    public var browserProfile: String?
    /// True when the request named no app and UseMac fell back to the app in front (usually the user's own). The
    /// live preview never shows such work: only UseMac tabs and apps an agent named are shown.
    public var targetGuessed: Bool?
    /// On `taskComplete`: the tabs of the task that finished, so the preview marks only their cards as done. Nil when
    /// UseMac could not tell which task finished and no other task is running (every card is that task's).
    public var taskTabIds: [Int]?
    /// On `taskComplete`: the native apps the finished task used, or nil when app ownership is unknown.
    public var taskAppPids: [Int32]?
    /// The agent or client of the task the item belongs to, shown on its preview card.
    public var agentName: String?
    /// The task the item belongs to, when UseMac could tell.
    public var taskId: String?
    /// Exact CGWindowID resolved for this activity, so the HUD streams and keys the right window.
    public var windowId: UInt32?
    /// True when native Chromium activity is explicitly operating on a restricted page (chrome://, Web Store, etc.).
    public var isRestrictedPageFallback: Bool?

    public init(
        id: String = UUID().uuidString,
        timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        kind: LiveActivityKind,
        appName: String? = nil,
        appPid: Int32? = nil,
        bundleId: String? = nil,
        windowTitle: String? = nil,
        windowBounds: ScreenRect? = nil,
        title: String,
        subtitle: String? = nil,
        elementId: String? = nil,
        elementFrame: ScreenRect? = nil,
        mechanism: String? = nil,
        latencyMs: Double? = nil,
        success: Bool = true,
        isInProgress: Bool = false,
        browserTabId: Int? = nil,
        browserProfile: String? = nil,
        targetGuessed: Bool? = nil,
        taskTabIds: [Int]? = nil,
        taskAppPids: [Int32]? = nil,
        agentName: String? = nil,
        taskId: String? = nil,
        windowId: UInt32? = nil,
        isRestrictedPageFallback: Bool? = nil
    ) {
        self.id = id
        self.timestampMs = timestampMs
        self.kind = kind
        self.appName = appName
        self.appPid = appPid
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.title = title
        self.subtitle = subtitle
        self.elementId = elementId
        self.elementFrame = elementFrame
        self.mechanism = mechanism
        self.latencyMs = latencyMs
        self.success = success
        self.isInProgress = isInProgress
        self.browserTabId = browserTabId
        self.browserProfile = browserProfile
        self.targetGuessed = targetGuessed
        self.taskTabIds = taskTabIds
        self.taskAppPids = taskAppPids
        self.agentName = agentName
        self.taskId = taskId
        self.windowId = windowId
        self.isRestrictedPageFallback = isRestrictedPageFallback
    }
}

public enum HUDStreamMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case autoWindow
    case fullDisplay

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoWindow: return "Target Window"
        case .fullDisplay: return "Full Screen"
        }
    }

    public var symbolName: String {
        switch self {
        case .autoWindow: return "macwindow"
        case .fullDisplay: return "display"
        }
    }
}

public enum LiveStreamStatus: Equatable, Sendable {
    case idle
    case connecting
    case streaming(sourceName: String, isWindow: Bool)
    case permissionRequired
}
