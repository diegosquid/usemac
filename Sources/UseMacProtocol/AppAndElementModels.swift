import Foundation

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
    /// Optional CDP DOM backendNodeId for direct backend-node targeting in Chrome.
    public var backendNodeId: Int?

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
        offscreen: Bool? = nil,
        backendNodeId: Int? = nil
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
        self.backendNodeId = backendNodeId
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
    /// Optional pre-compacted accessibility tree outline (e.g. from BrowserAXCompactor) for token-lean rendering.
    public var axOutline: String?
    /// True when `axOutline` is an incremental diff (e.g. from `BrowserAXCompactor` with `isDiff == true`).
    public var axOutlineIsDiff: Bool?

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
        offscreenCount: Int? = nil,
        axOutline: String? = nil,
        axOutlineIsDiff: Bool? = nil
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
        self.axOutline = axOutline
        self.axOutlineIsDiff = axOutlineIsDiff
    }

    private var isAxOutlineDiff: Bool {
        if axOutlineIsDiff == true { return true }
        if axOutlineIsDiff == false { return false }
        guard let trimmed = axOutline?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        return Self.isDiffOutline(trimmed)
    }

    private static func isDiffOutline(_ outline: String) -> Bool {
        if outline == "No changes." { return true }
        let firstLine = outline.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first ?? ""
        return firstLine.hasPrefix("+\t")
            || firstLine.hasPrefix("~\t")
            || firstLine.hasPrefix("-\t")
            || firstLine.hasPrefix("+ ")
            || firstLine.hasPrefix("~ ")
            || firstLine.hasPrefix("- ")
            || firstLine.hasPrefix("Removed:")
    }

    public func formattedCompactSummary(
        maxElements: Int = 250,
        returnDiffOnly: Bool = false,
        includeFrames: Bool = false,
        includeLatency: Bool = false,
        omitAppHeader: Bool = false,
        omitDialog: Bool = false,
        omitAgentFeedback: Bool = false,
        maxReadableTextChars: Int? = nil,
        maxTablesMarkdownChars: Int? = nil
    ) -> String {
        var lines: [String] = []
        if !omitAppHeader {
            let titlePart = app.windowTitle.map { " — \($0)" } ?? ""
            lines.append("App: \(app.name) (pid \(app.pid))\(titlePart)")
        }
        if includeLatency {
            let cacheTag = fromHotCache ? "hot-cache" : "live-ax"
            lines.append(String(format: "Latency: %.2f ms [%@] | Elements: %d", latencyMs, cacheTag, elements.count))
        }
        if let focusedElementId, !focusedElementId.isEmpty {
            lines.append("Focused: \(focusedElementId)")
        }
        if let screenshotPath, !screenshotPath.isEmpty {
            lines.append("Screenshot: \(screenshotPath)")
        }
        if let page = pageState {
            let hasHorizontalScroll = (page.scrollWidth ?? 0) > page.viewportWidth + 8
            let hasScrollState = page.scrollHeight > 0 || page.scrollY > 0 || page.scrollX > 0
                || page.canScrollDown || page.canScrollUp || page.scrollLocked || hasHorizontalScroll
            if hasScrollState {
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
            }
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
            if !omitDialog, let dialog = page.lastDialog {
                let outcome = dialog.accepted ? "accepted" : "dismissed"
                lines.append("Dialog: [\(dialog.type)] \"\(dialog.message)\" (\(outcome))")
            }
        }
        if let offscreenCount, offscreenCount > 0 {
            lines.append("Offscreen: \(offscreenCount) elements")
        }
        if !omitAgentFeedback, let feedback = agentFeedback {
            lines.append(feedback.formattedBanner)
        }
        if let diff {
            lines.append("Diff: \(diff.summary)")
        }

        let trimmedOutline = axOutline?.trimmingCharacters(in: .whitespacesAndNewlines)
        let outlineIsDiff = isAxOutlineDiff
        let useAxOutline = trimmedOutline.map { outline in
            !outline.isEmpty && !(returnDiffOnly && diff != nil && !outlineIsDiff)
        } ?? false

        if useAxOutline, let outline = trimmedOutline {
            lines.append("---")
            lines.append(outline)
            if returnDiffOnly && outlineIsDiff {
                return lines.joined(separator: "\n")
            }
        } else if returnDiffOnly, let diff {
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
        } else {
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
        }

        if let tables = pageState?.tablesMarkdown, !tables.isEmpty {
            lines.append("--- TABLES / DATA GRIDS ---")
            if let limit = maxTablesMarkdownChars, limit > 0, tables.count > limit {
                lines.append(String(tables.prefix(limit)) + "\n... (\(tables.count - limit) chars omitted; use browser_extract(mode: \"tables\") for full tables)")
            } else {
                lines.append(tables)
            }
        }
        if let text = pageState?.readableText, !text.isEmpty {
            lines.append("--- READABLE TEXT ---")
            if let limit = maxReadableTextChars, limit > 0, text.count > limit {
                lines.append(String(text.prefix(limit)) + "\n... (\(text.count - limit) chars omitted; use browser_extract(mode: \"text\") for full text)")
            } else {
                lines.append(text)
            }
        }
        return lines.joined(separator: "\n")
    }
}
