import AppKit
import Combine
import UseMacEngine
import UseMacProtocol
import SwiftUI

public final class ActivityHUDPanel: NSPanel {
    /// How far the mouse has to move with the button down before the press becomes a drag.
    private static let dragThreshold: CGFloat = 3

    public var onUserDragEnded: (() -> Void)?
    /// True while the mouse is down on the preview, so a resize does not yank it back mid-drag.
    public private(set) var isUserDragging: Bool = false

    private var mouseDownLocation: CGPoint = .zero
    private var mouseDownOrigin: CGPoint = .zero
    private var isMovingWindow = false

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
        // The panel moves itself (see sendEvent): a window-server drag only starts on bare background, so the preview's
        // buttons and tab cards could not be grabbed, and it ends without telling the app where the preview went.
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    /// A press anywhere on the preview can drag it. Until the mouse moves past `dragThreshold` the press goes to the
    /// view under it as usual (buttons, tab cards); once it does, the panel follows the mouse and the press is
    /// released away from the view, so the button under it does not fire.
    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            mouseDownLocation = NSEvent.mouseLocation
            mouseDownOrigin = frame.origin
            isMovingWindow = false
            isUserDragging = true
            super.sendEvent(event)
        case .leftMouseDragged where isUserDragging:
            let location = NSEvent.mouseLocation
            let dx = location.x - mouseDownLocation.x
            let dy = location.y - mouseDownLocation.y
            if !isMovingWindow {
                guard hypot(dx, dy) >= Self.dragThreshold else {
                    super.sendEvent(event)
                    return
                }
                isMovingWindow = true
            }
            setFrameOrigin(CGPoint(x: mouseDownOrigin.x + dx, y: mouseDownOrigin.y + dy))
        case .leftMouseUp where isUserDragging:
            isUserDragging = false
            guard isMovingWindow else {
                super.sendEvent(event)
                return
            }
            isMovingWindow = false
            if let release = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: CGPoint(x: -10_000, y: -10_000),
                modifierFlags: event.modifierFlags,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                eventNumber: event.eventNumber,
                clickCount: event.clickCount,
                pressure: 0
            ) {
                super.sendEvent(release)
            }
            onUserDragEnded?()
        default:
            super.sendEvent(event)
        }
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
            initialRect = Self.frame(for: appState, size: initialSize, on: initialScreen)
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

        self.panel.onUserDragEnded = { [weak self] in
            self?.handleUserDragEnded()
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
                let targetFrame = Self.frame(for: appState, size: Self.targetSize(for: appState, on: screen), on: screen)
                setPanelFrame(targetFrame, animated: false)
            }
            panel.alphaValue = 0.0
        }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = hudFadeDuration(hudFadeInSeconds)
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
            context.duration = hudFadeDuration(hudFadeOutSeconds)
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

    /// Moves the preview to its saved place (`corner` plus the saved offset) at its current size.
    public func snap(to corner: HUDCorner, animated: Bool = true) {
        // Never pull the preview out from under the user's mouse.
        guard !panel.isUserDragging, let screen = currentScreen() else { return }
        let targetFrame = Self.frame(for: appState, size: Self.targetSize(for: appState, on: screen), on: screen)
        setPanelFrame(targetFrame, animated: animated)
    }

    // MARK: - Drag & Geometry

    /// The preview stays where it was dropped, moved back on screen if part of it went off. A drop near a corner snaps to it.
    private func handleUserDragEnded() {
        let hud = panelFrame
        let center = CGPoint(x: hud.midX, y: hud.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(hud) })
            ?? NSScreen.main
            ?? NSScreen.screens.first else { return }
        let area = Self.placementArea(on: screen)
        let anchor = HUDPlacement.anchor(for: hud, in: area)
        appState.setHUDCorner(anchor.corner, offset: anchor.offset, snapWindow: false)
        let target = HUDPlacement.frame(corner: anchor.corner, offset: anchor.offset, size: hud.size, in: area)
            .insetBy(dx: -hudShadowInset, dy: -hudShadowInset)
        setPanelFrame(target, animated: true)
    }

    private func setPanelFrame(_ targetFrame: NSRect, animated: Bool) {
        let current = panel.frame
        let unchanged = abs(current.origin.x - targetFrame.origin.x) < 0.5
            && abs(current.origin.y - targetFrame.origin.y) < 0.5
            && abs(current.width - targetFrame.width) < 0.5
            && abs(current.height - targetFrame.height) < 0.5
        guard !unchanged else { return }

        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
            })
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private static func targetSize(for appState: AppState, on screen: NSScreen?) -> NSSize {
        let tabs = HUDSessionCard.stackedTabs(in: appState.hudDeck)
        var size: CGSize
        if appState.isHUDCollapsed {
            size = hudCollapsedPillSize
        } else if tabs.isEmpty || appState.isHandoffPreviewPrivate {
            size = CGSize(width: appState.isHUDLarge ? 320 : 248, height: appState.previewHeight)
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

    /// The screen area the preview stays inside: the visible frame, `edgeMargin` in from every edge.
    private static func placementArea(on screen: NSScreen) -> NSRect {
        screen.visibleFrame.insetBy(dx: edgeMargin, dy: edgeMargin)
    }

    /// The panel's frame for a HUD of `size` at the saved place: the saved corner plus the saved offset, kept on
    /// screen. The panel reaches `hudShadowInset` past the HUD on every side for the shadow.
    private static func frame(for appState: AppState, size: NSSize, on screen: NSScreen) -> NSRect {
        HUDPlacement.frame(corner: appState.hudCorner, offset: appState.hudOffset, size: size, in: placementArea(on: screen))
            .insetBy(dx: -hudShadowInset, dy: -hudShadowInset)
    }
}
