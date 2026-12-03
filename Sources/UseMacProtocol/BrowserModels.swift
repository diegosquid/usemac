import Foundation

public struct BrowserProfileStatus: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var profileName: String
    public var profileEmail: String?
    public var extensionVersion: String
    public var tabCount: Int
    public var streamingTabId: Int?
    public var streamingUrl: String?
    public var streamingTitle: String?
    /// The extension's Chrome ID (`chrome.runtime.id`; for extensions that predate it, the WebSocket Origin).
    public var extensionId: String?
    /// Where Chrome loads the extension from: `app` (UseMac.app's own folder), `web_store`, `other_folder`
    /// (unpacked from another folder, so app updates never reach it) or `unknown`.
    public var extensionSource: String?
    /// The version of the extension copy inside UseMac.app.
    public var bundledExtensionVersion: String?
    /// True when Chrome runs an older extension than the app ships. Reload it (`browser_reload_extension`).
    public var extensionOutdated: Bool?
    /// The extension accepts `browser_reload_extension`. Older ones must be reloaded once in chrome://extensions.
    public var extensionReloadable: Bool?
    /// One line for people and agents when the extension needs attention (outdated, or loaded from another folder).
    public var extensionNote: String?
    /// The browser the profile runs in: its app name, as native observe/act take it ("Brave Browser"), and its
    /// bundle ID. Google Chrome when UseMac can't tell. Apps that predate the fields send neither.
    public var browserName: String?
    public var browserBundleId: String?
    /// The bridge port this profile connected on: 23222, or the legacy 49222 for extensions before 1.4.0.
    public var bridgePort: UInt16?

    public init(
        id: String,
        profileName: String,
        profileEmail: String? = nil,
        extensionVersion: String,
        tabCount: Int,
        streamingTabId: Int? = nil,
        streamingUrl: String? = nil,
        streamingTitle: String? = nil,
        extensionId: String? = nil,
        extensionSource: String? = nil,
        bundledExtensionVersion: String? = nil,
        extensionOutdated: Bool? = nil,
        extensionReloadable: Bool? = nil,
        extensionNote: String? = nil,
        browserName: String? = nil,
        browserBundleId: String? = nil,
        bridgePort: UInt16? = nil
    ) {
        self.id = id
        self.profileName = profileName
        self.profileEmail = profileEmail
        self.extensionVersion = extensionVersion
        self.tabCount = tabCount
        self.streamingTabId = streamingTabId
        self.streamingUrl = streamingUrl
        self.streamingTitle = streamingTitle
        self.extensionId = extensionId
        self.extensionSource = extensionSource
        self.bundledExtensionVersion = bundledExtensionVersion
        self.extensionOutdated = extensionOutdated
        self.extensionReloadable = extensionReloadable
        self.extensionNote = extensionNote
        self.browserName = browserName
        self.browserBundleId = browserBundleId
        self.bridgePort = bridgePort
    }
}

public struct BrowserReloadExtensionParams: Codable, Equatable, Sendable {
    /// The Chrome profile to reload (matched like other browser methods). Omit to reload every connected profile.
    public var profile: String?
    /// Reload even while agents still have Chrome commands running in that profile (they fail).
    public var force: Bool?

    public init(profile: String? = nil, force: Bool? = nil) {
        self.profile = profile
        self.force = force
    }
}

public struct BrowserOpenParams: Codable, Equatable, Sendable {
    public var url: String
    public var profile: String?
    public var tabId: Int?
    public var newTab: Bool?
    /// Reuse the temporary work tab for a running task, or create one when unavailable.
    public var reuseTaskTab: Bool?
    public var stream: Bool?
    /// Make the tab the active tab of its window (does not bring Chrome to the front). With `tabId` and an
    /// empty `url`, only activates the tab. Native `observe`/`act` on Chrome only see each window's active tab.
    public var activate: Bool?
    /// Open the URL in a new, unfocused Chrome window owned by UseMac, so native observe/act can work there
    /// without switching the user's tabs.
    public var newWindow: Bool?
    /// The task this tab belongs to (from `task_start`), so `task_complete` of another task never closes it.
    public var taskId: String?
    /// Optional action steps to execute immediately after the page finishes loading.
    public var steps: [ActionStep]?
    /// Automatically dismiss cookie banners / blocking popups after load.
    public var autoDismissOverlays: Bool?
    public var returnDiffOnly: Bool?
    public var observationMode: ObservationMode?
    public var waitForLeaseMs: Int?
    public var emulation: BrowserEmulationParams?
    public var dialogAction: String?
    public var dialogPromptText: String?

    public init(
        url: String,
        profile: String? = nil,
        tabId: Int? = nil,
        newTab: Bool? = nil,
        reuseTaskTab: Bool? = nil,
        stream: Bool? = nil,
        activate: Bool? = nil,
        newWindow: Bool? = nil,
        taskId: String? = nil,
        steps: [ActionStep]? = nil,
        autoDismissOverlays: Bool? = nil,
        returnDiffOnly: Bool? = nil,
        observationMode: ObservationMode? = nil,
        waitForLeaseMs: Int? = nil,
        dialogAction: String? = nil,
        dialogPromptText: String? = nil,
        emulation: BrowserEmulationParams? = nil
    ) {
        self.url = url
        self.profile = profile
        self.tabId = tabId
        self.newTab = newTab
        self.reuseTaskTab = reuseTaskTab
        self.stream = stream
        self.activate = activate
        self.newWindow = newWindow
        self.taskId = taskId
        self.steps = steps
        self.autoDismissOverlays = autoDismissOverlays
        self.returnDiffOnly = returnDiffOnly
        self.observationMode = observationMode
        self.waitForLeaseMs = waitForLeaseMs
        self.dialogAction = dialogAction
        self.dialogPromptText = dialogPromptText
        self.emulation = emulation
    }
}

public struct BrowserObserveParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var tabId: Int?
    public var maxElements: Int?
    public var includeText: Bool?
    public var includeTables: Bool?
    public var includeScreenshot: Bool?
    public var returnImageContent: Bool?
    public var filter: ElementFilter?
    /// Ignored, like `viewportHeight` and `deviceScaleFactor`: UseMac never resizes a tab. Kept so older clients
    /// still decode.
    public var viewportWidth: Int?
    public var viewportHeight: Int?
    public var deviceScaleFactor: Double?

    public init(
        profile: String? = nil,
        tabId: Int? = nil,
        maxElements: Int? = nil,
        includeText: Bool? = true,
        includeTables: Bool? = true,
        includeScreenshot: Bool? = false,
        returnImageContent: Bool? = false,
        filter: ElementFilter? = nil,
        viewportWidth: Int? = nil,
        viewportHeight: Int? = nil,
        deviceScaleFactor: Double? = nil
    ) {
        self.profile = profile
        self.tabId = tabId
        self.maxElements = maxElements
        self.includeText = includeText
        self.includeTables = includeTables
        self.includeScreenshot = includeScreenshot
        self.returnImageContent = returnImageContent
        self.filter = filter
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.deviceScaleFactor = deviceScaleFactor
    }
}

public struct BrowserTabInfo: Codable, Equatable, Identifiable, Sendable {
    public var tabId: Int
    public var windowId: Int?
    public var index: Int?
    public var title: String
    public var url: String
    public var active: Bool
    public var pinned: Bool?
    public var status: String?
    public var profileName: String?
    /// True when Chrome does not let extensions script this page (use the hybrid native flow).
    public var restricted: Bool?
    /// True when the tab belongs to UseMac (its tab group, or opened by it); otherwise it is the user's own tab.
    public var usemac: Bool?

    public var id: Int { tabId }

    public init(
        tabId: Int,
        windowId: Int? = nil,
        index: Int? = nil,
        title: String,
        url: String,
        active: Bool = false,
        pinned: Bool? = nil,
        status: String? = nil,
        profileName: String? = nil,
        restricted: Bool? = nil,
        usemac: Bool? = nil
    ) {
        self.tabId = tabId
        self.windowId = windowId
        self.index = index
        self.title = title
        self.url = url
        self.active = active
        self.pinned = pinned
        self.status = status
        self.profileName = profileName
        self.restricted = restricted
        self.usemac = usemac
    }
}

public struct BrowserTabsParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var query: String?

    public init(profile: String? = nil, query: String? = nil) {
        self.profile = profile
        self.query = query
    }
}

public struct BrowserDownloadInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: Int
    public var filename: String
    public var url: String?
    public var state: String
    public var bytesReceived: Int?
    public var totalBytes: Int?
    public var mime: String?
    public var startTime: String?
    public var error: String?

    public init(
        id: Int,
        filename: String,
        url: String? = nil,
        state: String,
        bytesReceived: Int? = nil,
        totalBytes: Int? = nil,
        mime: String? = nil,
        startTime: String? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.url = url
        self.state = state
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
        self.mime = mime
        self.startTime = startTime
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        filename = try c.decode(String.self, forKey: .filename)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        state = try c.decode(String.self, forKey: .state)
        bytesReceived = try c.decodeIfPresent(Int.self, forKey: .bytesReceived).flatMap { $0 >= 0 ? $0 : nil }
        totalBytes = try c.decodeIfPresent(Int.self, forKey: .totalBytes).flatMap { $0 >= 0 ? $0 : nil }
        mime = try c.decodeIfPresent(String.self, forKey: .mime)
        startTime = try c.decodeIfPresent(String.self, forKey: .startTime)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    package var formattedStatus: String {
        var status = "[\(state)] \(filename)"
        if let totalBytes, totalBytes >= 0 {
            if let bytesReceived, bytesReceived >= 0 {
                status += " (\(bytesReceived)/\(totalBytes) bytes)"
            } else {
                status += " (\(totalBytes) bytes)"
            }
        }
        if let reason = error?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            status += " — error: \(reason)"
        }
        return status
    }
}

public struct BrowserExtractParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var tabId: Int?
    public var mode: String
    public var selector: String?
    public var expression: String?
    public var scanHorizontal: Bool?
    public var maxChars: Int?
    public var urlFilter: String?
    public var scanVertical: Bool?
    public var level: String?
    public var frameIndex: Int?

    public var normalizedMode: String { mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    public var isDownloads: Bool { normalizedMode == "downloads" }

    public init(
        profile: String? = nil,
        tabId: Int? = nil,
        mode: String = "auto",
        selector: String? = nil,
        expression: String? = nil,
        scanHorizontal: Bool? = false,
        maxChars: Int? = 16000,
        urlFilter: String? = nil,
        scanVertical: Bool? = nil,
        frameIndex: Int? = nil,
        level: String? = nil
    ) {
        self.profile = profile
        self.tabId = tabId
        self.mode = mode
        self.selector = selector
        self.expression = expression
        self.scanHorizontal = scanHorizontal
        self.maxChars = maxChars
        self.urlFilter = urlFilter
        self.scanVertical = scanVertical
        self.frameIndex = frameIndex
        self.level = level
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.profile = try c.decodeIfPresent(String.self, forKey: .profile)
        self.tabId = try c.decodeIfPresent(Int.self, forKey: .tabId)
        self.mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "auto"
        self.selector = try c.decodeIfPresent(String.self, forKey: .selector)
        self.expression = try c.decodeIfPresent(String.self, forKey: .expression)
        self.scanHorizontal = try c.decodeIfPresent(Bool.self, forKey: .scanHorizontal)
        self.maxChars = try c.decodeIfPresent(Int.self, forKey: .maxChars)
        self.urlFilter = try c.decodeIfPresent(String.self, forKey: .urlFilter)
        self.scanVertical = try c.decodeIfPresent(Bool.self, forKey: .scanVertical)
        self.frameIndex = try c.decodeIfPresent(Int.self, forKey: .frameIndex)
        self.level = try c.decodeIfPresent(String.self, forKey: .level)
    }
}

public struct BrowserExtractResult: Codable, Equatable, Sendable {
    public var mode: String
    public var tabId: Int?
    public var url: String?
    public var title: String?
    public var latencyMs: Double
    public var tablesMarkdown: String?
    public var rowCount: Int?
    public var columnCount: Int?
    public var scannedHorizontalSteps: Int?
    public var text: String?
    public var jsonResult: String?
    public var downloads: [BrowserDownloadInfo]?

    public init(
        mode: String,
        tabId: Int? = nil,
        url: String? = nil,
        title: String? = nil,
        latencyMs: Double = 0,
        tablesMarkdown: String? = nil,
        rowCount: Int? = nil,
        columnCount: Int? = nil,
        scannedHorizontalSteps: Int? = nil,
        text: String? = nil,
        jsonResult: String? = nil,
        downloads: [BrowserDownloadInfo]? = nil
    ) {
        self.mode = mode
        self.tabId = tabId
        self.url = url
        self.title = title
        self.latencyMs = latencyMs
        self.tablesMarkdown = tablesMarkdown
        self.rowCount = rowCount
        self.columnCount = columnCount
        self.scannedHorizontalSteps = scannedHorizontalSteps
        self.text = text
        self.jsonResult = jsonResult
        self.downloads = downloads
    }
}

public struct BrowserScreenshotParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var tabId: Int?
    public var selector: String?
    public var elementId: String?
    public var fullPage: Bool?
    /// With `viewportHeight`, a box in image pixels: a bigger capture is scaled down to fit inside it, keeping its
    /// aspect ratio. The tab itself is never resized.
    public var viewportWidth: Int?
    public var viewportHeight: Int?
    /// Ignored: the capture uses the tab's own pixel density.
    public var deviceScaleFactor: Double?
    public var quality: Int?
    public var returnImageContent: Bool?
    public var diffCrop: Bool?
    public var region: ScreenRect?

    public init(
        profile: String? = nil,
        tabId: Int? = nil,
        selector: String? = nil,
        elementId: String? = nil,
        fullPage: Bool? = false,
        viewportWidth: Int? = nil,
        viewportHeight: Int? = nil,
        deviceScaleFactor: Double? = nil,
        quality: Int? = 84,
        returnImageContent: Bool? = true,
        diffCrop: Bool? = nil,
        region: ScreenRect? = nil
    ) {
        self.profile = profile
        self.tabId = tabId
        self.selector = selector
        self.elementId = elementId
        self.fullPage = fullPage
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.deviceScaleFactor = deviceScaleFactor
        self.quality = quality
        self.returnImageContent = returnImageContent
        self.diffCrop = diffCrop
        self.region = region
    }
}

public struct BrowserActParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var tabId: Int?
    public var steps: [ActionStep]
    public var stopOnError: Bool
    public var returnObservation: Bool
    public var returnDiffOnly: Bool
    public var readOnly: Bool?
    public var verify: String?
    public var returnImageContent: Bool?
    public var observationMode: ObservationMode?
    public var maxElements: Int?
    public var includeText: Bool?
    public var includeTables: Bool?
    public var diffCrop: Bool?
    public var waitForLeaseMs: Int?
    public var emulation: BrowserEmulationParams?
    public var dialogAction: String?
    public var dialogPromptText: String?

    public init(
        profile: String? = nil,
        tabId: Int? = nil,
        steps: [ActionStep],
        stopOnError: Bool = true,
        returnObservation: Bool = true,
        returnDiffOnly: Bool = false,
        readOnly: Bool? = nil,
        verify: String? = nil,
        returnImageContent: Bool? = nil,
        observationMode: ObservationMode? = nil,
        maxElements: Int? = nil,
        includeText: Bool? = nil,
        includeTables: Bool? = nil,
        diffCrop: Bool? = nil,
        waitForLeaseMs: Int? = nil,
        dialogAction: String? = nil,
        dialogPromptText: String? = nil,
        emulation: BrowserEmulationParams? = nil
    ) {
        self.profile = profile
        self.tabId = tabId
        self.steps = steps
        self.stopOnError = stopOnError
        self.returnObservation = returnObservation
        self.returnDiffOnly = returnDiffOnly
        self.readOnly = readOnly
        self.verify = verify
        self.returnImageContent = returnImageContent
        self.observationMode = observationMode
        self.maxElements = maxElements
        self.includeText = includeText
        self.includeTables = includeTables
        self.diffCrop = diffCrop
        self.waitForLeaseMs = waitForLeaseMs
        self.dialogAction = dialogAction
        self.dialogPromptText = dialogPromptText
        self.emulation = emulation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.profile = try c.decodeIfPresent(String.self, forKey: .profile)
        self.tabId = try c.decodeIfPresent(Int.self, forKey: .tabId)
        self.steps = try c.decode([ActionStep].self, forKey: .steps)
        self.stopOnError = try c.decodeIfPresent(Bool.self, forKey: .stopOnError) ?? true
        self.returnObservation = try c.decodeIfPresent(Bool.self, forKey: .returnObservation) ?? true
        self.returnDiffOnly = try c.decodeIfPresent(Bool.self, forKey: .returnDiffOnly) ?? false
        self.readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly)
        self.verify = try c.decodeIfPresent(String.self, forKey: .verify)
        self.returnImageContent = try c.decodeIfPresent(Bool.self, forKey: .returnImageContent)
        self.observationMode = try c.decodeIfPresent(ObservationMode.self, forKey: .observationMode)
        self.maxElements = try c.decodeIfPresent(Int.self, forKey: .maxElements)
        self.includeText = try c.decodeIfPresent(Bool.self, forKey: .includeText)
        self.includeTables = try c.decodeIfPresent(Bool.self, forKey: .includeTables)
        self.diffCrop = try c.decodeIfPresent(Bool.self, forKey: .diffCrop)
        self.waitForLeaseMs = try c.decodeIfPresent(Int.self, forKey: .waitForLeaseMs)
        self.dialogAction = try c.decodeIfPresent(String.self, forKey: .dialogAction)
        self.dialogPromptText = try c.decodeIfPresent(String.self, forKey: .dialogPromptText)
        self.emulation = try c.decodeIfPresent(BrowserEmulationParams.self, forKey: .emulation)
    }
}

public struct BrowserCursorEvent: Codable, Equatable, Sendable {
    public var tabId: Int?
    public var profileName: String?
    public var x: Double
    public var y: Double
    public var viewportWidth: Double
    public var viewportHeight: Double
    public var phase: String
    public var label: String?

    public init(
        tabId: Int? = nil,
        profileName: String? = nil,
        x: Double,
        y: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        phase: String,
        label: String? = nil
    ) {
        self.tabId = tabId
        self.profileName = profileName
        self.x = x
        self.y = y
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.phase = phase
        self.label = label
    }
}
