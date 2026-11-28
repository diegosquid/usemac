import ApplicationServices
import CoreGraphics
import Foundation
import UseMacProtocol

extension AXIndexer {
    public func element(for id: String, pid: Int32) -> AXUIElement? {
        let key = currentWindowKey(pid: pid)
        lock.lock()
        defer { lock.unlock() }
        return cache[key]?.elementMap[id]
    }

    /// Builds a reusable target without requesting or reusing an accessibility value.
    public func semanticTarget(for elementId: String, pid: Int32) -> ResolvedSemanticTarget? {
        let key = currentWindowKey(pid: pid)
        let cached = lock.withLock { () -> (AXUIElement, CachedWindowState?)? in
            let state = cache[key]
            let element = state?.elementMap[elementId] ?? registries[key]?.idByElement.first { $0.value == elementId }?.key
            return element.map { ($0, state) }
        }
        guard let (element, state) = cached else { return nil }

        // Do not use liveNode/register: their batched attributes include the AX value.
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute)
        guard let role = copyStringAttribute(element, attribute: kAXRoleAttribute) else { return nil }
        let title = copyStringAttribute(element, attribute: kAXTitleAttribute)
        let description = copyStringAttribute(element, attribute: kAXDescriptionAttribute)
        let identifier = copyStringAttribute(element, attribute: kAXIdentifierAttribute)
        let secure = subrole == "AXSecureTextField" || SessionTraceStore.isSensitiveField([title, description, identifier])
        let label = [title, description].compactMap { $0 }.first {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && AuditRedactor.sanitizeConsoleText($0) == $0
        }
        var match = ElementMatch(role: role, title: label, exact: true)
        if let state {
            let candidates = state.snapshot.elements.filter {
                ElementMatcher.matches(role: $0.role, title: $0.title, description: nil, value: nil, match: match)
            }
            match.index = candidates.firstIndex { node in
                guard let candidate = state.elementMap[node.id] else { return false }
                return CFEqual(candidate, element)
            }
        }
        let hint = label ?? identifier.flatMap { AuditRedactor.sanitizeConsoleText($0) == $0 ? $0 : nil }
        return ResolvedSemanticTarget(match: match, isSecureField: secure, paramHint: hint)
    }

    public func node(for id: String, pid: Int32) -> ElementNode? {
        let key = currentWindowKey(pid: pid)
        lock.lock()
        defer { lock.unlock() }
        return cache[key]?.nodeMap[id]
    }

    public func node(for id: String) -> (pid: Int32, node: ElementNode)? {
        cachedElementOwner(for: id).map { ($0.pid, $0.node) }
    }

    public func cachedElementOwner(for elementId: String) -> (node: ElementNode, pid: Int32, windowId: UInt32?)? {
        lock.lock()
        defer { lock.unlock() }
        for (key, state) in cache {
            if let node = state.nodeMap[elementId] {
                return (node, key.pid, key.windowId)
            }
        }
        return nil
    }

    /// Re-reads a known element's attributes now (frame, value, offscreen) in 1 batched Mach IPC instead of
    /// trusting the snapshot. Returns nil when the id is unknown or the element no longer exists.
    public func liveNode(for id: String, pid: Int32) -> (element: AXUIElement, node: ElementNode)? {
        let key = currentWindowKey(pid: pid)
        lock.lock()
        let cachedElement = cache[key]?.elementMap[id]
        lock.unlock()
        guard let element = cachedElement, let node = refreshNode(for: id, element: element, in: key) else { return nil }
        return (element, node)
    }

    private func refreshNode(for id: String, element: AXUIElement, in key: WindowCacheKey) -> ElementNode? {
        guard let attrs = copyBatchedAttributes(element, includeChildren: false, includeVisibleChildren: false) else {
            return nil
        }
        let actions = copyActionNames(element)
        let node = makeNode(
            id: id,
            element: element,
            attrs: attrs,
            actions: actions,
            focusedElement: nil,
            viewport: currentViewport(for: key)
        )
        lock.lock()
        defer { lock.unlock() }
        guard cache[key]?.elementMap[id] == element else { return nil }
        cache[key]?.nodeMap[id] = node
        return node
    }

    /// Registers an element found outside an observe (e.g. by `match`) and returns its stable id and node.
    public func register(element: AXUIElement, pid: Int32) -> (id: String, node: ElementNode)? {
        let key = currentWindowKey(pid: pid)
        if let ownerWindow = copyElementAttribute(element, attribute: kAXWindowAttribute),
           let ownerWindowId = WindowResolver.windowID(of: ownerWindow),
           key.windowId != ownerWindowId {
            return nil
        }
        return register(element: element, in: key, viewport: currentViewport(for: key))
    }

    private func register(element: AXUIElement, in key: WindowCacheKey, viewport: ScreenRect?) -> (id: String, node: ElementNode)? {
        guard let attrs = copyBatchedAttributes(element, includeChildren: false, includeVisibleChildren: false) else {
            return nil
        }
        let id = stableId(for: element, in: key)
        let actions = copyActionNames(element)
        let node = makeNode(
            id: id,
            element: element,
            attrs: attrs,
            actions: actions,
            focusedElement: nil,
            viewport: viewport
        )
        lock.lock()
        if cache[key] != nil {
            cache[key]?.elementMap[id] = element
            cache[key]?.nodeMap[id] = node
        } else {
            cache[key] = CachedWindowState(
                snapshot: WindowSnapshot(
                    app: AppDescriptor(pid: key.pid, name: "", windowId: key.windowId), timestampMs: 0, latencyMs: 0
                ),
                elementMap: [id: element],
                nodeMap: [id: node],
                dirty: true,
                lastTimestampMs: 0,
                windowTitle: nil
            )
        }
        lock.unlock()
        return (id, node)
    }

    /// Finds elements matching `match` in the app's focused window right now, in tree order. Checks clean
    /// hot cache first before live traversal, and checks `match.role` FIRST before fetching text/value.
    public func find(
        pid: Int32,
        match: ElementMatch,
        maxDepth: Int = 60,
        budget: Int = 6000,
        limit: Int = 50
    ) -> [(id: String, element: AXUIElement, node: ElementNode)] {
        guard !match.isEmpty else { return [] }
        let boundedLimit = max(1, limit)
        let key = currentWindowKey(pid: pid)

        // 1. Fast path: check clean, fresh cache before touching live AX tree.
        if let cachedHits = findInCleanCache(key: key, match: match, limit: boundedLimit) {
            return cachedHits
        }

        ensureObserver(for: pid)
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.35)
        guard let root = rootWindow(of: axApp, windowId: key.windowId) else { return [] }
        let rootKey = WindowCacheKey(pid: pid, windowId: key.windowId ?? WindowResolver.windowID(of: root))

        let needsTitleOrDesc = (match.title?.isEmpty == false) || (match.text?.isEmpty == false)
        let needsValue = (match.value?.isEmpty == false) || (match.text?.isEmpty == false)
        let hasRoleConstraint = (match.role?.isEmpty == false)

        var hits: [AXUIElement] = []
        var visited: Set<AXUIElement> = []
        var remaining = budget

        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= maxDepth, remaining > 0, hits.count < boundedLimit, !visited.contains(element) else { return }
            visited.insert(element)
            remaining -= 1

            let role: String
            let children: [AXUIElement]
            if let rc = copyRoleAndChildren(element) {
                role = rc.role
                children = rc.children
            } else {
                role = copyStringAttribute(element, attribute: kAXRoleAttribute) ?? "AXUnknown"
                children = depth < maxDepth ? (copyElementArrayAttribute(element, attribute: kAXChildrenAttribute) ?? []) : []
            }

            // Check match.role FIRST before fetching title/description/value!
            let matched: Bool
            if hasRoleConstraint && ElementMatcher.normalizeRole(match.role!) != ElementMatcher.normalizeRole(role) {
                matched = false
            } else if !needsTitleOrDesc && !needsValue {
                matched = ElementMatcher.matches(role: role, title: nil, description: nil, value: nil, match: match)
            } else {
                // Only fetch the attributes actually required by `match` (never calling copyFullValue unless needed).
                matched = ElementMatcher.matchesLazy(
                    role: role,
                    match: match,
                    title: { self.copyStringAttribute(element, attribute: kAXTitleAttribute) },
                    description: { self.copyStringAttribute(element, attribute: kAXDescriptionAttribute) },
                    value: { needsValue ? self.copyFullValue(element) : nil }
                )
            }

            if matched {
                hits.append(element)
            }

            guard depth < maxDepth else { return }
            for child in children {
                walk(child, depth: depth + 1)
                if remaining <= 0 || hits.count >= boundedLimit { break }
            }
        }
        walk(root, depth: 0)

        let viewport = copyFrame(root)
        return hits.compactMap { element in
            guard let registered = register(element: element, in: rootKey, viewport: viewport) else { return nil }
            return (registered.id, element, registered.node)
        }
    }

    internal func findInCleanCache(
        pid: Int32,
        match: ElementMatch,
        limit: Int,
        refreshNode: @escaping (AXUIElement, ElementNode) -> ElementNode?
    ) -> [(id: String, element: AXUIElement, node: ElementNode)]? {
        findInCleanCache(key: currentWindowKey(pid: pid), match: match, limit: limit, refreshNode: refreshNode)
    }

    private func findInCleanCache(
        key: WindowCacheKey,
        match: ElementMatch,
        limit: Int,
        refreshNode: ((AXUIElement, ElementNode) -> ElementNode?)? = nil
    ) -> [(id: String, element: AXUIElement, node: ElementNode)]? {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        lock.lock()
        guard let state = cache[key],
              !state.dirty,
              (nowMs - state.lastTimestampMs) < Self.hotCacheMaxAgeMs else {
            lock.unlock()
            return nil
        }
        let snapshotElements = state.snapshot.elements
        let elementMap = state.elementMap
        let completeSnapshot = snapshotElements.count < state.observedMaxElements
            && (state.snapshot.offscreenCount ?? 0) == 0
        lock.unlock()

        var results: [(id: String, element: AXUIElement, node: ElementNode)] = []
        for node in snapshotElements {
            guard ElementMatcher.matches(
                role: node.role,
                title: node.title,
                description: nil,
                value: node.value,
                match: match
            ) else { continue }
            guard let element = elementMap[node.id] else { continue }
            // Confirm element is still alive before returning from cache.
            let live: ElementNode?
            if let refreshNode {
                live = refreshNode(element, node)
            } else {
                live = self.refreshNode(for: node.id, element: element, in: key)
            }
            if let live {
                results.append((node.id, element, live))
                if results.count >= limit {
                    return results
                }
            } else {
                // Element went stale despite clean flag; fall back to live walk.
                invalidate(pid: key.pid)
                return nil
            }
        }
        if !results.isEmpty && (results.count >= limit || completeSnapshot) {
            return results
        }
        return nil
    }

    /// Elements from the last observe of `pid` (used to probe whether a scroll moved anything).
    public func latestNodes(pid: Int32) -> [ElementNode] {
        let key = currentWindowKey(pid: pid)
        lock.lock()
        defer { lock.unlock() }
        return cache[key]?.snapshot.elements ?? []
    }

    /// Elements from the last observe of `pid` with the web areas and scroll areas they sit in (indexes into
    /// `nodes`), read together so they always match.
    public func latestScrollLayout(pid: Int32) -> (nodes: [ElementNode], containers: [ScrollContainer]) {
        let key = currentWindowKey(pid: pid)
        lock.lock()
        defer { lock.unlock() }
        guard let state = cache[key] else { return ([], []) }
        return (state.snapshot.elements, state.scrollContainers)
    }

    /// Window and title the last observe of `pid` was taken from.
    public func snapshotContext(pid: Int32) -> SnapshotContext? {
        let key = currentWindowKey(pid: pid)
        lock.lock()
        defer { lock.unlock() }
        guard let state = cache[key] else { return nil }
        return SnapshotContext(windowId: key.windowId, windowTitle: state.windowTitle)
    }

    /// The app's current focused window id and title (for the stale-snapshot check).
    public func currentContext(pid: Int32) -> SnapshotContext? {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.35)
        guard let root = rootWindow(of: axApp) else { return nil }
        return SnapshotContext(
            windowId: WindowResolver.windowID(of: root).map { UInt32($0) },
            windowTitle: copyStringAttribute(root, attribute: kAXTitleAttribute)
        )
    }

    func rootWindow(of axApp: AXUIElement, windowId: UInt32? = nil) -> AXUIElement? {
        var pid: pid_t = 0
        if AXUIElementGetPid(axApp, &pid) == .success, let pinned = WindowResolver.pinnedTitle(pid: pid) {
            // A pinned window that is gone must not silently fall back to another window.
            guard let pinnedWindow = WindowResolver.window(pid: pid, titleContains: pinned),
                  windowId == nil || WindowResolver.windowID(of: pinnedWindow) == windowId else {
                return nil
            }
            return pinnedWindow
        }
        if let focusedWindow = copyElementAttribute(axApp, attribute: kAXFocusedWindowAttribute),
           windowId == nil || WindowResolver.windowID(of: focusedWindow) == windowId {
            return focusedWindow
        }
        let windows = copyElementArrayAttribute(axApp, attribute: kAXWindowsAttribute) ?? []
        guard let windowId else { return windows.first }
        return windows.first { WindowResolver.windowID(of: $0) == windowId }
    }

    private func currentViewport(for key: WindowCacheKey) -> ScreenRect? {
        let axApp = AXUIElementCreateApplication(key.pid)
        AXUIElementSetMessagingTimeout(axApp, 0.35)
        return rootWindow(of: axApp, windowId: key.windowId).flatMap { copyFrame($0) }
    }
}
