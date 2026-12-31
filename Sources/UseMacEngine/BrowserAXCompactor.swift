import Foundation
import UseMacProtocol

/// Native Swift browser accessibility compactor and identity-stable structural differ.
///
/// Delivers OpenAI `ComputerUseCore`-grade AX tree compaction, identity stability across turns,
/// range-compressed removals, and the empirically proven `>= 1024 B && >= 30%` auto-diff gate
/// natively in `<1–3 ms` with zero WASM overhead — while adding viewport-first ordering and
/// offscreen culling summaries.
public final class BrowserAXCompactor: @unchecked Sendable {
    /// Minimum byte savings required to emit a diff in `.auto` mode.
    public static let autoDiffMinSavedBytes = 1024
    /// Minimum fractional savings (`0.30` = 30%) required to emit a diff in `.auto` mode.
    public static let autoDiffMinSavedRatio = 0.30

    private static let maxTrackedTabs = 64
    private static let maxInlineValueLength = 96
    private static let maxInlineTextLength = 160
    private static let maxShortenedURLLength = 96

    private enum NodeIdentity: Hashable {
        case backend(targetId: String, backendNodeId: Int)
        case ref(String)
        case nodeId(targetId: String, nodeId: String)
        case synthetic(role: String, name: String, occurrence: Int)
    }

    private struct WorkingNode {
        let originalIndex: Int
        let wireNodeId: String?
        let backendNodeId: Int?
        let preferredRefId: String?
        let targetId: String
        var role: String
        var name: String
        var value: String
        var description: String
        var url: String?
        let domId: String?
        let placeholder: String?
        let isIndicator: Bool
        let ignored: Bool
        let disabled: Bool
        let focused: Bool
        let settable: Bool
        let checked: String?
        let expanded: Bool?
        let selected: Bool?
        let required: Bool
        let readonly: Bool
        let offscreen: Bool
        let labelledByIds: Set<String>
        let explicitDepth: Int?
        let actions: [String]
        var children: [Int] = []
        var parent: Int? = nil
    }

    private struct CompactedRecord {
        /// Internal diff key (`"@bN"` for ref-bearing nodes, or `"s:..."` for structural nodes when Chrome refs are present).
        let diffKey: String
        /// Public `@bN` ref rendered on the outline line (`nil` for non-interactive structural nodes when Chrome refs are present).
        let displayRefId: String?
        let backendNodeId: Int?
        let role: String
        let depth: Int
        let offscreen: Bool
        let focused: Bool
        let line: String
        /// Content + depth signature used to detect whether a node changed between turns.
        let signature: String
    }

    private struct TabSession {
        var identityToRef: [NodeIdentity: String] = [:]
        var usedRefs: Set<String> = []
        var nextRefNumber: Int = 1
        var previousNodes: [String: CompactedRecord] = [:]
        var previousOrder: [String] = []
        var previousUrl: String = ""
        var previousTitle: String = ""
        var previousFocusedKey: String? = nil
        var previousOffscreenCount: Int = 0
        var hasBaseline: Bool = false

        mutating func resolveRef(identity: NodeIdentity, preferredRef: String?) -> String {
            if let existing = identityToRef[identity] {
                return existing
            }
            if let preferredRef, !preferredRef.isEmpty, !usedRefs.contains(preferredRef) {
                identityToRef[identity] = preferredRef
                usedRefs.insert(preferredRef)
                if let parsed = Self.parseRefNumber(preferredRef), parsed >= nextRefNumber {
                    nextRefNumber = parsed + 1
                }
                return preferredRef
            }
            var candidate = "@b\(nextRefNumber)"
            while usedRefs.contains(candidate) {
                nextRefNumber += 1
                candidate = "@b\(nextRefNumber)"
            }
            nextRefNumber += 1
            identityToRef[identity] = candidate
            usedRefs.insert(candidate)
            return candidate
        }

        static func parseRefNumber(_ ref: String) -> Int? {
            guard ref.hasPrefix("@b"), ref.count > 2 else { return nil }
            return Int(ref.dropFirst(2))
        }
    }

    private let lock = NSLock()
    private var sessions: [String: TabSession] = [:]
    private var sessionOrder: [String] = []

    public init() {}

    /// Resets cached identity and diff baseline for a single tab key (e.g. on tab close or top-frame navigation).
    public func reset(tabKey: String) {
        lock.lock()
        sessions.removeValue(forKey: tabKey)
        sessionOrder.removeAll { $0 == tabKey }
        lock.unlock()
    }

    /// Resets cached identity and diff baselines for every tab whose key starts with `prefix`.
    public func reset(matchingPrefix prefix: String) {
        lock.lock()
        let toRemove = sessions.keys.filter { $0.hasPrefix(prefix) }
        for key in toRemove {
            sessions.removeValue(forKey: key)
        }
        sessionOrder.removeAll { $0.hasPrefix(prefix) }
        lock.unlock()
    }

    /// Clears all tracked tab compaction sessions.
    public func resetAll() {
        lock.lock()
        sessions.removeAll()
        sessionOrder.removeAll()
        lock.unlock()
    }

    /// Returns true when the top-level document origin or path changed (ignoring query/hash SPA updates).
    public static func didNavigateDocument(from oldURL: String, to newURL: String) -> Bool {
        let oldTrimmed = oldURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTrimmed = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldTrimmed.isEmpty, !newTrimmed.isEmpty, oldTrimmed != newTrimmed else { return false }
        guard let oldParsed = URLComponents(string: oldTrimmed),
              let newParsed = URLComponents(string: newTrimmed) else {
            return true
        }
        let oldScheme = oldParsed.scheme?.lowercased() ?? ""
        let newScheme = newParsed.scheme?.lowercased() ?? ""
        let oldHost = oldParsed.host?.lowercased() ?? ""
        let newHost = newParsed.host?.lowercased() ?? ""
        let oldPath = oldParsed.path.isEmpty ? "/" : oldParsed.path
        let newPath = newParsed.path.isEmpty ? "/" : newParsed.path
        return oldScheme != newScheme || oldHost != newHost || oldParsed.port != newParsed.port || oldPath != newPath
    }

    private static func structuralDiffKey(for identity: NodeIdentity) -> String {
        switch identity {
        case .backend(let targetId, let backendNodeId):
            return "s:b:\(targetId):\(backendNodeId)"
        case .ref(let ref):
            return "s:r:\(ref)"
        case .nodeId(let targetId, let nodeId):
            return "s:n:\(targetId):\(nodeId)"
        case .synthetic(let role, let name, let occurrence):
            return "s:x:\(role):\(occurrence):\(name)"
        }
    }

    // MARK: - Public API

    /// Compacts a Chrome CDP Accessibility wire tree for `tabKey` and optionally emits a gated incremental diff.
    public func compact(
        tabKey: String,
        url: String,
        title: String,
        nodes: [BrowserAXWireNode],
        mode: BrowserAXDiffMode = .auto,
        includeOffscreen: Bool = false
    ) -> BrowserCompactedAXResult {
        // 1. Build working forest and apply structural compaction passes off-lock.
        let flattened = Self.compactTree(nodes)
        let usesExternalRefs = nodes.contains { node in
            if let ref = node.refId, ref.hasPrefix("@b") { return true }
            if let nid = node.nodeId, nid.hasPrefix("ax:") || nid.contains(":ax:") { return true }
            return false
        }

        // 2. Lock only for per-tab identity assignment, diff calculation, and baseline update.
        lock.lock()
        defer { lock.unlock() }

        var session = sessions[tabKey] ?? TabSession()
        touchSessionOrderLocked(tabKey)
        if session.hasBaseline, Self.didNavigateDocument(from: session.previousUrl, to: url) {
            session = TabSession()
        }

        var syntheticCounts: [String: Int] = [:]
        var records: [CompactedRecord] = []
        records.reserveCapacity(flattened.count)
        var refToBackend: [String: Int] = [:]
        var visibleRecords: [CompactedRecord] = []
        visibleRecords.reserveCapacity(flattened.count)
        var offscreenRecords: [CompactedRecord] = []

        for entry in flattened {
            let node = entry.node
            let identity: NodeIdentity
            if let backendId = node.backendNodeId {
                identity = .backend(targetId: node.targetId, backendNodeId: backendId)
            } else if let pref = node.preferredRefId, !pref.isEmpty {
                identity = .ref(pref)
            } else if let nid = node.wireNodeId, !nid.isEmpty {
                identity = .nodeId(targetId: node.targetId, nodeId: nid)
            } else {
                let key = "\(node.role)\u{1f}\(node.name)"
                let occ = syntheticCounts[key, default: 0]
                syntheticCounts[key] = occ + 1
                identity = .synthetic(role: node.role, name: node.name, occurrence: occ)
            }

            let displayRefId: String?
            let diffKey: String
            if usesExternalRefs {
                if let pref = node.preferredRefId, pref.hasPrefix("@b") {
                    // Preserve Chrome's interactive `@bN` refs verbatim so structural nodes or navigations
                    // can never shift clickable refs.
                    displayRefId = pref
                    diffKey = pref
                } else {
                    displayRefId = nil
                    diffKey = Self.structuralDiffKey(for: identity)
                }
            } else {
                let synthesized = session.resolveRef(identity: identity, preferredRef: node.preferredRefId)
                displayRefId = synthesized
                diffKey = synthesized
            }
            if let displayRefId, let backendId = node.backendNodeId {
                refToBackend[displayRefId] = backendId
            }

            let line = Self.formatNodeLine(refId: displayRefId, node: node)
            let sig = "\(entry.depth)|\(node.offscreen ? "o" : "v")|\(line)"
            let record = CompactedRecord(
                diffKey: diffKey,
                displayRefId: displayRefId,
                backendNodeId: node.backendNodeId,
                role: node.role,
                depth: entry.depth,
                offscreen: node.offscreen,
                focused: node.focused,
                line: line,
                signature: sig
            )
            records.append(record)
            if record.offscreen {
                offscreenRecords.append(record)
            } else {
                visibleRecords.append(record)
            }
        }

        // Viewport-first ordering: visible nodes first, offscreen summarized (or emitted after when requested).
        let emittedRecords: [CompactedRecord] = includeOffscreen
            ? (visibleRecords + offscreenRecords)
            : visibleRecords
        let focusedRecord = emittedRecords.first(where: \.focused) ?? records.first(where: \.focused)
        let focusedLine = focusedRecord.map { "Focused: \($0.line)" }

        let fullOutline = Self.renderFullOutline(
            url: url,
            title: title,
            visible: visibleRecords,
            offscreen: offscreenRecords,
            includeOffscreen: includeOffscreen,
            focusedLine: focusedLine
        )
        let fullBytes = fullOutline.utf8.count

        // Build lookup map of current emitted records (preserve first occurrence on duplicate diffKey).
        var currentMap: [String: CompactedRecord] = [:]
        currentMap.reserveCapacity(emittedRecords.count)
        var currentOrder: [String] = []
        currentOrder.reserveCapacity(emittedRecords.count)
        for rec in emittedRecords {
            if currentMap[rec.diffKey] == nil {
                currentMap[rec.diffKey] = rec
                currentOrder.append(rec.diffKey)
            }
        }

        let hasPrevious = session.hasBaseline
        var addedRecords: [CompactedRecord] = []
        var changedRecords: [CompactedRecord] = []
        var removedRefs: [String] = []
        var removedStructural: [CompactedRecord] = []

        if hasPrevious {
            for key in currentOrder {
                guard let cur = currentMap[key] else { continue }
                if let prev = session.previousNodes[key] {
                    if prev.signature != cur.signature {
                        changedRecords.append(cur)
                    }
                } else {
                    addedRecords.append(cur)
                }
            }
            for prevKey in session.previousOrder where currentMap[prevKey] == nil {
                if let prevRec = session.previousNodes[prevKey] {
                    if let ref = prevRec.displayRefId {
                        removedRefs.append(ref)
                    } else {
                        removedStructural.append(prevRec)
                    }
                }
            }
        }

        let totalRemovedCount = removedRefs.count + removedStructural.count
        let metadataUnchanged = hasPrevious
            && session.previousUrl == url
            && session.previousTitle == title
            && session.previousFocusedKey == focusedRecord?.diffKey
            && session.previousOffscreenCount == offscreenRecords.count
        let isNoOp = hasPrevious
            && metadataUnchanged
            && addedRecords.isEmpty
            && changedRecords.isEmpty
            && totalRemovedCount == 0

        let diffOutline: String
        if hasPrevious {
            if isNoOp {
                diffOutline = "No changes."
            } else {
                diffOutline = Self.renderDiffOutline(
                    url: url,
                    title: title,
                    urlChanged: session.previousUrl != url || session.previousTitle != title,
                    added: addedRecords,
                    changed: changedRecords,
                    removedRefs: removedRefs,
                    removedStructural: removedStructural,
                    offscreenCount: offscreenRecords.count,
                    offscreenCountChanged: session.previousOffscreenCount != offscreenRecords.count,
                    focusedLine: session.previousFocusedKey != focusedRecord?.diffKey ? focusedLine : nil
                )
            }
        } else {
            diffOutline = fullOutline
        }

        let diffBytes = diffOutline.utf8.count
        let rawSavedBytes = max(0, fullBytes - diffBytes)
        let rawSavedRatio = fullBytes > 0 ? Double(rawSavedBytes) / Double(fullBytes) : 0.0

        let shouldEmitDiff: Bool
        switch mode {
        case .full:
            shouldEmitDiff = false
        case .diff:
            shouldEmitDiff = hasPrevious
        case .auto:
            shouldEmitDiff = hasPrevious
                && rawSavedBytes >= Self.autoDiffMinSavedBytes
                && rawSavedRatio >= Self.autoDiffMinSavedRatio
        }

        // Persist updated baseline for next turn.
        session.previousNodes = currentMap
        session.previousOrder = currentOrder
        session.previousUrl = url
        session.previousTitle = title
        session.previousFocusedKey = focusedRecord?.diffKey
        session.previousOffscreenCount = offscreenRecords.count
        session.hasBaseline = true
        sessions[tabKey] = session

        let emittedOutline = shouldEmitDiff ? diffOutline : fullOutline
        let emittedBytes = shouldEmitDiff ? diffBytes : fullBytes
        let actualSavedBytes = shouldEmitDiff ? rawSavedBytes : 0
        let actualSavedRatio = shouldEmitDiff ? rawSavedRatio : 0.0

        return BrowserCompactedAXResult(
            outline: emittedOutline,
            isDiff: shouldEmitDiff,
            noChanges: shouldEmitDiff && isNoOp,
            nodeCount: records.count,
            visibleCount: visibleRecords.count,
            offscreenCount: offscreenRecords.count,
            fullByteCount: fullBytes,
            emittedByteCount: emittedBytes,
            savedBytes: actualSavedBytes,
            savedRatio: actualSavedRatio,
            addedCount: addedRecords.count,
            changedCount: changedRecords.count,
            removedCount: totalRemovedCount,
            focusedLine: focusedLine,
            refToBackendNodeId: refToBackend
        )
    }

    /// Fallback compaction directly from `[ElementNode]` snapshots (e.g. JS observer or native AX snapshots).
    public func compactFromElements(
        tabKey: String,
        url: String,
        title: String,
        elements: [ElementNode],
        mode: BrowserAXDiffMode = .auto,
        includeOffscreen: Bool = false
    ) -> BrowserCompactedAXResult {
        var wireNodes: [BrowserAXWireNode] = []
        wireNodes.reserveCapacity(elements.count)
        for el in elements {
            wireNodes.append(BrowserAXWireNode(
                nodeId: el.id,
                backendNodeId: el.backendNodeId,
                refId: el.id,
                targetId: "main",
                role: el.role,
                name: el.title,
                value: el.value,
                description: el.roleDescription,
                disabled: !el.enabled,
                focused: el.focused,
                offscreen: el.offscreen,
                bounds: el.frame,
                depth: 0,
                actions: el.actions.isEmpty ? nil : el.actions
            ))
        }
        return compact(
            tabKey: tabKey,
            url: url,
            title: title,
            nodes: wireNodes,
            mode: mode,
            includeOffscreen: includeOffscreen
        )
    }

    // MARK: - Role Normalization & URL Shortening

    private static let roleLookupTable: [String: String] = [
        "RootWebArea": "web", "rootwebarea": "web", "WebArea": "web", "webarea": "web", "AXWebArea": "web",
        "navigation": "nav", "nav": "nav",
        "textbox": "input", "searchbox": "input", "AXTextField": "input",
        "textarea": "textarea", "AXTextArea": "textarea",
        "combobox": "combobox", "AXComboBox": "combobox", "AXPopUpButton": "combobox", "popupbutton": "combobox", "select": "combobox",
        "button": "btn", "AXButton": "btn", "togglebutton": "btn",
        "link": "link", "AXLink": "link",
        "StaticText": "text", "statictext": "text", "AXStaticText": "text", "text": "text",
        "InlineTextBox": "inlinetextbox", "inlinetextbox": "inlinetextbox", "LineBreak": "inlinetextbox", "linebreak": "inlinetextbox",
        "checkbox": "checkbox", "AXCheckBox": "checkbox",
        "radio": "radio", "radiobutton": "radio", "AXRadioButton": "radio",
        "switch": "switch",
        "tab": "tab", "AXTab": "tab",
        "tablist": "tablist", "AXTabGroup": "tablist",
        "tabpanel": "tabpanel",
        "menuitem": "menuitem", "menuitemcheckbox": "menuitem", "menuitemradio": "menuitem", "AXMenuItem": "menuitem",
        "menu": "menu", "menubar": "menu", "AXMenu": "menu", "AXMenuBar": "menu",
        "listbox": "listbox", "AXList": "listbox",
        "option": "option", "listitemoption": "option",
        "heading": "heading", "AXHeading": "heading",
        "image": "img", "img": "img", "AXImage": "img",
        "table": "table", "grid": "table", "treegrid": "table", "AXTable": "table",
        "row": "row", "AXRow": "row",
        "cell": "cell", "gridcell": "cell", "columnheader": "cell", "rowheader": "cell", "AXCell": "cell",
        "list": "list",
        "listitem": "item",
        "dialog": "dialog", "alertdialog": "dialog", "AXSheet": "dialog",
        "alert": "alert", "status": "alert",
        "banner": "banner",
        "main": "main",
        "complementary": "aside",
        "contentinfo": "footer",
        "form": "form",
        "region": "region", "section": "region",
        "generic": "container", "GenericContainer": "container", "genericcontainer": "container",
        "none": "container", "presentation": "container", "group": "container", "AXGroup": "container",
        "LayoutTable": "container", "LayoutTableRow": "container", "LayoutTableCell": "container",
        "paragraph": "container", "div": "container", "span": "container",
        "rowgroup": "container", "tableheadercontainer": "container", "ignored": "container"
    ]

    /// Normalizes Chrome ARIA, CDP AX, and macOS AX roles into ultra-terse labels.
    public static func normalizedRole(_ raw: String, tagName: String? = nil) -> String {
        if let mapped = roleLookupTable[raw] {
            if mapped == "input", let tag = tagName, tag.caseInsensitiveCompare("textarea") == .orderedSame {
                return "textarea"
            }
            return mapped
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "container" }
        let lower = trimmed.lowercased()
        if let mapped = roleLookupTable[lower] {
            if mapped == "input", let tag = tagName, tag.caseInsensitiveCompare("textarea") == .orderedSame {
                return "textarea"
            }
            return mapped
        }
        if lower.hasPrefix("ax"), lower.count > 2 {
            return String(lower.dropFirst(2))
        }
        return lower
    }

    /// Shortens URLs for compact token output: strips `https://`, `http://`, `www.`, drops `data:`/`javascript:` URIs.
    public static func shortenURL(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var sub = raw[...]
        while let first = sub.first, first.isWhitespace || first.isNewline {
            sub = sub.dropFirst()
        }
        while let last = sub.last, last.isWhitespace || last.isNewline {
            sub = sub.dropLast()
        }
        guard !sub.isEmpty else { return nil }

        // Fast prefix check without allocating a full lowercased copy.
        if sub.hasPrefix("https://") {
            sub = sub.dropFirst(8)
        } else if sub.hasPrefix("http://") {
            sub = sub.dropFirst(7)
        } else if sub.hasPrefix("data:") || sub.hasPrefix("javascript:") || sub.hasPrefix("blob:") || sub == "about:blank" {
            return nil
        } else {
            let head = sub.prefix(12).lowercased()
            if head.hasPrefix("data:") || head.hasPrefix("javascript:") || head.hasPrefix("blob:") || head == "about:blank" {
                return nil
            }
            if head.hasPrefix("https://") {
                sub = sub.dropFirst(8)
            } else if head.hasPrefix("http://") {
                sub = sub.dropFirst(7)
            }
        }
        if sub.hasPrefix("www.") || sub.prefix(4).lowercased() == "www." {
            sub = sub.dropFirst(4)
        }
        if !sub.contains("?") {
            while sub.count > 1 && sub.last == "/" {
                sub = sub.dropLast()
            }
        }
        guard !sub.isEmpty else { return nil }
        if sub.count > maxShortenedURLLength {
            return String(sub.prefix(maxShortenedURLLength - 3)) + "..."
        }
        return String(sub)
    }

    /// Compresses consecutive numeric `@bN` IDs into ranges (e.g. `@b10-@b24, @b30`).
    public static func compressRemovedRefs(_ refs: [String]) -> String {
        guard !refs.isEmpty else { return "" }
        var numeric: [Int] = []
        var other: [String] = []
        numeric.reserveCapacity(refs.count)

        for ref in refs {
            if let num = TabSession.parseRefNumber(ref) {
                numeric.append(num)
            } else {
                other.append(ref)
            }
        }
        numeric.sort()
        // Deduplicate sorted numeric refs
        var uniqueNums: [Int] = []
        uniqueNums.reserveCapacity(numeric.count)
        for n in numeric where uniqueNums.last != n {
            uniqueNums.append(n)
        }

        var parts: [String] = []
        var i = 0
        while i < uniqueNums.count {
            let start = uniqueNums[i]
            var end = start
            while i + 1 < uniqueNums.count && uniqueNums[i + 1] == end + 1 {
                i += 1
                end = uniqueNums[i]
            }
            if end > start {
                parts.append("@b\(start)-@b\(end)")
            } else {
                parts.append("@b\(start)")
            }
            i += 1
        }
        parts.append(contentsOf: other)
        return parts.joined(separator: ", ")
    }

    // MARK: - Structural Compaction Pipeline

    private struct FlattenedEntry {
        let node: WorkingNode
        let depth: Int
    }

    private static let collapsibleWrapperRoles: Set<String> = ["container", "generic", "group", "none", "presentation"]
    private static let textFoldingParentRoles: Set<String> = [
        "btn", "link", "heading", "tab", "menuitem", "option", "checkbox", "radio", "switch", "cell"
    ]

    private static func compactTree(_ wireNodes: [BrowserAXWireNode]) -> [FlattenedEntry] {
        guard !wireNodes.isEmpty else { return [] }

        // Build WorkingNode array.
        var nodes: [WorkingNode] = []
        nodes.reserveCapacity(wireNodes.count)
        var indexByWireId: [String: Int] = [:]
        indexByWireId.reserveCapacity(wireNodes.count)

        for (idx, w) in wireNodes.enumerated() {
            let normRole = normalizedRole(w.role, tagName: w.tagName)
            let isIndicator = w.domId?.lowercased() == "usemac-tab-indicator"
                || w.tagName?.lowercased() == "usemac-tab-indicator"
            let isIgnored = (w.ignored == true) || normRole == "inlinetextbox" || isIndicator
            let cleanName = cleanInlineText(w.name, maxLength: maxInlineTextLength)
            let cleanValue = cleanInlineText(w.value, maxLength: maxInlineValueLength)
            let cleanDesc = cleanInlineText(w.description, maxLength: maxInlineTextLength)
            let cleanPlaceholder = cleanInlineText(w.placeholder, maxLength: maxInlineValueLength)
            let shortUrl = shortenURL(w.url)

            let wn = WorkingNode(
                originalIndex: idx,
                wireNodeId: w.nodeId,
                backendNodeId: w.backendNodeId,
                preferredRefId: w.refId,
                targetId: w.targetId ?? "main",
                role: normRole,
                name: cleanName,
                value: cleanValue,
                description: cleanDesc,
                url: shortUrl,
                domId: w.domId?.trimmingCharacters(in: .whitespacesAndNewlines),
                placeholder: cleanPlaceholder.isEmpty ? nil : cleanPlaceholder,
                isIndicator: isIndicator,
                ignored: isIgnored,
                disabled: w.disabled == true,
                focused: w.focused == true,
                settable: w.settable == true,
                checked: normalizeChecked(w.checked),
                expanded: w.expanded,
                selected: w.selected,
                required: w.required == true,
                readonly: w.readonly == true,
                offscreen: w.offscreen == true,
                labelledByIds: Set(w.labelledByIds ?? []),
                explicitDepth: w.depth,
                actions: w.actions ?? []
            )
            nodes.append(wn)
            if let nid = w.nodeId, !nid.isEmpty, indexByWireId[nid] == nil {
                indexByWireId[nid] = idx
            } else if let rid = w.refId, !rid.isEmpty, indexByWireId[rid] == nil {
                indexByWireId[rid] = idx
            }
        }

        // Link parent/child relationships from `childIds` and `parentId`.
        var hasExplicitTreeLinks = false
        for (idx, w) in wireNodes.enumerated() {
            if let childIds = w.childIds, !childIds.isEmpty {
                hasExplicitTreeLinks = true
                for cid in childIds {
                    guard let cIdx = indexByWireId[cid], cIdx != idx else { continue }
                    if nodes[cIdx].parent == nil {
                        nodes[cIdx].parent = idx
                        nodes[idx].children.append(cIdx)
                    }
                }
            }
        }
        for (idx, w) in wireNodes.enumerated() {
            if nodes[idx].parent == nil, let pid = w.parentId, let pIdx = indexByWireId[pid], pIdx != idx {
                hasExplicitTreeLinks = true
                nodes[idx].parent = pIdx
                if !nodes[pIdx].children.contains(idx) {
                    nodes[pIdx].children.append(idx)
                }
            }
        }

        // If no explicit parent/child links were supplied, treat nodes as flat roots honoring `explicitDepth`.
        if !hasExplicitTreeLinks {
            var out: [FlattenedEntry] = []
            out.reserveCapacity(nodes.count)
            var skipIndicatorDepth: Int? = nil
            for node in nodes {
                let depth = max(0, node.explicitDepth ?? 0)
                if let indDepth = skipIndicatorDepth {
                    if depth > indDepth {
                        continue
                    }
                    skipIndicatorDepth = nil
                }
                if node.isIndicator {
                    skipIndicatorDepth = depth
                    continue
                }
                guard !node.ignored else { continue }
                if collapsibleWrapperRoles.contains(node.role) && !hasOwnSemantics(node) {
                    continue
                }
                if node.role == "text" && node.name.isEmpty && node.value.isEmpty {
                    continue
                }
                out.append(FlattenedEntry(node: node, depth: depth))
            }
            return out
        }

        // Identify root indices.
        var roots: [Int] = []
        for idx in nodes.indices where nodes[idx].parent == nil {
            roots.append(idx)
        }

        // Recursive compaction pass (strips ignored/InlineTextBox, folds aria-labelledby & duplicate label text,
        // prunes empty table rows/columns, collapses redundant single-child containers).
        func compactSubtree(
            _ idx: Int,
            ancestorLabelledBy: Set<String>,
            ancestorLabelText: String?,
            ancestorFoldsText: Bool,
            visiting: inout Set<Int>
        ) -> [Int] {
            guard visiting.insert(idx).inserted else { return [] }
            defer { visiting.remove(idx) }

            let node = nodes[idx]

            // Drop InlineTextBox and tab-indicator subtrees completely (both domId and tagName matches).
            if node.role == "inlinetextbox" || node.isIndicator {
                return []
            }

            // Strip `ignored` nodes by reparenting non-ignored children upward.
            if node.ignored {
                var promoted: [Int] = []
                for childIdx in node.children {
                    promoted.append(contentsOf: compactSubtree(
                        childIdx,
                        ancestorLabelledBy: ancestorLabelledBy,
                        ancestorLabelText: ancestorLabelText,
                        ancestorFoldsText: ancestorFoldsText,
                        visiting: &visiting
                    ))
                }
                return promoted
            }

            // Fold duplicate `StaticText` referenced via `aria-labelledby` or identical to an interactive parent's name.
            if node.role == "text" {
                let textBody = node.name.isEmpty ? node.value : node.name
                if textBody.isEmpty {
                    return []
                }
                if let wid = node.wireNodeId, ancestorLabelledBy.contains(wid) {
                    if let parentText = ancestorLabelText,
                       !parentText.isEmpty,
                       parentText.localizedCaseInsensitiveContains(textBody) {
                        return []
                    }
                }
                if ancestorFoldsText, let parentText = ancestorLabelText, !parentText.isEmpty {
                    if parentText.caseInsensitiveCompare(textBody) == .orderedSame {
                        return []
                    }
                }
            }

            // Compute child context for aria-labelledby / duplicate text folding.
            let nextLabelledBy = node.labelledByIds.isEmpty
                ? ancestorLabelledBy
                : ancestorLabelledBy.union(node.labelledByIds)
            let foldsChildText = textFoldingParentRoles.contains(node.role) && !node.name.isEmpty
            let nextLabelText: String? = !node.name.isEmpty ? node.name : ancestorLabelText

            var compactedChildren: [Int] = []
            compactedChildren.reserveCapacity(node.children.count)
            for childIdx in node.children {
                compactedChildren.append(contentsOf: compactSubtree(
                    childIdx,
                    ancestorLabelledBy: nextLabelledBy,
                    ancestorLabelText: nextLabelText,
                    ancestorFoldsText: foldsChildText || (!node.labelledByIds.isEmpty),
                    visiting: &visiting
                ))
            }

            // Table pruning: drop empty cells, empty rows, empty columns, and empty tables.
            if node.role == "table" {
                compactedChildren = pruneTableRowsAndColumns(rowIndices: compactedChildren, nodes: &nodes)
                if compactedChildren.isEmpty && !hasOwnSemantics(node) {
                    return []
                }
            } else if node.role == "row" {
                let nonEmptyCells = compactedChildren.filter { cIdx in
                    let c = nodes[cIdx]
                    if c.role == "cell" {
                        return hasOwnSemantics(c) || !c.children.isEmpty
                    }
                    return true
                }
                if nonEmptyCells.isEmpty && !hasOwnSemantics(node) {
                    return []
                }
            } else if node.role == "cell" {
                if compactedChildren.isEmpty && !hasOwnSemantics(node) {
                    return []
                }
            }

            nodes[idx].children = compactedChildren

            // Collapse redundant wrapper containers (generic/container with no own semantics).
            if collapsibleWrapperRoles.contains(node.role) && !hasOwnSemantics(node) {
                if compactedChildren.isEmpty {
                    return []
                }
                if compactedChildren.count == 1 {
                    return compactedChildren
                }
            }

            return [idx]
        }

        var compactedRoots: [Int] = []
        var visiting: Set<Int> = []
        for r in roots {
            compactedRoots.append(contentsOf: compactSubtree(
                r,
                ancestorLabelledBy: [],
                ancestorLabelText: nil,
                ancestorFoldsText: false,
                visiting: &visiting
            ))
        }

        // Flatten surviving tree in depth-first pre-order with accurate depths.
        var output: [FlattenedEntry] = []
        output.reserveCapacity(nodes.count)
        var emitted: Set<Int> = []

        func emit(_ idx: Int, depth: Int) {
            guard emitted.insert(idx).inserted else { return }
            let node = nodes[idx]
            output.append(FlattenedEntry(node: node, depth: depth))
            for childIdx in node.children {
                emit(childIdx, depth: depth + 1)
            }
        }
        for r in compactedRoots {
            emit(r, depth: 0)
        }
        return output
    }

    private static func pruneTableRowsAndColumns(rowIndices: [Int], nodes: inout [WorkingNode]) -> [Int] {
        // Keep only non-row children as-is and inspect all `row` children for empty columns.
        let rows = rowIndices.filter { nodes[$0].role == "row" }
        guard !rows.isEmpty else { return rowIndices }

        // Determine maximum column count across rows.
        var maxCols = 0
        for rIdx in rows {
            let cells = nodes[rIdx].children.filter { nodes[$0].role == "cell" }
            if cells.count > maxCols { maxCols = cells.count }
        }
        if maxCols > 0 {
            var colHasContent = [Bool](repeating: false, count: maxCols)
            for rIdx in rows {
                let cells = nodes[rIdx].children.filter { nodes[$0].role == "cell" }
                for (col, cIdx) in cells.enumerated() where col < maxCols {
                    let cell = nodes[cIdx]
                    if hasOwnSemantics(cell) || !cell.children.isEmpty {
                        colHasContent[col] = true
                    }
                }
            }
            let hasEmptyColumn = colHasContent.contains(false)
            if hasEmptyColumn {
                for rIdx in rows {
                    var col = 0
                    nodes[rIdx].children = nodes[rIdx].children.filter { cIdx in
                        guard nodes[cIdx].role == "cell" else { return true }
                        defer { col += 1 }
                        return col < colHasContent.count ? colHasContent[col] : true
                    }
                }
            }
        }

        // Drop rows that now have zero non-empty cells and no own semantics.
        return rowIndices.filter { idx in
            let child = nodes[idx]
            guard child.role == "row" else { return true }
            let hasCellContent = child.children.contains { cIdx in
                let c = nodes[cIdx]
                return hasOwnSemantics(c) || !c.children.isEmpty
            }
            return hasCellContent || hasOwnSemantics(child)
        }
    }

    private static func hasOwnSemantics(_ node: WorkingNode) -> Bool {
        if !node.name.isEmpty || !node.value.isEmpty || !node.description.isEmpty { return true }
        if node.url != nil || node.focused || node.disabled || node.settable { return true }
        if node.checked != nil || node.expanded != nil || node.selected == true { return true }
        if node.required || node.readonly || !node.actions.isEmpty { return true }
        return false
    }

    // MARK: - Formatting

    private static func formatNodeLine(refId: String?, node: WorkingNode) -> String {
        let header = refId.map { "\($0) \(node.role)" } ?? node.role
        var parts: [String] = [header]

        var flags: [String] = []
        if node.focused { flags.append("focused") }
        if node.disabled { flags.append("disabled") }
        if node.settable && node.role != "input" && node.role != "textarea" { flags.append("settable") }
        if let checked = node.checked {
            if checked == "true" { flags.append("checked") }
            else if checked == "mixed" { flags.append("mixed") }
        }
        if let expanded = node.expanded {
            flags.append(expanded ? "expanded" : "collapsed")
        }
        if node.selected == true { flags.append("selected") }
        if node.required { flags.append("required") }
        if node.readonly { flags.append("readonly") }
        if !flags.isEmpty {
            parts.append("(\(flags.joined(separator: ",")))")
        }

        if !node.name.isEmpty {
            parts.append(node.name)
        }
        if !node.value.isEmpty && node.value != node.name {
            parts.append("val=\"\(node.value)\"")
        } else if node.value.isEmpty, let placeholder = node.placeholder, !placeholder.isEmpty, placeholder != node.name {
            parts.append("ph=\"\(placeholder)\"")
        }
        if !node.description.isEmpty && node.description != node.name && node.description != node.value {
            parts.append("desc=\"\(node.description)\"")
        }
        if let url = node.url, !url.isEmpty {
            parts.append("-> \(url)")
        }
        if let domId = node.domId, !domId.isEmpty, domId.count <= 32, !domId.contains(" ") {
            parts.append("#\(domId)")
        }
        return parts.joined(separator: " ")
    }

    private static func renderFullOutline(
        url: String,
        title: String,
        visible: [CompactedRecord],
        offscreen: [CompactedRecord],
        includeOffscreen: Bool,
        focusedLine: String?
    ) -> String {
        var lines: [String] = []
        lines.reserveCapacity(visible.count + (includeOffscreen ? offscreen.count : 0) + 4)

        let cleanTitle = cleanInlineText(title, maxLength: 100)
        let shortUrl = shortenURL(url) ?? cleanInlineText(url, maxLength: maxShortenedURLLength)
        if !cleanTitle.isEmpty && !shortUrl.isEmpty {
            lines.append("Page: \(cleanTitle) | \(shortUrl)")
        } else if !shortUrl.isEmpty {
            lines.append("Page: \(shortUrl)")
        } else if !cleanTitle.isEmpty {
            lines.append("Page: \(cleanTitle)")
        }

        for rec in visible {
            let indent = rec.depth > 0 ? String(repeating: "\t", count: min(rec.depth, 12)) : ""
            lines.append("\(indent)\(rec.line)")
        }

        if !offscreen.isEmpty {
            if includeOffscreen {
                lines.append("Offscreen (\(offscreen.count)):")
                for rec in offscreen {
                    let indent = rec.depth > 0 ? String(repeating: "\t", count: min(rec.depth, 12)) : ""
                    lines.append("\(indent)\(rec.line)")
                }
            } else {
                lines.append("Offscreen: \(offscreen.count) elements")
            }
        }

        if let focusedLine {
            lines.append(focusedLine)
        }
        return lines.joined(separator: "\n")
    }

    private static func renderDiffOutline(
        url: String,
        title: String,
        urlChanged: Bool,
        added: [CompactedRecord],
        changed: [CompactedRecord],
        removedRefs: [String],
        removedStructural: [CompactedRecord],
        offscreenCount: Int,
        offscreenCountChanged: Bool,
        focusedLine: String?
    ) -> String {
        var lines: [String] = []
        lines.reserveCapacity(added.count + changed.count + removedStructural.count + 5)

        if urlChanged {
            let cleanTitle = cleanInlineText(title, maxLength: 100)
            let shortUrl = shortenURL(url) ?? cleanInlineText(url, maxLength: maxShortenedURLLength)
            if !cleanTitle.isEmpty && !shortUrl.isEmpty {
                lines.append("Page: \(cleanTitle) | \(shortUrl)")
            } else if !shortUrl.isEmpty {
                lines.append("Page: \(shortUrl)")
            } else if !cleanTitle.isEmpty {
                lines.append("Page: \(cleanTitle)")
            }
        }

        if !removedRefs.isEmpty {
            lines.append("Removed: \(compressRemovedRefs(removedRefs))")
        }
        if !removedStructural.isEmpty {
            if removedStructural.count <= 8 {
                for rec in removedStructural {
                    let indent = String(repeating: "\t", count: min(rec.depth, 12) + 1)
                    lines.append("-\(indent)\(rec.line)")
                }
            } else {
                lines.append("Removed: \(removedStructural.count) structural nodes")
            }
        }
        for rec in changed {
            let indent = String(repeating: "\t", count: min(rec.depth, 12) + 1)
            lines.append("~\(indent)\(rec.line)")
        }
        for rec in added {
            let indent = String(repeating: "\t", count: min(rec.depth, 12) + 1)
            lines.append("+\(indent)\(rec.line)")
        }
        if offscreenCountChanged {
            lines.append("Offscreen: \(offscreenCount) elements")
        }
        if let focusedLine {
            lines.append(focusedLine)
        }
        return lines.isEmpty ? "No changes." : lines.joined(separator: "\n")
    }

    private static func cleanInlineText(_ raw: String?, maxLength: Int) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        // Fast path for clean ASCII single-line strings (99% of AX labels/names).
        var needsNormalize = false
        var prevWasSpace = true
        var byteCount = 0
        for b in raw.utf8 {
            if b >= 0x80 || b == 0x0A || b == 0x0D || b == 0x09 {
                needsNormalize = true
                break
            }
            if b == 0x20 {
                if prevWasSpace {
                    needsNormalize = true
                    break
                }
                prevWasSpace = true
            } else {
                prevWasSpace = false
            }
            byteCount += 1
            if byteCount > maxLength {
                needsNormalize = true
                break
            }
        }
        if !needsNormalize && !prevWasSpace {
            return raw
        }

        var out = ""
        out.reserveCapacity(min(raw.count, maxLength + 4))
        var prevSpace = true
        for ch in raw {
            if ch.isWhitespace || ch.isNewline {
                if !prevSpace {
                    out.append(" ")
                    prevSpace = true
                }
            } else {
                out.append(ch)
                prevSpace = false
            }
            if out.count > maxLength {
                break
            }
        }
        if out.hasSuffix(" ") {
            out.removeLast()
        }
        if out.count > maxLength {
            return String(out.prefix(max(1, maxLength - 3))) + "..."
        }
        return out
    }

    private static func normalizeChecked(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "true", "1", "yes": return "true"
        case "mixed", "indeterminate": return "mixed"
        case "false", "0", "no", "": return nil
        default: return lower
        }
    }

    private func touchSessionOrderLocked(_ tabKey: String) {
        if let idx = sessionOrder.firstIndex(of: tabKey) {
            sessionOrder.remove(at: idx)
        }
        sessionOrder.append(tabKey)
        while sessionOrder.count > Self.maxTrackedTabs {
            let evicted = sessionOrder.removeFirst()
            sessions.removeValue(forKey: evicted)
        }
    }
}
