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
    /// Defer intermediate settle waits across inline steps (settling once before final observe).
    public var deferSettle: Bool?
    /// Request semantic target synthesis metadata for inline steps (normally disabled on hot paths).
    public var captureSemanticTargets: Bool?
    /// Compaction/diff mode when the extension returns raw CDP AX nodes (`auto`, `diff`, `full`).
    public var axDiffMode: BrowserAXDiffMode?
    /// Include offscreen elements in the returned observation and compacted AX outline.
    public var includeOffscreen: Bool?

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
        emulation: BrowserEmulationParams? = nil,
        deferSettle: Bool? = nil,
        captureSemanticTargets: Bool? = nil,
        axDiffMode: BrowserAXDiffMode? = nil,
        includeOffscreen: Bool? = nil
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
        self.deferSettle = deferSettle
        self.captureSemanticTargets = captureSemanticTargets
        self.axDiffMode = axDiffMode
        self.includeOffscreen = includeOffscreen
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
    /// Prefer the 2-wave native C++ CDP AX observation path when supported by the extension.
    public var preferCdpAx: Bool?
    /// Compaction/diff mode when the extension returns raw CDP AX nodes (`auto`, `diff`, `full`).
    public var axDiffMode: BrowserAXDiffMode?
    /// Include offscreen elements in the returned observation and compacted AX outline.
    public var includeOffscreen: Bool?
    /// Request an incremental diff against the previous observation baseline when available.
    public var includeDiff: Bool?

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
        deviceScaleFactor: Double? = nil,
        preferCdpAx: Bool? = nil,
        axDiffMode: BrowserAXDiffMode? = nil,
        includeOffscreen: Bool? = nil,
        includeDiff: Bool? = nil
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
        self.preferCdpAx = preferCdpAx
        self.axDiffMode = axDiffMode
        self.includeOffscreen = includeOffscreen
        self.includeDiff = includeDiff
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

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try c.decode(String.self, forKey: .mode)
        self.tabId = try c.decodeIfPresent(Int.self, forKey: .tabId)
        self.url = try c.decodeIfPresent(String.self, forKey: .url)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.latencyMs = try c.decodeIfPresent(Double.self, forKey: .latencyMs) ?? 0
        self.tablesMarkdown = try c.decodeIfPresent(String.self, forKey: .tablesMarkdown)
        self.rowCount = try c.decodeIfPresent(Int.self, forKey: .rowCount)
        self.columnCount = try c.decodeIfPresent(Int.self, forKey: .columnCount)
        self.scannedHorizontalSteps = try c.decodeIfPresent(Int.self, forKey: .scannedHorizontalSteps)
        self.text = try c.decodeIfPresent(String.self, forKey: .text)
        self.jsonResult = try c.decodeIfPresent(String.self, forKey: .jsonResult)
        self.downloads = try c.decodeIfPresent([BrowserDownloadInfo].self, forKey: .downloads)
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
    /// Defer intermediate settle waits across consecutive steps in the batch.
    public var deferSettle: Bool?
    /// Request semantic target synthesis metadata (normally disabled on hot paths unless recording).
    public var captureSemanticTargets: Bool?
    /// Compaction/diff mode when the extension returns raw CDP AX nodes (`auto`, `diff`, `full`).
    public var axDiffMode: BrowserAXDiffMode?
    /// Include offscreen elements in the returned observation and compacted AX outline.
    public var includeOffscreen: Bool?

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
        emulation: BrowserEmulationParams? = nil,
        deferSettle: Bool? = nil,
        captureSemanticTargets: Bool? = nil,
        axDiffMode: BrowserAXDiffMode? = nil,
        includeOffscreen: Bool? = nil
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
        self.deferSettle = deferSettle
        self.captureSemanticTargets = captureSemanticTargets
        self.axDiffMode = axDiffMode
        self.includeOffscreen = includeOffscreen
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
        self.deferSettle = try c.decodeIfPresent(Bool.self, forKey: .deferSettle)
        self.captureSemanticTargets = try c.decodeIfPresent(Bool.self, forKey: .captureSemanticTargets)
        self.axDiffMode = try c.decodeIfPresent(BrowserAXDiffMode.self, forKey: .axDiffMode)
        self.includeOffscreen = try c.decodeIfPresent(Bool.self, forKey: .includeOffscreen)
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

// MARK: - Native Swift CDP AX Compaction & Diff Wire Types

public enum BrowserAXDiffMode: String, Codable, Equatable, Sendable {
    /// Emit a diff only when BOTH `savedBytes >= 1024` AND `savedRatio >= 0.30`; otherwise emit the full compact outline.
    case auto
    /// Always emit an incremental diff when a previous baseline exists for the tab.
    case diff
    /// Always emit the full compact outline (still updating the per-tab baseline for later turns).
    case full
}

/// Wire representation of a single pre-filtered CDP Accessibility node sent by the Chrome extension
/// (or synthesized from `ElementNode` for fallback compaction).
public struct BrowserAXWireNode: Codable, Equatable, Sendable {
    public var nodeId: String?
    public var backendNodeId: Int?
    public var refId: String?
    public var targetId: String?
    public var frameId: String?
    public var role: String
    public var name: String?
    public var value: String?
    public var description: String?
    public var url: String?
    public var domId: String?
    public var tagName: String?
    public var placeholder: String?
    public var ignored: Bool?
    public var disabled: Bool?
    public var focused: Bool?
    public var settable: Bool?
    public var checked: String?
    public var expanded: Bool?
    public var selected: Bool?
    public var required: Bool?
    public var readonly: Bool?
    public var offscreen: Bool?
    public var bounds: ScreenRect?
    public var parentId: String?
    public var childIds: [String]?
    public var labelledByIds: [String]?
    public var depth: Int?
    public var actions: [String]?

    public init(
        nodeId: String? = nil,
        backendNodeId: Int? = nil,
        refId: String? = nil,
        targetId: String? = nil,
        frameId: String? = nil,
        role: String,
        name: String? = nil,
        value: String? = nil,
        description: String? = nil,
        url: String? = nil,
        domId: String? = nil,
        tagName: String? = nil,
        placeholder: String? = nil,
        ignored: Bool? = nil,
        disabled: Bool? = nil,
        focused: Bool? = nil,
        settable: Bool? = nil,
        checked: String? = nil,
        expanded: Bool? = nil,
        selected: Bool? = nil,
        required: Bool? = nil,
        readonly: Bool? = nil,
        offscreen: Bool? = nil,
        bounds: ScreenRect? = nil,
        parentId: String? = nil,
        childIds: [String]? = nil,
        labelledByIds: [String]? = nil,
        depth: Int? = nil,
        actions: [String]? = nil
    ) {
        self.nodeId = nodeId
        self.backendNodeId = backendNodeId
        self.refId = refId
        self.targetId = targetId
        self.frameId = frameId
        self.role = role
        self.name = name
        self.value = value
        self.description = description
        self.url = url
        self.domId = domId
        self.tagName = tagName
        self.placeholder = placeholder
        self.ignored = ignored
        self.disabled = disabled
        self.focused = focused
        self.settable = settable
        self.checked = checked
        self.expanded = expanded
        self.selected = selected
        self.required = required
        self.readonly = readonly
        self.offscreen = offscreen
        self.bounds = bounds
        self.parentId = parentId
        self.childIds = childIds
        self.labelledByIds = labelledByIds
        self.depth = depth
        self.actions = actions
    }

    private enum CodingKeys: String, CodingKey {
        case nodeId, backendNodeId, backendDOMNodeId, refId, id, targetId, frameId
        case role, name, title, value, description, url, href, domId, tagName, tag, placeholder
        case ignored, disabled, enabled, focused, settable, checked, expanded, selected
        case required, readonly, offscreen, states, bounds, frame, parentId, childIds, labelledByIds
        case depth, actions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId: String? = (try? c.decodeIfPresent(String.self, forKey: .id))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .id)).map(String.init)
        if let s = try? c.decodeIfPresent(String.self, forKey: .nodeId) {
            self.nodeId = s
        } else if let n = try? c.decodeIfPresent(Int.self, forKey: .nodeId) {
            self.nodeId = String(n)
        } else {
            self.nodeId = rawId
        }
        self.backendNodeId = (try? c.decodeIfPresent(Int.self, forKey: .backendNodeId))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .backendDOMNodeId))
        if let explicitRef = try? c.decodeIfPresent(String.self, forKey: .refId), !explicitRef.isEmpty {
            self.refId = explicitRef
        } else if let rawId, rawId.hasPrefix("@b") {
            self.refId = rawId
        } else {
            self.refId = nil
        }
        self.targetId = try? c.decodeIfPresent(String.self, forKey: .targetId)
        self.frameId = try? c.decodeIfPresent(String.self, forKey: .frameId)
        self.role = (try? c.decode(String.self, forKey: .role)) ?? "generic"
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name))
            ?? (try? c.decodeIfPresent(String.self, forKey: .title))
        self.value = try? c.decodeIfPresent(String.self, forKey: .value)
        self.description = try? c.decodeIfPresent(String.self, forKey: .description)
        self.url = (try? c.decodeIfPresent(String.self, forKey: .url))
            ?? (try? c.decodeIfPresent(String.self, forKey: .href))
        self.domId = try? c.decodeIfPresent(String.self, forKey: .domId)
        self.tagName = (try? c.decodeIfPresent(String.self, forKey: .tagName))
            ?? (try? c.decodeIfPresent(String.self, forKey: .tag))
        self.placeholder = try? c.decodeIfPresent(String.self, forKey: .placeholder)
        self.ignored = try? c.decodeIfPresent(Bool.self, forKey: .ignored)
        let stateSet = Set(((try? c.decodeIfPresent([String].self, forKey: .states)) ?? []).map { $0.lowercased() })
        if let dis = try? c.decodeIfPresent(Bool.self, forKey: .disabled) {
            self.disabled = dis
        } else if let en = try? c.decodeIfPresent(Bool.self, forKey: .enabled) {
            self.disabled = !en
        } else if stateSet.contains("disabled") {
            self.disabled = true
        } else {
            self.disabled = nil
        }
        self.focused = (try? c.decodeIfPresent(Bool.self, forKey: .focused)) ?? (stateSet.contains("focused") ? true : nil)
        self.settable = try? c.decodeIfPresent(Bool.self, forKey: .settable)
        if let s = try? c.decodeIfPresent(String.self, forKey: .checked) {
            self.checked = s
        } else if let b = try? c.decodeIfPresent(Bool.self, forKey: .checked) {
            self.checked = b ? "true" : "false"
        } else if stateSet.contains("mixed") {
            self.checked = "mixed"
        } else if stateSet.contains("checked") {
            self.checked = "true"
        } else {
            self.checked = nil
        }
        if let exp = try? c.decodeIfPresent(Bool.self, forKey: .expanded) {
            self.expanded = exp
        } else if stateSet.contains("expanded") {
            self.expanded = true
        } else if stateSet.contains("collapsed") {
            self.expanded = false
        } else {
            self.expanded = nil
        }
        self.selected = (try? c.decodeIfPresent(Bool.self, forKey: .selected)) ?? (stateSet.contains("selected") ? true : nil)
        self.required = (try? c.decodeIfPresent(Bool.self, forKey: .required)) ?? (stateSet.contains("required") ? true : nil)
        self.readonly = (try? c.decodeIfPresent(Bool.self, forKey: .readonly)) ?? (stateSet.contains("readonly") ? true : nil)
        self.offscreen = (try? c.decodeIfPresent(Bool.self, forKey: .offscreen)) ?? (stateSet.contains("offscreen") ? true : nil)
        self.bounds = (try? c.decodeIfPresent(ScreenRect.self, forKey: .bounds))
            ?? (try? c.decodeIfPresent(ScreenRect.self, forKey: .frame))
        if let s = try? c.decodeIfPresent(String.self, forKey: .parentId) {
            self.parentId = s
        } else if let n = try? c.decodeIfPresent(Int.self, forKey: .parentId) {
            self.parentId = String(n)
        } else {
            self.parentId = nil
        }
        if let arr = try? c.decodeIfPresent([String].self, forKey: .childIds) {
            self.childIds = arr
        } else if let arr = try? c.decodeIfPresent([Int].self, forKey: .childIds) {
            self.childIds = arr.map(String.init)
        } else {
            self.childIds = nil
        }
        if let arr = try? c.decodeIfPresent([String].self, forKey: .labelledByIds) {
            self.labelledByIds = arr
        } else if let arr = try? c.decodeIfPresent([Int].self, forKey: .labelledByIds) {
            self.labelledByIds = arr.map(String.init)
        } else {
            self.labelledByIds = nil
        }
        self.depth = try? c.decodeIfPresent(Int.self, forKey: .depth)
        self.actions = try? c.decodeIfPresent([String].self, forKey: .actions)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(nodeId, forKey: .nodeId)
        try c.encodeIfPresent(backendNodeId, forKey: .backendNodeId)
        try c.encodeIfPresent(refId, forKey: .refId)
        try c.encodeIfPresent(targetId, forKey: .targetId)
        try c.encodeIfPresent(frameId, forKey: .frameId)
        try c.encode(role, forKey: .role)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(value, forKey: .value)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encodeIfPresent(domId, forKey: .domId)
        try c.encodeIfPresent(tagName, forKey: .tagName)
        try c.encodeIfPresent(placeholder, forKey: .placeholder)
        try c.encodeIfPresent(ignored, forKey: .ignored)
        try c.encodeIfPresent(disabled, forKey: .disabled)
        try c.encodeIfPresent(focused, forKey: .focused)
        try c.encodeIfPresent(settable, forKey: .settable)
        try c.encodeIfPresent(checked, forKey: .checked)
        try c.encodeIfPresent(expanded, forKey: .expanded)
        try c.encodeIfPresent(selected, forKey: .selected)
        try c.encodeIfPresent(required, forKey: .required)
        try c.encodeIfPresent(readonly, forKey: .readonly)
        try c.encodeIfPresent(offscreen, forKey: .offscreen)
        try c.encodeIfPresent(bounds, forKey: .bounds)
        try c.encodeIfPresent(parentId, forKey: .parentId)
        try c.encodeIfPresent(childIds, forKey: .childIds)
        try c.encodeIfPresent(labelledByIds, forKey: .labelledByIds)
        try c.encodeIfPresent(depth, forKey: .depth)
        try c.encodeIfPresent(actions, forKey: .actions)
    }
}

/// Output of the native Swift `BrowserAXCompactor` (compact plain-text outline or gated incremental diff).
public struct BrowserCompactedAXResult: Codable, Equatable, Sendable {
    public var outline: String
    public var isDiff: Bool
    public var noChanges: Bool
    public var nodeCount: Int
    public var visibleCount: Int
    public var offscreenCount: Int
    public var fullByteCount: Int
    public var emittedByteCount: Int
    public var savedBytes: Int
    public var savedRatio: Double
    public var addedCount: Int
    public var changedCount: Int
    public var removedCount: Int
    public var focusedLine: String?
    public var refToBackendNodeId: [String: Int]

    public init(
        outline: String,
        isDiff: Bool,
        noChanges: Bool = false,
        nodeCount: Int,
        visibleCount: Int,
        offscreenCount: Int,
        fullByteCount: Int,
        emittedByteCount: Int,
        savedBytes: Int,
        savedRatio: Double,
        addedCount: Int = 0,
        changedCount: Int = 0,
        removedCount: Int = 0,
        focusedLine: String? = nil,
        refToBackendNodeId: [String: Int] = [:]
    ) {
        self.outline = outline
        self.isDiff = isDiff
        self.noChanges = noChanges
        self.nodeCount = nodeCount
        self.visibleCount = visibleCount
        self.offscreenCount = offscreenCount
        self.fullByteCount = fullByteCount
        self.emittedByteCount = emittedByteCount
        self.savedBytes = savedBytes
        self.savedRatio = savedRatio
        self.addedCount = addedCount
        self.changedCount = changedCount
        self.removedCount = removedCount
        self.focusedLine = focusedLine
        self.refToBackendNodeId = refToBackendNodeId
    }
}

/// Compound inline extract step descriptor for browser `act` batches.
public struct BrowserExtractStepParams: Codable, Equatable, Sendable {
    public var mode: String
    public var selector: String?
    public var urlFilter: String?
    public var maxChars: Int?
    public var scanHorizontal: Bool?
    public var scanVertical: Bool?
    public var deferSettle: Bool?

    public init(
        mode: String = "text",
        selector: String? = nil,
        urlFilter: String? = nil,
        maxChars: Int? = nil,
        scanHorizontal: Bool? = nil,
        scanVertical: Bool? = nil,
        deferSettle: Bool? = nil
    ) {
        self.mode = mode
        self.selector = selector
        self.urlFilter = urlFilter
        self.maxChars = maxChars
        self.scanHorizontal = scanHorizontal
        self.scanVertical = scanVertical
        self.deferSettle = deferSettle
    }
}
