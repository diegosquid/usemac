import Foundation

public enum ActionStepType: String, Codable, Sendable {
    case target
    case openURL
    case navigate
    case click
    case doubleClick
    case rightClick
    case hover
    case setValue
    case type
    case pressKey
    case scroll
    case focus
    case wait
    case uploadFile
    /// Scrolls the element into view with AXScrollToVisible (background-safe, no events).
    case scrollIntoView
    /// Performs a named accessibility action (`actionName`, e.g. "AXOpen", "AXShowMenu", "AXIncrement").
    case axAction
    /// Waits until an element matching `match` (or `elementId`) appears, or disappears with `gone: true`.
    case waitFor
    case waitForHuman
    /// Declarative assertion against page/window text, URL, title or element presence.
    case assert
    /// Repeatedly scrolls until a target element or expected text appears (bounded by `maxScrolls`).
    case scrollUntil
    /// Declarative multi-field form fill (`fields`) with optional submit (`submitMatch` / `submitSelector`).
    case fillForm
    /// Invokes a native app menu bar item by `menuPath` (e.g. `["File", "Save"]`).
    case menuAction
    /// Drags from the source target (`elementId`, `selector`, `match`, or `x`/`y`) to `toElementId`/`toSelector`/`toMatch`/`toX`,`toY`.
    case drag
    /// Saves/exports a file in a native `NSSavePanel` to `files: [destPath]` (`overwrite` defaults to false).
    case saveFile
    /// Extracts structured content (`text`, `tables`, `kpis`, `network`, `auto`, `console`) inline inside a browser `act` batch.
    case extract
}

public struct FormFieldEntry: Codable, Equatable, Sendable {
    public var elementId: String?
    public var selector: String?
    public var match: ElementMatch?
    public var label: String?
    public var value: String?
    public var checked: Bool?

    public init(
        elementId: String? = nil,
        selector: String? = nil,
        match: ElementMatch? = nil,
        label: String? = nil,
        value: String? = nil,
        checked: Bool? = nil
    ) {
        self.elementId = elementId
        self.selector = selector
        self.match = match
        self.label = label
        self.value = value
        self.checked = checked
    }
}

/// Describes an element by what it is instead of by a snapshot id. Resolved when the step runs, so it
/// never points at a stale element. Text comparisons are case- and diacritic-insensitive.
public struct ElementMatch: Codable, Equatable, Sendable {
    /// AX role, e.g. "AXButton", "AXTextField", "AXCheckBox". Optional.
    public var role: String?
    /// Matches the element title or description.
    public var title: String?
    /// Matches the element value.
    public var value: String?
    /// Matches title, description or value.
    public var text: String?
    /// When true, text must be equal instead of contained. Default false.
    public var exact: Bool?
    /// Zero-based index among the matches, in tree order. Default 0.
    public var index: Int?

    public init(
        role: String? = nil,
        title: String? = nil,
        value: String? = nil,
        text: String? = nil,
        exact: Bool? = nil,
        index: Int? = nil
    ) {
        self.role = role
        self.title = title
        self.value = value
        self.text = text
        self.exact = exact
        self.index = index
    }

    public var isEmpty: Bool {
        role == nil && title == nil && value == nil && text == nil
    }
}

public struct ActionStep: Codable, Equatable, Sendable {
    public var action: ActionStepType
    public var app: String?
    public var elementId: String?
    public var selector: String?
    public var x: Double?
    public var y: Double?
    public var text: String?
    public var files: [String]?
    public var key: String?
    public var modifiers: [String]?
    public var deltaX: Double?
    public var deltaY: Double?
    public var durationMs: Int?
    public var preferBackground: Bool?
    public var restoreCursor: Bool?
    public var url: String?
    public var newTab: Bool?
    /// Semantic target resolved at execution time (alternative to `elementId`).
    public var match: ElementMatch?
    /// Accessibility action name for `axAction` (e.g. "AXOpen").
    public var actionName: String?
    /// Timeout for `waitFor` (default 5000 ms, max 30000 ms).
    public var timeoutMs: Int?
    /// For `waitFor`: wait until the element disappears instead of appears.
    public var gone: Bool?
    /// When true, step failure is recorded as skipped/non-fatal without stopping the batch.
    public var optional: Bool?
    /// Declarative fields for `fillForm`.
    public var fields: [FormFieldEntry]?
    /// Optional submit button matcher for `fillForm`.
    public var submitMatch: ElementMatch?
    /// Optional submit CSS selector for `fillForm` (browser).
    public var submitSelector: String?
    /// Maximum scroll iterations for `scrollUntil`.
    public var maxScrolls: Int?
    /// Menu bar path for `menuAction` (e.g. `["File", "Export"]`).
    public var menuPath: [String]?
    /// Expected visible text for `assert` or `scrollUntil`.
    public var expectText: String?
    /// Text that must NOT be visible for `assert`.
    public var expectNotText: String?
    /// Expected URL substring for `assert`.
    public var expectUrl: String?
    /// Expected window/page title substring for `assert`.
    public var expectTitle: String?
    /// Destination element id for `drag`.
    public var toElementId: String?
    /// Destination CSS selector for `drag` (browser).
    public var toSelector: String?
    /// Destination semantic match for `drag`.
    public var toMatch: ElementMatch?
    /// Destination X coordinate for `drag`.
    public var toX: Double?
    /// Destination Y coordinate for `drag`.
    public var toY: Double?
    /// For `saveFile`: allow replacing an existing destination file (default false).
    public var overwrite: Bool?
    /// For browser compound `extract` step: `text`, `tables`, `kpis`, `network`, `auto`, or `console`.
    public var mode: String?
    /// For browser compound `extract` step (`network`/`console`): URL/content substring filter.
    public var urlFilter: String?
    /// For browser compound `extract` step (`console`): minimum console level.
    public var level: String?
    /// For browser compound `extract` step: character budget cap.
    public var maxChars: Int?
    /// For browser compound `extract` step (`tables`): horizontal virtualized table scan.
    public var scanHorizontal: Bool?
    /// For browser compound `extract` step (`tables`): vertical virtualized table scan.
    public var scanVertical: Bool?
    /// Optional per-step override to defer post-step settle waits until a read/verify step or batch end.
    public var deferSettle: Bool?

    public init(
        action: ActionStepType,
        app: String? = nil,
        elementId: String? = nil,
        selector: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        text: String? = nil,
        files: [String]? = nil,
        key: String? = nil,
        modifiers: [String]? = nil,
        deltaX: Double? = nil,
        deltaY: Double? = nil,
        durationMs: Int? = nil,
        preferBackground: Bool? = true,
        restoreCursor: Bool? = true,
        url: String? = nil,
        newTab: Bool? = nil,
        match: ElementMatch? = nil,
        actionName: String? = nil,
        timeoutMs: Int? = nil,
        gone: Bool? = nil,
        optional: Bool? = nil,
        fields: [FormFieldEntry]? = nil,
        submitMatch: ElementMatch? = nil,
        submitSelector: String? = nil,
        maxScrolls: Int? = nil,
        menuPath: [String]? = nil,
        expectText: String? = nil,
        expectNotText: String? = nil,
        expectUrl: String? = nil,
        expectTitle: String? = nil,
        toElementId: String? = nil,
        toSelector: String? = nil,
        toMatch: ElementMatch? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        overwrite: Bool? = nil,
        mode: String? = nil,
        urlFilter: String? = nil,
        level: String? = nil,
        maxChars: Int? = nil,
        scanHorizontal: Bool? = nil,
        scanVertical: Bool? = nil,
        deferSettle: Bool? = nil
    ) {
        self.action = action
        self.app = app
        self.elementId = elementId
        self.selector = selector
        self.x = x
        self.y = y
        self.text = text
        self.files = files
        self.key = key
        self.modifiers = modifiers
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.durationMs = durationMs
        self.preferBackground = preferBackground
        self.restoreCursor = restoreCursor
        self.url = url
        self.newTab = newTab
        self.match = match
        self.actionName = actionName
        self.timeoutMs = timeoutMs
        self.gone = gone
        self.optional = optional
        self.fields = fields
        self.submitMatch = submitMatch
        self.submitSelector = submitSelector
        self.maxScrolls = maxScrolls
        self.menuPath = menuPath
        self.expectText = expectText
        self.expectNotText = expectNotText
        self.expectUrl = expectUrl
        self.expectTitle = expectTitle
        self.toElementId = toElementId
        self.toSelector = toSelector
        self.toMatch = toMatch
        self.toX = toX
        self.toY = toY
        self.overwrite = overwrite
        self.mode = mode
        self.urlFilter = urlFilter
        self.level = level
        self.maxChars = maxChars
        self.scanHorizontal = scanHorizontal
        self.scanVertical = scanVertical
        self.deferSettle = deferSettle
    }
}

/// Whether UseMac saw the step change anything.
public enum ActionEffect: String, Codable, Sendable {
    /// The app reported a change (AX notification, value, focus, selection or position change).
    case changed
    /// Nothing observable changed within the check window. The step may have had no effect.
    case none
    /// Not checked (waits, reads, or steps whose effect cannot be observed).
    case unverified
}

public struct ActionStepResult: Codable, Equatable, Sendable {
    public var index: Int
    public var action: ActionStepType
    public var success: Bool
    public var mechanism: String
    public var latencyMs: Double
    public var message: String?
    public var scrollDeltaX: Double?
    public var scrollDeltaY: Double?
    public var visualChangePercent: Double?
    public var blockedWarning: String?
    public var downloadPath: String?
    /// Machine-readable failure code (e.g. TARGET_NOT_FRONTMOST, STALE_SNAPSHOT, ELEMENT_NOT_FOUND).
    public var errorCode: String?
    /// Whether UseMac observed an effect. `none` means the step reported ok but nothing changed.
    public var effect: ActionEffect?
    /// Non-fatal problem the agent should read (e.g. "no visible effect", "AX path failed, used HID").
    public var warning: String?
    /// Element id the step resolved to (useful with `match`).
    public var resolvedSemanticTarget: ResolvedSemanticTarget?
    public var resolvedElementId: String?
    /// True when an `optional` step did not match or was skipped without failing the batch.
    public var skipped: Bool?
    /// Inline extraction payload returned by a browser compound `extract` step.
    public var extractResult: BrowserExtractResult?

    public init(
        index: Int,
        action: ActionStepType,
        success: Bool,
        mechanism: String,
        latencyMs: Double,
        message: String? = nil,
        scrollDeltaX: Double? = nil,
        scrollDeltaY: Double? = nil,
        visualChangePercent: Double? = nil,
        blockedWarning: String? = nil,
        downloadPath: String? = nil,
        errorCode: String? = nil,
        effect: ActionEffect? = nil,
        warning: String? = nil,
        resolvedElementId: String? = nil,
        skipped: Bool? = nil,
        resolvedSemanticTarget: ResolvedSemanticTarget? = nil,
        extractResult: BrowserExtractResult? = nil
    ) {
        self.index = index
        self.action = action
        self.success = success
        self.mechanism = mechanism
        self.latencyMs = latencyMs
        self.message = message
        self.scrollDeltaX = scrollDeltaX
        self.scrollDeltaY = scrollDeltaY
        self.visualChangePercent = visualChangePercent
        self.blockedWarning = blockedWarning
        self.downloadPath = downloadPath
        self.errorCode = errorCode
        self.effect = effect
        self.warning = warning
        self.resolvedElementId = resolvedElementId
        self.skipped = skipped
        self.resolvedSemanticTarget = resolvedSemanticTarget
        self.extractResult = extractResult
    }
}

public struct BatchActionRequest: Codable, Equatable, Sendable {
    public var app: String?
    public var steps: [ActionStep]
    public var stopOnError: Bool
    public var returnObservation: Bool
    public var returnDiffOnly: Bool
    public var includeScreenshot: Bool
    /// Precondition: the target window title must contain this text (digits ignored), or the batch fails
    /// with STALE_SNAPSHOT before any step runs.
    public var expectWindowTitle: String?
    /// Skip the automatic check that the window still shows what the last observe saw. Default false.
    public var allowStaleSnapshot: Bool?
    /// Foreground burst: bring the target app to the front, run the steps with real input, then give focus
    /// back to the app that was in front. Refused with USER_ACTIVE if the user used the keyboard or mouse
    /// in the last 1.5 s. Default false.
    public var foreground: Bool?
    /// Act in the app window whose title contains this text (see ObserveParams.window). Omit to use the
    /// window of the last observe.
    public var window: String?
    public var observationMode: ObservationMode?
    public var maxElements: Int?
    public var includeText: Bool?
    public var includeTables: Bool?
    public var diffCrop: Bool?
    public var verify: String?
    public var foregroundFallback: Bool?
    public var waitForIdleMs: Int?
    public var waitForLeaseMs: Int?
    public var returnImageContent: Bool?

    public init(
        app: String? = nil,
        steps: [ActionStep],
        stopOnError: Bool = true,
        returnObservation: Bool = true,
        returnDiffOnly: Bool = false,
        includeScreenshot: Bool = false,
        expectWindowTitle: String? = nil,
        allowStaleSnapshot: Bool? = nil,
        foreground: Bool? = nil,
        window: String? = nil,
        observationMode: ObservationMode? = nil,
        maxElements: Int? = nil,
        includeText: Bool? = nil,
        includeTables: Bool? = nil,
        diffCrop: Bool? = nil,
        verify: String? = nil,
        foregroundFallback: Bool? = nil,
        waitForIdleMs: Int? = nil,
        waitForLeaseMs: Int? = nil,
        returnImageContent: Bool? = nil
    ) {
        self.app = app
        self.steps = steps
        self.stopOnError = stopOnError
        self.returnObservation = returnObservation
        self.returnDiffOnly = returnDiffOnly
        self.includeScreenshot = includeScreenshot
        self.expectWindowTitle = expectWindowTitle
        self.allowStaleSnapshot = allowStaleSnapshot
        self.foreground = foreground
        self.window = window
        self.observationMode = observationMode
        self.maxElements = maxElements
        self.includeText = includeText
        self.includeTables = includeTables
        self.diffCrop = diffCrop
        self.verify = verify
        self.foregroundFallback = foregroundFallback
        self.waitForIdleMs = waitForIdleMs
        self.waitForLeaseMs = waitForLeaseMs
        self.returnImageContent = returnImageContent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.app = try c.decodeIfPresent(String.self, forKey: .app)
        self.steps = try c.decode([ActionStep].self, forKey: .steps)
        self.stopOnError = try c.decodeIfPresent(Bool.self, forKey: .stopOnError) ?? true
        self.returnObservation = try c.decodeIfPresent(Bool.self, forKey: .returnObservation) ?? true
        self.returnDiffOnly = try c.decodeIfPresent(Bool.self, forKey: .returnDiffOnly) ?? false
        self.includeScreenshot = try c.decodeIfPresent(Bool.self, forKey: .includeScreenshot) ?? false
        self.expectWindowTitle = try c.decodeIfPresent(String.self, forKey: .expectWindowTitle)
        self.allowStaleSnapshot = try c.decodeIfPresent(Bool.self, forKey: .allowStaleSnapshot)
        self.foreground = try c.decodeIfPresent(Bool.self, forKey: .foreground)
        self.window = try c.decodeIfPresent(String.self, forKey: .window)
        self.observationMode = try c.decodeIfPresent(ObservationMode.self, forKey: .observationMode)
        self.maxElements = try c.decodeIfPresent(Int.self, forKey: .maxElements)
        self.includeText = try c.decodeIfPresent(Bool.self, forKey: .includeText)
        self.includeTables = try c.decodeIfPresent(Bool.self, forKey: .includeTables)
        self.diffCrop = try c.decodeIfPresent(Bool.self, forKey: .diffCrop)
        self.verify = try c.decodeIfPresent(String.self, forKey: .verify)
        self.foregroundFallback = try c.decodeIfPresent(Bool.self, forKey: .foregroundFallback)
        self.waitForIdleMs = try c.decodeIfPresent(Int.self, forKey: .waitForIdleMs)
        self.waitForLeaseMs = try c.decodeIfPresent(Int.self, forKey: .waitForLeaseMs)
        self.returnImageContent = try c.decodeIfPresent(Bool.self, forKey: .returnImageContent)
    }
}

public struct BatchActionResult: Codable, Equatable, Sendable {
    public var success: Bool
    public var totalLatencyMs: Double
    public var stepResults: [ActionStepResult]
    public var observation: WindowSnapshot?
    public var agentFeedback: AgentFeedback?
    public var visualVerification: VisionQueryResult?
    public var screenshot: ScreenshotResult?
    public var consoleErrors: [String]?
    public var networkErrors: [String]?
    public var dirtyRect: ScreenRect?
    public var visualDeltaOCR: String?
    public var dialogs: [BrowserDialogInfo]?

    public init(
        success: Bool,
        totalLatencyMs: Double,
        stepResults: [ActionStepResult],
        observation: WindowSnapshot? = nil,
        agentFeedback: AgentFeedback? = nil,
        visualVerification: VisionQueryResult? = nil,
        screenshot: ScreenshotResult? = nil,
        networkErrors: [String]? = nil,
        dirtyRect: ScreenRect? = nil,
        visualDeltaOCR: String? = nil,
        dialogs: [BrowserDialogInfo]? = nil,
        consoleErrors: [String]? = nil
    ) {
        self.success = success
        self.totalLatencyMs = totalLatencyMs
        self.stepResults = stepResults
        self.observation = observation
        self.agentFeedback = agentFeedback
        self.visualVerification = visualVerification
        self.screenshot = screenshot
        self.networkErrors = networkErrors
        self.dirtyRect = dirtyRect
        self.visualDeltaOCR = visualDeltaOCR
        self.dialogs = dialogs
        self.consoleErrors = consoleErrors
    }
}
