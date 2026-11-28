import ApplicationServices
import CoreGraphics
import Foundation
import UseMacProtocol

public final class AXIndexer: @unchecked Sendable {
    struct WindowCacheKey: Hashable {
        let pid: Int32
        let windowId: UInt32?
    }

    struct CachedWindowState {
        var snapshot: WindowSnapshot
        /// Every element id known for the window (merged across observes), so ids from a deep observe keep
        /// working after a shallow post-action observe.
        var elementMap: [String: AXUIElement]
        var nodeMap: [String: ElementNode]
        var dirty: Bool
        var lastTimestampMs: Int64
        var windowTitle: String?
        /// Web areas and scroll areas of the snapshot, with the range of `snapshot.elements` inside each.
        var scrollContainers: [ScrollContainer] = []
        /// Whether offscreen elements were collected in `snapshot`.
        var includedOffscreen: Bool = false
        /// The `maxElements` budget used for `snapshot`.
        var observedMaxElements: Int = 220
    }

    /// Stable ids within a window. Allocation is shared across windows so an id names only one owner.
    private struct IdRegistry {
        var idByElement: [AXUIElement: String] = [:]
        var fallbackId: String?
    }

    struct BatchedNodeAttributes {
        var role: String
        var title: String?
        var description: String?
        var fullValue: String?
        var frame: ScreenRect?
        var focused: Bool?
        var enabled: Bool?
        var children: [AXUIElement]?
        var visibleChildren: [AXUIElement]?

        var nonEmptyTitle: String? {
            if let title, !title.isEmpty { return title }
            if let description, !description.isEmpty { return description }
            return nil
        }

        var clippedValue: String? {
            guard let fullValue, !fullValue.isEmpty else { return nil }
            if fullValue.count > 140 {
                return String(fullValue.prefix(140))
            }
            return fullValue
        }
    }

    struct TraversalContext {
        let maxDepth: Int
        let maxElements: Int
        let maxOffscreen: Int
        let includeOffscreen: Bool
        let focusedElement: AXUIElement?
        let viewport: ScreenRect?
        let key: WindowCacheKey
        var elements: [ElementNode] = []
        var elementMap: [String: AXUIElement] = [:]
        var visited: Set<AXUIElement> = []
        var focusedElementId: String?
        var visibleCount: Int = 0
        var offscreenCount: Int = 0
        var skippedOffscreenCount: Int = 0
        var scrollContainers: [ScrollContainer] = []
    }

    struct ChangeWaiter {
        let id: UUID
        let sinceGeneration: UInt64
        let continuation: CheckedContinuation<Bool, Never>
        var timer: DispatchWorkItem?
    }

    public struct SnapshotContext: Equatable, Sendable {
        public var windowId: UInt32?
        public var windowTitle: String?

        public init(windowId: UInt32? = nil, windowTitle: String? = nil) {
            self.windowId = windowId
            self.windowTitle = windowTitle
        }
    }

    /// Frame deltas smaller than this (in points) are ignored in `computeDiff` to suppress layout/scroll jitter.
    static let diffFrameTolerancePx: Double = 5.0

    static let hotCacheMaxAgeMs: Int64 = 1200
    /// Above this many remembered ids a window's registry is rebuilt from the latest observe.
    private static let maxRememberedIds = 8000
    static let flattenRoles: Set<String> = [
        "AXGroup",
        "AXSplitGroup",
        "AXScrollArea",
        "AXLayoutArea"
    ]
    static let visibleChildrenRoles: Set<String> = [
        "AXTable",
        "AXOutline",
        "AXScrollArea"
    ]
    /// Roles worth listing even when scrolled out of view and unlabeled.
    static let interactiveRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXPopUpButton",
        "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXCell", "AXRow", "AXTab",
        "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXSwitch", "AXToggle"
    ]
    static let interactiveActions: Set<String> = ["AXPress", "AXConfirm", "AXOpen", "AXPick"]
    static let observedNotifications: [String] = [
        kAXFocusedUIElementChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
        kAXSheetCreatedNotification,
        kAXDrawerCreatedNotification,
        kAXValueChangedNotification,
        kAXTitleChangedNotification,
        kAXSelectedTextChangedNotification,
        kAXSelectedChildrenChangedNotification,
        kAXSelectedRowsChangedNotification,
        kAXRowCountChangedNotification,
        kAXMenuOpenedNotification,
        kAXMenuClosedNotification,
        kAXCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXLayoutChangedNotification,
        "AXLoadComplete",
        "AXExpandedChanged"
    ]

    // Batched attribute lists for `AXUIElementCopyMultipleAttributeValues` (1 Mach IPC per node;
    // intentionally excludes unused `kAXRoleDescriptionAttribute`).
    nonisolated(unsafe) static let nodeOnlyAttributes: CFArray = [
        kAXRoleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXDescriptionAttribute as CFString,
        kAXValueAttribute as CFString,
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
        kAXFocusedAttribute as CFString,
        kAXEnabledAttribute as CFString
    ] as CFArray

    nonisolated(unsafe) static let traverseAttributesAll: CFArray = [
        kAXRoleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXDescriptionAttribute as CFString,
        kAXValueAttribute as CFString,
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
        kAXFocusedAttribute as CFString,
        kAXEnabledAttribute as CFString,
        kAXChildrenAttribute as CFString
    ] as CFArray

    nonisolated(unsafe) static let traverseAttributesWithVisible: CFArray = [
        kAXRoleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXDescriptionAttribute as CFString,
        kAXValueAttribute as CFString,
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
        kAXFocusedAttribute as CFString,
        kAXEnabledAttribute as CFString,
        kAXChildrenAttribute as CFString,
        kAXVisibleChildrenAttribute as CFString
    ] as CFArray

    nonisolated(unsafe) static let roleAndChildrenAttributes: CFArray = [
        kAXRoleAttribute as CFString,
        kAXChildrenAttribute as CFString
    ] as CFArray

    let lock = NSLock()
    private let resolveWindowId: (Int32) -> UInt32?
    var cache: [WindowCacheKey: CachedWindowState] = [:]
    private var registries: [WindowCacheKey: IdRegistry] = [:]
    private var nextElementIndex = 1
    var observers: [Int32: AXObserver] = [:]
    var changeCounters: [Int32: UInt64] = [:]
    var changeWaiters: [Int32: [ChangeWaiter]] = [:]
    private var manualAccessibilityPids: Set<Int32> = []

    /// Dedicated background thread and CFRunLoop hosting all `AXObserver` run loop sources so AX
    /// notifications never contend with the main thread.
    let observerRunLoopLock = NSLock()
    var observerRunLoop: CFRunLoop?
    var observerThreadStarted = false

    public convenience init() {
        self.init(resolveWindowId: { WindowResolver.targetWindowID(pid: $0) })
    }

    internal init(resolveWindowId: @escaping (Int32) -> UInt32?) {
        self.resolveWindowId = resolveWindowId
    }

    func currentWindowKey(pid: Int32) -> WindowCacheKey {
        WindowCacheKey(pid: pid, windowId: resolveWindowId(pid))
    }

    func stableId(for element: AXUIElement?, in key: WindowCacheKey) -> String {
        lock.lock()
        defer { lock.unlock() }
        let existing = element.flatMap { registries[key]?.idByElement[$0] }
            ?? (element == nil ? registries[key]?.fallbackId : nil)
        if let existing { return existing }
        let id = "@e\(nextElementIndex)"
        nextElementIndex += 1
        if let element {
            registries[key, default: IdRegistry()].idByElement[element] = id
        } else {
            registries[key, default: IdRegistry()].fallbackId = id
        }
        return id
    }

    deinit {
        lock.lock()
        let activeObservers = Array(observers.values)
        observers.removeAll()
        let pendingWaiters = changeWaiters.values.flatMap { $0 }
        changeWaiters.removeAll()
        lock.unlock()

        for waiter in pendingWaiters {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: false)
        }

        observerRunLoopLock.lock()
        let runLoop = observerRunLoop
        observerRunLoop = nil
        observerRunLoopLock.unlock()

        if let runLoop {
            for observer in activeObservers {
                let source = AXObserverGetRunLoopSource(observer)
                CFRunLoopRemoveSource(runLoop, source, .defaultMode)
            }
            CFRunLoopStop(runLoop)
        }
    }

    public func observe(
        app: AppDescriptor,
        maxDepth: Int = 20,
        maxElements: Int = 220,
        useCache: Bool = true,
        includeDiff: Bool = true,
        accessibilityGranted: Bool = true,
        includeOffscreen: Bool = false,
        filter: ElementFilter? = nil
    ) -> WindowSnapshot {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let checkNowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let targetWindowId = app.windowId.flatMap { $0 == 0 ? nil : $0 } ?? resolveWindowId(app.pid)
        let targetKey = WindowCacheKey(pid: app.pid, windowId: targetWindowId)
        var describedApp = app
        describedApp.windowId = targetWindowId

        if useCache {
            lock.lock()
            let cached = cache[targetKey]
            lock.unlock()

            if let cached,
               !cached.dirty,
               (checkNowMs - cached.lastTimestampMs) < Self.hotCacheMaxAgeMs,
               (!includeOffscreen || cached.includedOffscreen) {
                let latencyMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                var snapshot = cached.snapshot
                snapshot.app = describedApp
                snapshot.fromHotCache = true
                snapshot.latencyMs = latencyMs
                if !includeDiff {
                    snapshot.diff = nil
                }
                if !includeOffscreen {
                    let beforeCount = snapshot.elements.count
                    snapshot.elements = snapshot.elements.filter { $0.offscreen != true }
                    let removed = beforeCount - snapshot.elements.count
                    let totalOffscreen = (snapshot.offscreenCount ?? 0) + removed
                    snapshot.offscreenCount = totalOffscreen > 0 ? totalOffscreen : nil
                }
                if let filter {
                    snapshot = Self.filteringSnapshot(snapshot, with: filter)
                }
                return snapshot
            }
        }

        if !accessibilityGranted {
            let fallbackRect = app.windowBounds ?? ScreenRect(x: 0, y: 0, width: 800, height: 600)
            let id = stableId(for: nil, in: targetKey)
            let fallbackNode = ElementNode(
                id: id,
                role: "AXWindow",
                title: app.windowTitle ?? app.name,
                value: nil,
                roleDescription: nil,
                enabled: true,
                focused: true,
                frame: fallbackRect,
                actions: []
            )
            let latencyMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            let completedMs = Int64(Date().timeIntervalSince1970 * 1000)
            let prevSnapshot = previousSnapshot(for: targetKey)
            let diff = includeDiff ? Self.computeDiff(previous: prevSnapshot, current: [fallbackNode]) : nil

            let snapshot = WindowSnapshot(
                app: describedApp,
                timestampMs: completedMs,
                latencyMs: latencyMs,
                fromHotCache: false,
                focusedElementId: id,
                elements: [fallbackNode],
                diff: diff
            )

            storeSnapshot(
                snapshot,
                windowTitle: app.windowTitle,
                includedOffscreen: includeOffscreen,
                observedMaxElements: maxElements,
                mergeKnownElements: false
            )

            return filter != nil ? Self.filteringSnapshot(snapshot, with: filter!) : snapshot
        }

        ensureObserver(for: app.pid)

        let axApp = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(axApp, 0.35)

        let focusedElement = copyElementAttribute(axApp, attribute: kAXFocusedUIElementAttribute)
        let root = rootWindow(of: axApp, windowId: targetWindowId)
        if root == nil, targetWindowId != nil || WindowResolver.pinnedTitle(pid: app.pid) != nil {
            // Do not walk the whole app when the selected window has disappeared.
            return WindowSnapshot(
                app: describedApp,
                timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
                latencyMs: Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            )
        }
        describedApp.windowId = targetWindowId ?? root.flatMap { WindowResolver.windowID(of: $0) }
        let key = WindowCacheKey(pid: app.pid, windowId: describedApp.windowId)
        var rootTitle = root.flatMap { copyStringAttribute($0, attribute: kAXTitleAttribute) }

        let boundedDepth = max(1, maxDepth)
        let boundedElements = max(1, maxElements)
        var ctx = TraversalContext(
            maxDepth: boundedDepth,
            maxElements: boundedElements,
            maxOffscreen: boundedElements,
            includeOffscreen: includeOffscreen,
            focusedElement: focusedElement,
            viewport: root.flatMap { copyFrame($0) },
            key: key
        )

        traverse(element: root ?? axApp, depth: 0, rawDepth: 0, context: &ctx)

        // Electron / Chromium apps often expose an empty or stub AXWebArea until AXManualAccessibility is enabled.
        if ctx.elements.count < 5, Self.looksLikeElectronOrChromium(app: app, elements: ctx.elements) {
            let shouldEnableManualAX: Bool = {
                lock.lock()
                defer { lock.unlock() }
                if manualAccessibilityPids.contains(app.pid) {
                    return false
                }
                manualAccessibilityPids.insert(app.pid)
                return true
            }()
            if shouldEnableManualAX {
                let enableErr = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                if enableErr == .success {
                    Thread.sleep(forTimeInterval: 0.04)
                    let retryFocused = copyElementAttribute(axApp, attribute: kAXFocusedUIElementAttribute) ?? focusedElement
                    var retryCtx = TraversalContext(
                        maxDepth: boundedDepth,
                        maxElements: boundedElements,
                        maxOffscreen: boundedElements,
                        includeOffscreen: includeOffscreen,
                        focusedElement: retryFocused,
                        viewport: root.flatMap { copyFrame($0) } ?? ctx.viewport,
                        key: key
                    )
                    traverse(element: root ?? axApp, depth: 0, rawDepth: 0, context: &retryCtx)
                    if retryCtx.elements.count >= ctx.elements.count {
                        ctx = retryCtx
                        rootTitle = root.flatMap { copyStringAttribute($0, attribute: kAXTitleAttribute) } ?? rootTitle
                    }
                }
            }
        }

        let latencyMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        let completedMs = Int64(Date().timeIntervalSince1970 * 1000)
        let prevSnapshot = previousSnapshot(for: key)
        let diff = includeDiff ? Self.computeDiff(previous: prevSnapshot, current: ctx.elements) : nil

        let offscreenCount: Int? = ctx.skippedOffscreenCount > 0 ? ctx.skippedOffscreenCount : nil
        let snapshot = WindowSnapshot(
            app: describedApp,
            timestampMs: completedMs,
            latencyMs: latencyMs,
            fromHotCache: false,
            focusedElementId: ctx.focusedElementId,
            elements: ctx.elements,
            diff: diff,
            offscreenCount: offscreenCount
        )

        storeSnapshot(
            snapshot,
            elementMap: ctx.elementMap,
            windowTitle: rootTitle,
            scrollContainers: ctx.scrollContainers,
            includedOffscreen: includeOffscreen,
            observedMaxElements: boundedElements
        )

        return filter != nil ? Self.filteringSnapshot(snapshot, with: filter!) : snapshot
    }

    internal func storeSnapshot(
        _ snapshot: WindowSnapshot,
        elementMap observedElements: [String: AXUIElement] = [:],
        windowTitle: String?,
        scrollContainers: [ScrollContainer] = [],
        includedOffscreen: Bool = false,
        observedMaxElements: Int = 220,
        mergeKnownElements: Bool = true
    ) {
        let key = WindowCacheKey(pid: snapshot.app.pid, windowId: snapshot.app.windowId)
        let observedNodes = Dictionary(uniqueKeysWithValues: snapshot.elements.map { ($0.id, $0) })
        lock.lock()
        defer { lock.unlock() }
        var elementMap = mergeKnownElements ? (cache[key]?.elementMap ?? [:]) : [:]
        var nodeMap = mergeKnownElements ? (cache[key]?.nodeMap ?? [:]) : [:]
        elementMap.merge(observedElements) { _, new in new }
        nodeMap.merge(observedNodes) { _, new in new }
        if (registries[key]?.idByElement.count ?? 0) > Self.maxRememberedIds || elementMap.count > Self.maxRememberedIds {
            // Forget elements not seen in this observe without reusing any ids.
            registries[key]?.idByElement = Dictionary(uniqueKeysWithValues: observedElements.map { ($0.value, $0.key) })
            elementMap = observedElements
            nodeMap = observedNodes
        }
        cache[key] = CachedWindowState(
            snapshot: snapshot,
            elementMap: elementMap,
            nodeMap: nodeMap,
            dirty: false,
            lastTimestampMs: snapshot.timestampMs,
            windowTitle: windowTitle,
            scrollContainers: scrollContainers,
            includedOffscreen: includedOffscreen,
            observedMaxElements: observedMaxElements
        )
    }

    private func previousSnapshot(for key: WindowCacheKey) -> WindowSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return cache[key]?.snapshot
    }
}
