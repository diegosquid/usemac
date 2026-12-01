import AppKit
import Combine
import UseMacProtocol
import SwiftUI

public final class ActivityHUDPanel: NSPanel {
    public var isProgrammaticSnap: Bool = false
    public var onUserDragEnded: ((CGPoint) -> Void)?
    public var onPreviewDoubleClicked: (() -> Void)?

    private var didDragDuringMouseDown: Bool = false
    private var mouseDownScreenLoc: CGPoint = .zero
    private var mouseDownClickCount: Int = 0
    private var pendingClickCheck: Bool = false
    private var lastCleanClickUptime: TimeInterval = 0
    private var lastCleanClickLoc: CGPoint = .zero
    private var moveSamples: [(origin: CGPoint, time: TimeInterval)] = []

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        // ActivityHUDView draws its own soft shadow into a transparent margin (hudShadowInset).
        hasShadow = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowDidMove(_:)),
            name: NSWindow.didMoveNotification,
            object: self
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            isProgrammaticSnap = false
            didDragDuringMouseDown = false
            mouseDownScreenLoc = NSEvent.mouseLocation
            mouseDownClickCount = event.clickCount
            pendingClickCheck = true
            moveSamples.removeAll(keepingCapacity: true)
            moveSamples.append((origin: frame.origin, time: ProcessInfo.processInfo.systemUptime))

            super.sendEvent(event)

            if didDragDuringMouseDown {
                pendingClickCheck = false
                lastCleanClickUptime = 0
                let velocity = computeReleaseVelocity()
                onUserDragEnded?(velocity)
            } else if (NSEvent.pressedMouseButtons & 1) == 0, pendingClickCheck {
                pendingClickCheck = false
                handlePotentialCleanClick(at: NSEvent.mouseLocation)
            }
            return
        }

        if event.type == .leftMouseUp {
            super.sendEvent(event)
            if pendingClickCheck {
                pendingClickCheck = false
                if !didDragDuringMouseDown {
                    handlePotentialCleanClick(at: NSEvent.mouseLocation)
                }
            }
            return
        }

        super.sendEvent(event)
    }

    private func handlePotentialCleanClick(at loc: CGPoint) {
        guard hypot(loc.x - mouseDownScreenLoc.x, loc.y - mouseDownScreenLoc.y) < 4.5 else {
            lastCleanClickUptime = 0
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let withinInterval = (now - lastCleanClickUptime) <= max(0.35, NSEvent.doubleClickInterval)
        let withinRadius = hypot(loc.x - lastCleanClickLoc.x, loc.y - lastCleanClickLoc.y) < 10.0
        if mouseDownClickCount >= 2 || (withinInterval && withinRadius) {
            lastCleanClickUptime = 0
            onPreviewDoubleClicked?()
        } else {
            lastCleanClickUptime = now
            lastCleanClickLoc = loc
        }
    }

    @objc private func handleWindowDidMove(_ notification: Notification) {
        guard !isProgrammaticSnap else { return }
        didDragDuringMouseDown = true

        let now = ProcessInfo.processInfo.systemUptime
        moveSamples.append((origin: frame.origin, time: now))
        moveSamples = Array(
            moveSamples
                .filter { now - $0.time <= 0.18 }
                .suffix(6)
        )
    }

    private func computeReleaseVelocity() -> CGPoint {
        let now = ProcessInfo.processInfo.systemUptime
        let recent = moveSamples.filter { now - $0.time <= 0.18 }
        guard recent.count >= 2, let first = recent.first, let last = recent.last else {
            return .zero
        }
        let dt = last.time - first.time
        guard dt > 0.005 else {
            return .zero
        }
        let rawVX = (last.origin.x - first.origin.x) / dt
        let rawVY = (last.origin.y - first.origin.y) / dt
        let maxSpeed: CGFloat = 3600
        return CGPoint(
            x: min(max(rawVX, -maxSpeed), maxSpeed),
            y: min(max(rawVY, -maxSpeed), maxSpeed)
        )
    }
}

@MainActor
public final class ActivityHUDController {
    private let appState: AppState
    private let panel: ActivityHUDPanel
    private let hostingView: NSHostingView<ActivityHUDView>
    private var cancellables: Set<AnyCancellable> = []
    // nonisolated(unsafe): set on the main actor; the nonisolated deinit reads it once nothing else holds the object.
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    private var transitionGeneration: UInt64 = 0

    private static let edgeMargin: CGFloat = 14

    public var isVisible: Bool {
        panel.isVisible
    }

    /// Where the HUD is on screen, without the transparent shadow margin (the Ask-mode prompt docks next to it).
    public var panelFrame: NSRect {
        panel.frame.insetBy(dx: hudShadowInset, dy: hudShadowInset)
    }

    public init(appState: AppState) {
        self.appState = appState

        let initialScreen = NSScreen.main ?? NSScreen.screens.first
        let initialSize = Self.targetSize(for: appState, on: initialScreen)
        let initialRect: NSRect
        if let initialScreen {
            initialRect = Self.frame(
                for: appState.hudCorner,
                size: initialSize,
                on: initialScreen,
                margin: Self.edgeMargin
            )
        } else {
            initialRect = NSRect(origin: .zero, size: initialSize)
                .insetBy(dx: -hudShadowInset, dy: -hudShadowInset)
        }

        self.panel = ActivityHUDPanel(contentRect: initialRect)
        let rootView = ActivityHUDView(appState: appState)
        self.hostingView = NSHostingView(rootView: rootView)
        self.hostingView.sizingOptions = []
        self.hostingView.wantsLayer = true
        self.hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        self.panel.contentView = hostingView

        self.panel.onUserDragEnded = { [weak self] velocity in
            self?.handleUserDragEnded(velocity: velocity)
        }
        self.panel.onPreviewDoubleClicked = { [weak appState] in
            guard let appState else { return }
            if ProcessInfo.processInfo.systemUptime - appState.lastControlTapUptime > 0.25 {
                if let handoff = appState.activeHumanHandoff {
                    appState.focusVerifiedHandoffTarget(handoff.target)
                } else {
                    appState.activateFrontHUDTarget(dismissAfter: true)
                }
            }
        }

        appState.onShowHUD = { [weak self] in
            self?.show()
        }
        appState.onHideHUD = { [weak self] in
            self?.hide()
        }
        appState.onSnapHUDCorner = { [weak self] corner in
            self?.snap(to: corner, animated: true)
        }

        Publishers.CombineLatest4(
            appState.$isHUDCollapsed.removeDuplicates(),
            appState.$isHUDLarge.removeDuplicates(),
            appState.$chromeRecorderState.map(\.isRecording).removeDuplicates(),
            appState.$hudDeck.map { HUDSessionCard.stackedTabs(in: $0).map(\.previewAspect) }.removeDuplicates()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            guard let self else { return }
            self.snap(to: self.appState.hudCorner, animated: false)
        }
        .store(in: &cancellables)

        appState.$activeHumanHandoff.removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.appState.isHUDVisible else { return }
                if self.appState.presentsHandoffPrompt {
                    self.panel.orderOut(nil)
                } else if !self.panel.isVisible {
                    self.show()
                }
            }
            .store(in: &cancellables)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.snap(to: self.appState.hudCorner, animated: false)
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    public func show() {
        transitionGeneration &+= 1
        if appState.presentsHandoffPrompt {
            panel.orderOut(nil)
            return
        }
        let wasVisible = panel.isVisible
        if !wasVisible {
            if let screen = currentScreen() {
                let targetFrame = Self.frame(
                    for: appState.hudCorner,
                    size: Self.targetSize(for: appState, on: screen),
                    on: screen,
                    margin: Self.edgeMargin
                )
                setPanelFrame(targetFrame, animated: false)
            }
            panel.alphaValue = 0.0
        }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        }
        if !appState.isHUDVisible {
            appState.isHUDVisible = true
        }
    }

    public func hide() {
        transitionGeneration &+= 1
        let generation = transitionGeneration
        if appState.isHUDVisible {
            appState.isHUDVisible = false
        }
        guard panel.isVisible else {
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.transitionGeneration == generation, !self.appState.isHUDVisible else {
                    return
                }
                self.panel.orderOut(nil)
            }
        })
    }

    public func toggle() {
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    public func snap(to corner: HUDCorner, animated: Bool = true) {
        guard let screen = currentScreen() else { return }
        let targetFrame = Self.frame(
            for: corner,
            size: Self.targetSize(for: appState, on: screen),
            on: screen,
            margin: Self.edgeMargin
        )
        setPanelFrame(targetFrame, animated: animated)
    }

    // MARK: - Drag & Geometry

    private func handleUserDragEnded(velocity: CGPoint) {
        let projectedCenter = CGPoint(
            x: panel.frame.midX + velocity.x * 0.14,
            y: panel.frame.midY + velocity.y * 0.14
        )
        let currentCenter = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(projectedCenter) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(currentCenter) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        let size = Self.targetSize(for: appState, on: screen)
        var bestCorner = appState.hudCorner
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        var bestFrame = Self.frame(for: bestCorner, size: size, on: screen, margin: Self.edgeMargin)

        for corner in HUDCorner.allCases {
            let candidate = Self.frame(for: corner, size: size, on: screen, margin: Self.edgeMargin)
            let dx = projectedCenter.x - candidate.midX
            let dy = projectedCenter.y - candidate.midY
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestCorner = corner
                bestFrame = candidate
            }
        }

        appState.setHUDCorner(bestCorner, snapWindow: false)
        setPanelFrame(bestFrame, animated: true)
    }

    private func setPanelFrame(_ targetFrame: NSRect, animated: Bool) {
        let current = panel.frame
        let unchanged = abs(current.origin.x - targetFrame.origin.x) < 0.5
            && abs(current.origin.y - targetFrame.origin.y) < 0.5
            && abs(current.width - targetFrame.width) < 0.5
            && abs(current.height - targetFrame.height) < 0.5
        guard !unchanged else { return }

        panel.isProgrammaticSnap = true
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.panel.isProgrammaticSnap = false
                }
            })
        } else {
            panel.setFrame(targetFrame, display: true)
            panel.isProgrammaticSnap = false
        }
    }

    private static func targetSize(for appState: AppState, on screen: NSScreen?) -> NSSize {
        let tabs = HUDSessionCard.stackedTabs(in: appState.hudDeck)
        var size: CGSize
        if appState.isHUDCollapsed {
            size = hudCollapsedPillSize
        } else if tabs.isEmpty || appState.isHandoffPreviewPrivate {
            size = CGSize(width: appState.isHUDLarge ? 384 : 248, height: appState.previewHeight)
        } else {
            let maxWidth = (screen?.visibleFrame.width ?? 1024) - 2 * edgeMargin
            size = BrowserPreviewStackLayout(aspects: tabs.map(\.previewAspect), height: appState.previewHeight,
                                             maxWidth: maxWidth).size
        }
        if appState.chromeRecorderState.isRecording {
            size.width = max(size.width, hudCollapsedPillSize.width)
            size.height += hudRecordingStackHeight
        }
        return size
    }

    private func currentScreen() -> NSScreen? {
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        if let matched = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return matched
        }
        return panel.screen ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// The panel's frame for a HUD of `size` in `corner`: the HUD sits `margin` from the screen's edges, and the panel
    /// reaches `hudShadowInset` past it on every side for the shadow.
    private static func frame(
        for corner: HUDCorner,
        size: NSSize,
        on screen: NSScreen,
        margin: CGFloat
    ) -> NSRect {
        let visible = screen.visibleFrame
        let x: CGFloat
        let y: CGFloat

        switch corner {
        case .topLeading:
            x = visible.minX + margin
            y = visible.maxY - margin - size.height
        case .topTrailing:
            x = visible.maxX - margin - size.width
            y = visible.maxY - margin - size.height
        case .bottomLeading:
            x = visible.minX + margin
            y = visible.minY + margin
        case .bottomTrailing:
            x = visible.maxX - margin - size.width
            y = visible.minY + margin
        }

        return NSRect(x: x, y: y, width: size.width, height: size.height)
            .insetBy(dx: -hudShadowInset, dy: -hudShadowInset)
    }
}
