import Foundation
import Darwin

public enum UseMacDefaults {
    public static let version = "0.11.0"
    public static let buildNumber = "67"
    /// Version of the agent-facing protocol (socket methods and fields, error codes, CLI exit codes, MCP tool
    /// names). Bump it only for a breaking change; additive changes keep it. See docs/COMPATIBILITY.md.
    public static let protocolVersion = 1
    /// The socket methods this build answers, sorted. Derived from `RPCMethod` so it cannot drift.
    public static let protocolCapabilities: [String] = RPCMethod.allCases.map(\.rawValue).sorted()
    public static let applicationSupportFolderName = "UseMac"

    /// Private per-user folder (mode 0700) that holds the default socket, like tmux's `/tmp/tmux-$UID`.
    public static var defaultSocketDirectory: String {
        "/tmp/usemac-\(getuid())"
    }

    public static var defaultSocketPath: String {
        if let env = ProcessInfo.processInfo.environment["USEMAC_SOCKET"], !env.isEmpty {
            return env
        }
        return "\(defaultSocketDirectory)/usemac.sock"
    }

    /// Per-user private directory (inside the user's 0700 temporary directory), never the shared `/tmp`.
    public static let captureDirectory: String = {
        let base = (NSTemporaryDirectory() as NSString).standardizingPath
        return (base as NSString).appendingPathComponent("usemac-captures")
    }()
    public static let defaultExtensionPort: UInt16 = 49222
    public static let defaultAppcastURL = "https://usemac.app/appcast.xml"

    /// Set this to the 32-character Chrome Web Store ID once approved (or via Info.plist key `UseMacChromeExtensionID`).
    public static var chromeWebStoreExtensionId: String? {
        if let env = ProcessInfo.processInfo.environment["USEMAC_CHROME_EXTENSION_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        if let plistId = Bundle.main.object(forInfoDictionaryKey: "UseMacChromeExtensionID") as? String {
            let trimmed = plistId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// The extension's Chrome Web Store page, or nil while no valid store ID (32 letters a–p) is set.
    public static var chromeWebStoreListingURL: URL? {
        guard let id = chromeWebStoreExtensionId?.lowercased(),
              id.unicodeScalars.count == 32,
              id.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 112 }) else {
            return nil
        }
        return URL(string: "https://chromewebstore.google.com/detail/\(id)")
    }
}

public struct ScreenRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public var centerX: Double { x + (width / 2.0) }
    public var centerY: Double { y + (height / 2.0) }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct PermissionStatus: Codable, Equatable, Sendable {
    public var accessibilityGranted: Bool
    public var screenRecordingGranted: Bool

    public init(accessibilityGranted: Bool, screenRecordingGranted: Bool) {
        self.accessibilityGranted = accessibilityGranted
        self.screenRecordingGranted = screenRecordingGranted
    }
}

public enum GovernancePolicy: String, Codable, CaseIterable, Sendable {
    case autonomous
    case readOnly
    case confirmSensitive
    case paused
    /// "Ask": a sensitive step waits for the user to allow it in the HUD (denied when nobody answers in time).
    case ask
}

public struct AppDescriptor: Codable, Equatable, Identifiable, Sendable {
    public var pid: Int32
    public var name: String
    public var bundleId: String?
    public var isActive: Bool
    public var isHidden: Bool
    public var windowTitle: String?
    public var windowBounds: ScreenRect?
    /// CGWindowID of the window UseMac targets for this app (resolved from the AX window). Used to pin the
    /// live preview, screenshots and overlay checks to the exact window instead of guessing by title.
    public var windowId: UInt32?

    public var id: Int32 { pid }

    public init(
        pid: Int32,
        name: String,
        bundleId: String? = nil,
        isActive: Bool = false,
        isHidden: Bool = false,
        windowTitle: String? = nil,
        windowBounds: ScreenRect? = nil,
        windowId: UInt32? = nil
    ) {
        self.pid = pid
        self.name = name
        self.bundleId = bundleId
        self.isActive = isActive
        self.isHidden = isHidden
        self.windowTitle = windowTitle
        self.windowBounds = windowBounds
        self.windowId = windowId
    }
}

public struct ElementNode: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var role: String
    public var title: String?
    public var value: String?
    public var roleDescription: String?
    public var enabled: Bool
    public var focused: Bool
    public var frame: ScreenRect
    public var actions: [String]
    /// True when the element exists but is scrolled out of view (Chrome reports clipped, zero-size bounds).
    /// Acting on it scrolls it into view first with AXScrollToVisible.
    public var offscreen: Bool?

    public init(
        id: String,
        role: String,
        title: String? = nil,
        value: String? = nil,
        roleDescription: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        frame: ScreenRect,
        actions: [String] = [],
        offscreen: Bool? = nil
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.value = value
        self.roleDescription = roleDescription
        self.enabled = enabled
        self.focused = focused
        self.frame = frame
        self.actions = actions
        self.offscreen = offscreen
    }

    private static func shortRole(for role: String) -> String {
        switch role {
        case "AXButton": return "btn"
        case "AXLink": return "link"
        case "AXTextField": return "input"
        case "AXTextArea": return "textarea"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio"
        case "AXPopUpButton", "AXComboBox": return "select"
        case "AXStaticText": return "text"
        case "AXMenuItem": return "menuitem"
        case "AXRow": return "row"
        case "AXTab": return "tab"
        case "AXImage": return "img"
        case "AXHeading": return "heading"
        default:
            if role.hasPrefix("AX"), role.count > 2 {
                return String(role.dropFirst(2)).lowercased()
            }
            return role.lowercased()
        }
    }

    public func compactLine(includeFrames: Bool = false) -> String {
        let mappedRole = Self.shortRole(for: role)
        var parts: [String] = ["\(id) [\(mappedRole)]"]
        if let title, !title.isEmpty {
            parts.append("\"\(title.replacingOccurrences(of: "\n", with: " "))\"")
        }
        if let value, !value.isEmpty {
            let trimmed = value.replacingOccurrences(of: "\n", with: " ")
            let clipped = trimmed.count > 48 ? String(trimmed.prefix(48)) + "..." : trimmed
            parts.append("val=\"\(clipped)\"")
        }
        if focused {
            parts.append("*focused*")
        }
        if !enabled {
            parts.append("(disabled)")
        }
        if offscreen == true {
            parts.append("(offscreen)")
        } else if includeFrames || !id.hasPrefix("@") {
            parts.append("(\(Int(frame.x)),\(Int(frame.y)) \(Int(frame.width))x\(Int(frame.height)))")
        }
        let nonDefaultActions: [String] = {
            guard !actions.isEmpty else { return [] }
            switch mappedRole {
            case "btn", "link", "menuitem", "tab", "checkbox", "radio":
                return actions.filter { $0 != "AXPress" }
            case "input", "textarea":
                if actions.contains("AXSetValue") {
                    return actions.filter { $0 != "AXSetValue" && $0 != "AXConfirm" }
                }
                return actions
            default:
                return actions
            }
        }()
        if !nonDefaultActions.isEmpty {
            parts.append("{\(nonDefaultActions.joined(separator: ","))}")
        }
        return parts.joined(separator: " ")
    }

    public var compactLine: String {
        compactLine(includeFrames: false)
    }
}

public enum ObservationMode: String, Codable, Equatable, Sendable {
    case auto
    case delta
    case interactive
    case full
    case none
}

public struct ElementFilter: Codable, Equatable, Sendable {
    public var role: String?
    public var text: String?
    public var selector: String?
    public var viewportOnly: Bool?

    public init(
        role: String? = nil,
        text: String? = nil,
        selector: String? = nil,
        viewportOnly: Bool? = nil
    ) {
        self.role = role
        self.text = text
        self.selector = selector
        self.viewportOnly = viewportOnly
    }
}

public struct SnapshotDiff: Codable, Equatable, Sendable {
    public var added: [ElementNode]
    public var removedIds: [String]
    public var changed: [ElementNode]
    public var summary: String

    public init(
        added: [ElementNode] = [],
        removedIds: [String] = [],
        changed: [ElementNode] = [],
        summary: String
    ) {
        self.added = added
        self.removedIds = removedIds
        self.changed = changed
        self.summary = summary
    }
}

public struct PageBlockingOverlay: Codable, Equatable, Sendable {
    public var summary: String
    public var closeElementId: String?
    public var closeX: Double?
    public var closeY: Double?
    public var frame: ScreenRect?
    public var blocksScroll: Bool

    public init(
        summary: String,
        closeElementId: String? = nil,
        closeX: Double? = nil,
        closeY: Double? = nil,
        frame: ScreenRect? = nil,
        blocksScroll: Bool = false
    ) {
        self.summary = summary
        self.closeElementId = closeElementId
        self.closeX = closeX
        self.closeY = closeY
        self.frame = frame
        self.blocksScroll = blocksScroll
    }
}

public struct PageState: Codable, Equatable, Sendable {
    public var scrollX: Double
    public var scrollY: Double
    public var scrollHeight: Double
    public var scrollWidth: Double?
    public var viewportWidth: Double
    public var viewportHeight: Double
    public var canScrollDown: Bool
    public var canScrollUp: Bool
    public var canScrollRight: Bool?
    public var canScrollLeft: Bool?
    public var scrollLocked: Bool
    public var blockingOverlay: PageBlockingOverlay?
    public var readableText: String?
    public var tablesMarkdown: String?
    public var scrollableContainers: [String]?
    public var tablesSummary: String?
    public var webMcpTools: [String]?
    public var lastDialog: BrowserDialogInfo?

    public init(
        scrollX: Double = 0,
        scrollY: Double = 0,
        scrollHeight: Double = 0,
        scrollWidth: Double? = nil,
        viewportWidth: Double = 1280,
        viewportHeight: Double = 800,
        canScrollDown: Bool = false,
        canScrollUp: Bool = false,
        canScrollRight: Bool? = nil,
        canScrollLeft: Bool? = nil,
        scrollLocked: Bool = false,
        blockingOverlay: PageBlockingOverlay? = nil,
        readableText: String? = nil,
        tablesMarkdown: String? = nil,
        scrollableContainers: [String]? = nil,
        tablesSummary: String? = nil,
        webMcpTools: [String]? = nil,
        lastDialog: BrowserDialogInfo? = nil
    ) {
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.scrollHeight = scrollHeight
        self.scrollWidth = scrollWidth
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.canScrollDown = canScrollDown
        self.canScrollUp = canScrollUp
        self.canScrollRight = canScrollRight
        self.canScrollLeft = canScrollLeft
        self.scrollLocked = scrollLocked
        self.blockingOverlay = blockingOverlay
        self.readableText = readableText
        self.tablesMarkdown = tablesMarkdown
        self.scrollableContainers = scrollableContainers
        self.tablesSummary = tablesSummary
        self.webMcpTools = webMcpTools
        self.lastDialog = lastDialog
    }
}

public struct BrowserDialogInfo: Codable, Equatable, Sendable {
    public var type: String
    public var message: String
    public var defaultPrompt: String?
    public var accepted: Bool
    public var promptText: String?

    public init(
        type: String,
        message: String,
        defaultPrompt: String? = nil,
        accepted: Bool,
        promptText: String? = nil
    ) {
        self.type = type
        self.message = message
        self.defaultPrompt = defaultPrompt
        self.accepted = accepted
        self.promptText = promptText
    }
}

public struct AgentFeedback: Codable, Equatable, Sendable {
    public var severity: String
    public var trigger: String
    public var diagnosis: String
    public var suggestedAction: String
    public var suggestedX: Double?
    public var suggestedY: Double?
    public var suggestedElementId: String?
    public var source: String
    public var latencyMs: Double

    public init(
        severity: String = "warning",
        trigger: String,
        diagnosis: String,
        suggestedAction: String,
        suggestedX: Double? = nil,
        suggestedY: Double? = nil,
        suggestedElementId: String? = nil,
        source: String,
        latencyMs: Double = 0
    ) {
        self.severity = severity
        self.trigger = trigger
        self.diagnosis = diagnosis
        self.suggestedAction = suggestedAction
        self.suggestedX = suggestedX
        self.suggestedY = suggestedY
        self.suggestedElementId = suggestedElementId
        self.source = source
        self.latencyMs = latencyMs
    }

    public var formattedBanner: String {
        var parts: [String] = [
            String(format: "⚡ UseMac Feedback [%@ via %@, %.0f ms]: %@", severity.uppercased(), source, latencyMs, diagnosis)
        ]
        var actionLine = "  → Suggested recovery: \(suggestedAction)"
        if let el = suggestedElementId {
            actionLine += " [elementId=\(el)]"
        }
        if let x = suggestedX, let y = suggestedY {
            actionLine += String(format: " [click (%.1f, %.1f)]", x, y)
        }
        parts.append(actionLine)
        return parts.joined(separator: "\n")
    }
}

public struct WindowSnapshot: Codable, Equatable, Sendable {
    public var app: AppDescriptor
    public var timestampMs: Int64
    public var latencyMs: Double
    public var fromHotCache: Bool
    public var focusedElementId: String?
    public var elements: [ElementNode]
    public var diff: SnapshotDiff?
    public var screenshotPath: String?
    public var pageState: PageState?
    public var agentFeedback: AgentFeedback?
    public var offscreenCount: Int?

    public init(
        app: AppDescriptor,
        timestampMs: Int64,
        latencyMs: Double,
        fromHotCache: Bool = false,
        focusedElementId: String? = nil,
        elements: [ElementNode] = [],
        diff: SnapshotDiff? = nil,
        screenshotPath: String? = nil,
        pageState: PageState? = nil,
        agentFeedback: AgentFeedback? = nil,
        offscreenCount: Int? = nil
    ) {
        self.app = app
        self.timestampMs = timestampMs
        self.latencyMs = latencyMs
        self.fromHotCache = fromHotCache
        self.focusedElementId = focusedElementId
        self.elements = elements
        self.diff = diff
        self.screenshotPath = screenshotPath
        self.pageState = pageState
        self.agentFeedback = agentFeedback
        self.offscreenCount = offscreenCount
    }

    public func formattedCompactSummary(
        maxElements: Int = 250,
        returnDiffOnly: Bool = false,
        includeFrames: Bool = false,
        includeLatency: Bool = false
    ) -> String {
        var lines: [String] = []
        let titlePart = app.windowTitle.map { " — \($0)" } ?? ""
        lines.append("App: \(app.name) (pid \(app.pid))\(titlePart)")
        if includeLatency {
            let cacheTag = fromHotCache ? "hot-cache" : "live-ax"
            lines.append(String(format: "Latency: %.2f ms [%@] | Elements: %d", latencyMs, cacheTag, elements.count))
        }
        if let focusedElementId {
            lines.append("Focused: \(focusedElementId)")
        }
        if let screenshotPath {
            lines.append("Screenshot: \(screenshotPath)")
        }
        if let page = pageState {
            let lockTag = page.scrollLocked ? " [SCROLL LOCKED]" : ""
            var horizPart = ""
            if let sw = page.scrollWidth, sw > page.viewportWidth + 8 {
                horizPart = String(
                    format: ", x=%.0f/%.0f, canRight=%@",
                    page.scrollX,
                    sw,
                    (page.canScrollRight ?? false) ? "yes" : "no"
                )
            }
            lines.append(String(
                format: "Scroll: y=%.0f/%.0f%@ (viewport %.0fx%.0f, canDown=%@, canUp=%@)%@",
                page.scrollY,
                page.scrollHeight,
                horizPart,
                page.viewportWidth,
                page.viewportHeight,
                page.canScrollDown ? "yes" : "no",
                page.canScrollUp ? "yes" : "no",
                lockTag
            ))
            if let containers = page.scrollableContainers, !containers.isEmpty {
                lines.append("ScrollContainers: " + containers.prefix(4).joined(separator: " ; "))
            }
            if let overlay = page.blockingOverlay {
                var closeHint = ""
                if let cid = overlay.closeElementId {
                    closeHint = " | close=\(cid)"
                }
                if let cx = overlay.closeX, let cy = overlay.closeY {
                    closeHint += String(format: " (%.0f,%.0f)", cx, cy)
                }
                lines.append("BlockingOverlay: \"\(overlay.summary)\"\(closeHint)")
            }
            if let tablesSummary = page.tablesSummary, !tablesSummary.isEmpty {
                lines.append("Tables: \(tablesSummary)")
            }
            if let webMcpTools = page.webMcpTools, !webMcpTools.isEmpty {
                lines.append("WebMCP: \(webMcpTools.joined(separator: ", "))")
            }
            if let dialog = page.lastDialog {
                let outcome = dialog.accepted ? "accepted" : "dismissed"
                lines.append("Dialog: [\(dialog.type)] \"\(dialog.message)\" (\(outcome))")
            }
        }
        if let offscreenCount, offscreenCount > 0 {
            lines.append("Offscreen: \(offscreenCount) elements")
        }
        if let feedback = agentFeedback {
            lines.append(feedback.formattedBanner)
        }
        if let diff {
            lines.append("Diff: \(diff.summary)")
        }
        if returnDiffOnly, let diff {
            lines.append("---")
            for node in diff.added {
                lines.append("+ \(node.compactLine(includeFrames: includeFrames))")
            }
            for node in diff.changed {
                lines.append("~ \(node.compactLine(includeFrames: includeFrames))")
            }
            if !diff.removedIds.isEmpty {
                lines.append("- \(diff.removedIds.joined(separator: ", "))")
            }
            return lines.joined(separator: "\n")
        }
        lines.append("---")
        let visible = elements.filter { $0.offscreen != true }
        let offscreen = elements.filter { $0.offscreen == true }
        let ordered = visible + offscreen
        for node in ordered.prefix(maxElements) {
            lines.append(node.compactLine(includeFrames: includeFrames))
        }
        if ordered.count > maxElements {
            lines.append("... (\(ordered.count - maxElements) more elements omitted)")
        }
        if let tables = pageState?.tablesMarkdown, !tables.isEmpty {
            lines.append("--- TABLES / DATA GRIDS ---")
            lines.append(tables)
        }
        if let text = pageState?.readableText, !text.isEmpty {
            lines.append("--- READABLE TEXT ---")
            lines.append(text)
        }
        return lines.joined(separator: "\n")
    }
}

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
        overwrite: Bool? = nil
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
    public var resolvedElementId: String?
    /// True when an `optional` step did not match or was skipped without failing the batch.
    public var skipped: Bool?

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
        skipped: Bool? = nil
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
        dialogs: [BrowserDialogInfo]? = nil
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
    }
}

public struct ScreenshotRequest: Codable, Equatable, Sendable {
    public var app: String?
    public var maxDimension: Int
    public var quality: Double
    public var includeBase64: Bool
    public var diffCrop: Bool?
    public var region: ScreenRect?

    public init(
        app: String? = nil,
        maxDimension: Int = 1280,
        quality: Double = 0.78,
        includeBase64: Bool = false,
        diffCrop: Bool? = nil,
        region: ScreenRect? = nil
    ) {
        self.app = app
        self.maxDimension = maxDimension
        self.quality = quality
        self.includeBase64 = includeBase64
        self.diffCrop = diffCrop
        self.region = region
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.app = try c.decodeIfPresent(String.self, forKey: .app)
        self.maxDimension = try c.decodeIfPresent(Int.self, forKey: .maxDimension) ?? 1280
        self.quality = try c.decodeIfPresent(Double.self, forKey: .quality) ?? 0.78
        self.includeBase64 = try c.decodeIfPresent(Bool.self, forKey: .includeBase64) ?? false
        self.diffCrop = try c.decodeIfPresent(Bool.self, forKey: .diffCrop)
        self.region = try c.decodeIfPresent(ScreenRect.self, forKey: .region)
    }
}

public struct ScreenshotResult: Codable, Equatable, Sendable {
    public var path: String
    public var mimeType: String
    public var width: Int
    public var height: Int
    public var byteCount: Int
    public var latencyMs: Double
    public var base64Data: String?
    /// Browser screenshots only: true when the image doesn't show all of it. An element bigger than the tab's
    /// viewport shows the part on screen, from its top-left corner; a full page stops at 16384 CSS px (or 40
    /// captures, or 12 s). Absent otherwise.
    public var truncated: Bool?

    public init(
        path: String,
        mimeType: String = "image/jpeg",
        width: Int,
        height: Int,
        byteCount: Int,
        latencyMs: Double,
        base64Data: String? = nil,
        truncated: Bool? = nil
    ) {
        self.path = path
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.latencyMs = latencyMs
        self.base64Data = base64Data
        self.truncated = truncated
    }

    /// The line the MCP tool and the CLI print for a truncated browser screenshot of an element or a full page.
    public static func truncatedNote(element: Bool) -> String {
        element
            ? "Truncated: the element doesn't fit in the tab's viewport, so the image shows only the part on screen, from its top-left corner."
            : "Truncated: the page is longer than a full-page screenshot covers (16384 CSS px, 40 captures or 12 s), so the image shows only its top part."
    }
}

public struct TelemetrySummary: Codable, Equatable, Sendable {
    public var uptimeSeconds: Double
    public var totalRequests: Int
    public var totalActions: Int
    public var lastObserveLatencyMs: Double
    public var avgObserveLatencyMs: Double
    public var hotCacheHits: Int
    public var activeClients: Int

    public init(
        uptimeSeconds: Double = 0,
        totalRequests: Int = 0,
        totalActions: Int = 0,
        lastObserveLatencyMs: Double = 0,
        avgObserveLatencyMs: Double = 0,
        hotCacheHits: Int = 0,
        activeClients: Int = 0
    ) {
        self.uptimeSeconds = uptimeSeconds
        self.totalRequests = totalRequests
        self.totalActions = totalActions
        self.lastObserveLatencyMs = lastObserveLatencyMs
        self.avgObserveLatencyMs = avgObserveLatencyMs
        self.hotCacheHits = hotCacheHits
        self.activeClients = activeClients
    }
}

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
        browserBundleId: String? = nil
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
    public var dialogAction: String?
    public var dialogPromptText: String?

    public init(
        url: String,
        profile: String? = nil,
        tabId: Int? = nil,
        newTab: Bool? = nil,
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
        dialogPromptText: String? = nil
    ) {
        self.url = url
        self.profile = profile
        self.tabId = tabId
        self.newTab = newTab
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
        frameIndex: Int? = nil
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

public struct VisionStatus: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var state: String
    public var modelId: String
    public var backend: String
    public var ocrAvailable: Bool
    public var runtimeInstalled: Bool
    public var modelDownloaded: Bool
    public var workerRunning: Bool
    public var installProgress: String?
    public var lastError: String?

    public init(
        enabled: Bool = true,
        state: String = "ready",
        modelId: String = "apple-vision-ocr",
        backend: String = "apple-vision-ocr",
        ocrAvailable: Bool = true,
        runtimeInstalled: Bool = false,
        modelDownloaded: Bool = false,
        workerRunning: Bool = false,
        installProgress: String? = nil,
        lastError: String? = nil
    ) {
        self.enabled = enabled
        self.state = state
        self.modelId = modelId
        self.backend = backend
        self.ocrAvailable = ocrAvailable
        self.runtimeInstalled = runtimeInstalled
        self.modelDownloaded = modelDownloaded
        self.workerRunning = workerRunning
        self.installProgress = installProgress
        self.lastError = lastError
    }
}

public struct VisionQueryParams: Codable, Equatable, Sendable {
    public var mode: String
    public var query: String?
    public var profile: String?
    public var tabId: Int?
    public var app: String?
    public var imagePath: String?
    public var selector: String?
    public var elementId: String?

    public init(
        mode: String = "ask",
        query: String? = nil,
        profile: String? = nil,
        tabId: Int? = nil,
        app: String? = nil,
        imagePath: String? = nil,
        selector: String? = nil,
        elementId: String? = nil
    ) {
        self.mode = mode
        self.query = query
        self.profile = profile
        self.tabId = tabId
        self.app = app
        self.imagePath = imagePath
        self.selector = selector
        self.elementId = elementId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "ask"
        self.query = try c.decodeIfPresent(String.self, forKey: .query)
        self.profile = try c.decodeIfPresent(String.self, forKey: .profile)
        self.tabId = try c.decodeIfPresent(Int.self, forKey: .tabId)
        self.app = try c.decodeIfPresent(String.self, forKey: .app)
        self.imagePath = try c.decodeIfPresent(String.self, forKey: .imagePath)
        self.selector = try c.decodeIfPresent(String.self, forKey: .selector)
        self.elementId = try c.decodeIfPresent(String.self, forKey: .elementId)
    }
}

public struct VisionDetection: Codable, Equatable, Sendable {
    public var label: String
    public var x: Double
    public var y: Double
    public var frame: ScreenRect?
    public var confidence: Double
    public var source: String

    public init(
        label: String,
        x: Double,
        y: Double,
        frame: ScreenRect? = nil,
        confidence: Double = 1.0,
        source: String
    ) {
        self.label = label
        self.x = x
        self.y = y
        self.frame = frame
        self.confidence = confidence
        self.source = source
    }
}

public struct VisionQueryResult: Codable, Equatable, Sendable {
    public var mode: String
    public var backend: String
    public var modelId: String?
    public var latencyMs: Double
    public var answer: String
    public var verified: Bool?
    public var x: Double?
    public var y: Double?
    public var frame: ScreenRect?
    public var blockingDetected: Bool
    public var detections: [VisionDetection]
    public var imagePath: String?

    public init(
        mode: String,
        backend: String,
        modelId: String? = nil,
        latencyMs: Double,
        answer: String,
        verified: Bool? = nil,
        x: Double? = nil,
        y: Double? = nil,
        frame: ScreenRect? = nil,
        blockingDetected: Bool = false,
        detections: [VisionDetection] = [],
        imagePath: String? = nil
    ) {
        self.mode = mode
        self.backend = backend
        self.modelId = modelId
        self.latencyMs = latencyMs
        self.answer = answer
        self.verified = verified
        self.x = x
        self.y = y
        self.frame = frame
        self.blockingDetected = blockingDetected
        self.detections = detections
        self.imagePath = imagePath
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
        dialogPromptText: String? = nil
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

public struct DaemonStatus: Codable, Equatable, Sendable {
    public var version: String
    /// nil when an older daemon, from before protocol versions, wrote this status.
    public var protocolVersion: Int?
    /// The socket methods the daemon answers, sorted; nil from an older daemon.
    public var capabilities: [String]?
    public var pid: Int32
    public var socketPath: String
    public var policy: GovernancePolicy
    public var killSwitchTripped: Bool
    public var permissions: PermissionStatus
    public var pairedApp: AppDescriptor?
    public var frontmostApp: AppDescriptor?
    public var telemetry: TelemetrySummary
    public var browserProfiles: [BrowserProfileStatus]
    /// The Mac's screen is locked: real input and foreground bursts fail with `SCREEN_LOCKED`.
    public var screenLocked: Bool

    public init(
        version: String = UseMacDefaults.version,
        protocolVersion: Int? = UseMacDefaults.protocolVersion,
        capabilities: [String]? = UseMacDefaults.protocolCapabilities,
        pid: Int32,
        socketPath: String,
        policy: GovernancePolicy,
        killSwitchTripped: Bool,
        permissions: PermissionStatus,
        pairedApp: AppDescriptor? = nil,
        frontmostApp: AppDescriptor? = nil,
        telemetry: TelemetrySummary,
        browserProfiles: [BrowserProfileStatus] = [],
        screenLocked: Bool = false
    ) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.pid = pid
        self.socketPath = socketPath
        self.policy = policy
        self.killSwitchTripped = killSwitchTripped
        self.permissions = permissions
        self.pairedApp = pairedApp
        self.frontmostApp = frontmostApp
        self.telemetry = telemetry
        self.browserProfiles = browserProfiles
        self.screenLocked = screenLocked
    }

    /// Status from an older daemon has no `protocolVersion`, `capabilities` or `screenLocked`: the first two
    /// decode as nil and the last as not locked.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decode(String.self, forKey: .version)
        self.protocolVersion = try c.decodeIfPresent(Int.self, forKey: .protocolVersion)
        self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities)
        self.pid = try c.decode(Int32.self, forKey: .pid)
        self.socketPath = try c.decode(String.self, forKey: .socketPath)
        self.policy = try c.decode(GovernancePolicy.self, forKey: .policy)
        self.killSwitchTripped = try c.decode(Bool.self, forKey: .killSwitchTripped)
        self.permissions = try c.decode(PermissionStatus.self, forKey: .permissions)
        self.pairedApp = try c.decodeIfPresent(AppDescriptor.self, forKey: .pairedApp)
        self.frontmostApp = try c.decodeIfPresent(AppDescriptor.self, forKey: .frontmostApp)
        self.telemetry = try c.decode(TelemetrySummary.self, forKey: .telemetry)
        self.browserProfiles = try c.decode([BrowserProfileStatus].self, forKey: .browserProfiles)
        self.screenLocked = try c.decodeIfPresent(Bool.self, forKey: .screenLocked) ?? false
    }
}

extension DaemonStatus {
    /// "Protocol: 1 | 29 socket methods", for the CLI and MCP status text. The method names themselves are only
    /// in the structured result (`capabilities`), to keep what agents read short.
    public var protocolSummaryLine: String {
        let version = protocolVersion.map { "\($0)" } ?? "unknown (older daemon)"
        let methods = capabilities.map { " | \($0.count) socket methods" } ?? ""
        return "Protocol: \(version)\(methods)"
    }

    /// One line when the daemon's protocol version differs from the client's, saying which side is older;
    /// nil when they match. A status without `protocolVersion` comes from a daemon older than protocol 1.
    public func protocolMismatchNote(clientProtocolVersion: Int = UseMacDefaults.protocolVersion) -> String? {
        let daemonVersion = protocolVersion ?? 0
        guard daemonVersion != clientProtocolVersion else { return nil }
        if daemonVersion < clientProtocolVersion {
            let reported = protocolVersion.map { "speaks protocol \($0)" } ?? "reports no protocol version"
            return "Protocol mismatch: the daemon is older (it \(reported), this CLI speaks protocol \(clientProtocolVersion)). Update or restart UseMac."
        }
        return "Protocol mismatch: this CLI is older (it speaks protocol \(clientProtocolVersion), the daemon speaks protocol \(daemonVersion)). Use the usemac CLI that ships with UseMac.app."
    }
}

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
    case pulsePoint(x: Double, y: Double, label: String?, pid: Int32? = nil, windowId: UInt32? = nil)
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
