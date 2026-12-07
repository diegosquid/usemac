import AppKit
import UseMacEngine
import UseMacProtocol
import QuartzCore
import SwiftUI

/// Transparent margin around the HUD that its own soft shadow draws into. The panel has no system shadow, and
/// ActivityHUDController makes the panel this much larger on every side.
let hudShadowInset: CGFloat = 14
let hudRecordingStackHeight: CGFloat = 36
/// The preview eases in and leaves a little slower, so a short run reads as a calm appearance, not a flash.
let hudFadeInSeconds: TimeInterval = 0.18
let hudFadeOutSeconds: TimeInterval = 0.30
/// A fade's length with Reduce Motion in mind: none when the user asked for less motion.
func hudFadeDuration(_ seconds: TimeInterval) -> TimeInterval {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : seconds
}

private extension View {
    func previewSurface<S: InsettableShape>(_ shape: S, scheme: ColorScheme) -> some View {
        background(UseMacTheme.surface(scheme), in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(UseMacTheme.strongHairline(scheme)).allowsHitTesting(false))
            .shadow(color: .black.opacity(scheme == .dark ? 0.30 : 0.15), radius: 7, y: 2)
    }
}

/// The translucent margin belongs to the window. The captured page is drawn above it at full opacity.
struct PreviewWindowFinish: ViewModifier {
    let showsVideo: Bool
    var edgeToEdge = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let dark = scheme == .dark
        let pixel = 1 / displayScale
        let rim = LinearGradient(
            colors: [.white.opacity(dark ? 0.28 : 0.85), .white.opacity(dark ? 0.06 : 0.35)],
            startPoint: .top, endPoint: .bottom
        )
        content
            .clipShape(shape)
            .background {
                ZStack {
                    // Edge to edge, the page covers the whole card, so a material would blur only what is behind the
                    // card (the tabs of the stack) and cost a backdrop pass on every one of their frames.
                    if reduceTransparency || !showsVideo || edgeToEdge {
                        shape.fill(UseMacTheme.canvas(scheme))
                    } else {
                        shape.fill(.regularMaterial)
                    }
                    shape.fill(LinearGradient(
                        colors: [Color.white.opacity(dark ? 0.07 : 0.30), Color.black.opacity(dark ? 0.12 : 0.025)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                }
                .shadow(color: .black.opacity(dark ? 0.35 : 0.12), radius: 1.5, y: 1)
                .shadow(color: .black.opacity(dark ? 0.28 : 0.09), radius: 5, y: 3)
            }
            .overlay {
                if !edgeToEdge || contrast == .increased {
                    ZStack {
                        shape.strokeBorder(contrast == .increased ? Color.primary : .black.opacity(dark ? 0.50 : 0.16),
                                           lineWidth: pixel)
                        shape.inset(by: pixel).strokeBorder(rim, lineWidth: pixel)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

public struct ActivityHUDView: View {
    @ObservedObject public var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        let recording = appState.chromeRecorderState.isRecording
        let bottom = appState.hudCorner == .bottomLeading || appState.hudCorner == .bottomTrailing
        let trailing = appState.hudCorner == .topTrailing || appState.hudCorner == .bottomTrailing
        VStack(alignment: trailing ? .trailing : .leading, spacing: 6) {
            if recording && bottom {
                HUDRecordingPill(appState: appState)
            }
            if appState.isHUDCollapsed {
                CollapsedMicroPill(appState: appState, videoSink: appState.videoSink)
            } else {
                expandedPreview
            }
            if recording && !bottom {
                HUDRecordingPill(appState: appState)
            }
        }
        .padding(hudShadowInset)
    }

    @ViewBuilder private var expandedPreview: some View {
        let tabs = HUDSessionCard.stackedTabs(in: appState.hudDeck)
        if tabs.isEmpty || appState.isHandoffPreviewPrivate {
            LivePreviewPanel(appState: appState, videoSink: appState.videoSink)
        } else {
            let trailing = appState.hudCorner == .topTrailing || appState.hudCorner == .bottomTrailing
            BrowserPreviewStack(tabs: tabs, height: appState.previewHeight, alignment: trailing ? .trailing : .leading) { id in
                appState.markControlTap()
                appState.showPreviewTarget(id: id)
            } front: {
                LivePreviewPanel(appState: appState, videoSink: appState.videoSink, edgeToEdge: true)
            }
        }
    }
}

private struct HUDRecordingPill: View {
    @ObservedObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var pulsing = false

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(UseMacTheme.statusRed)
                .frame(width: 6, height: 6)
                .opacity(pulsing && !reduceMotion ? 0.38 : 1)
            Text("Recording · \(appState.chromeRecorderState.stepCount) steps")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
            Button("Stop") {
                appState.markControlTap()
                Task { await appState.stopChromeRecording() }
            }
            .font(.system(size: 11, weight: .semibold))
            .fixedSize()
            .buttonStyle(.borderless)
            .disabled(appState.isChangingChromeRecorder)
            .accessibilityLabel("Stop skill recording")
        }
        .padding(.horizontal, 10)
        .frame(height: hudRecordingStackHeight - 6)
        .background(UseMacTheme.surface(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(UseMacTheme.hairline(colorScheme)))
        .onAppear {
            if !reduceMotion {
                withAnimation(.easeInOut(duration: 0.72).repeatForever(autoreverses: true)) { pulsing = true }
            }
        }
    }
}

// MARK: - Zero-Copy CALayer Video Surface

private final class LiveVideoContainerView: NSView {
    let videoLayer = CALayer()

    var frameSize: CGSize = .zero {
        didSet {
            if frameSize != oldValue { needsLayout = true }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        let containerLayer = CALayer()
        containerLayer.masksToBounds = true
        containerLayer.cornerCurve = .continuous
        self.layer = containerLayer

        videoLayer.contentsGravity = .resizeAspect
        videoLayer.magnificationFilter = .trilinear
        videoLayer.minificationFilter = .trilinear
        videoLayer.masksToBounds = true
        containerLayer.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Allow native NSPanel dragging everywhere beneath interactive controls.
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let shown = LivePreviewGeometry.displayedRect(sourceSize: frameSize, in: bounds.size)
        // The screen-space geometry uses y down; the layer uses y up.
        videoLayer.frame = CGRect(x: bounds.minX + shown.minX, y: bounds.maxY - shown.maxY,
                                  width: shown.width, height: shown.height)
        CATransaction.commit()
    }
}

private struct LiveVideoSurfaceView: NSViewRepresentable {
    @ObservedObject var videoSink: LiveVideoSink
    let edgeToEdge: Bool

    func makeNSView(context: Context) -> LiveVideoContainerView {
        let view = LiveVideoContainerView()
        videoSink.attach(layer: view.videoLayer)
        view.frameSize = videoSink.frameSize
        return view
    }

    func updateNSView(_ nsView: LiveVideoContainerView, context: Context) {
        nsView.layer?.cornerRadius = edgeToEdge ? 10 : 0
        videoSink.attach(layer: nsView.videoLayer)
        nsView.frameSize = videoSink.frameSize
    }
}

// MARK: - Preview controls

private struct PreviewControl: View {
    static let width: CGFloat = 23
    let systemName: String
    let help: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.primary.opacity(isHovered ? 1 : 0.74))
                .frame(width: Self.width, height: 24)
                .background(isHovered ? Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08) : .clear,
                            in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

let hudCollapsedPillSize = CGSize(width: 190, height: 32)

private struct CollapsedMicroPill: View {
    @ObservedObject var appState: AppState
    @ObservedObject var videoSink: LiveVideoSink
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: appState.isAutomationPaused ? "pause.fill" : "rectangle.inset.filled")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(headline)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(headline)
            PreviewControl(systemName: "arrow.up.left.and.arrow.down.right",
                           help: String(localized: "Expand Live View")) {
                appState.markControlTap()
                appState.toggleHUDCollapsed()
            }
            if appState.canActivateFrontHUDTarget {
                PreviewControl(systemName: "arrow.up.forward.app", help: appState.frontHUDTargetHelp) {
                    appState.markControlTap()
                    appState.activateFrontHUDTarget(dismissAfter: false)
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(width: hudCollapsedPillSize.width, height: hudCollapsedPillSize.height)
        .previewSurface(Capsule(), scheme: colorScheme)
    }

    private var headline: String {
        if appState.status.killSwitchTripped { return String(localized: "Stopped") }
        if appState.isHandoffPreviewPrivate { return String(localized: "Needs you") }
        if appState.isAutomationPaused { return String(localized: "Paused") }
        return appState.hudDeck.first?.title ?? videoSink.sourceName
    }
}

private struct LivePreviewPanel: View {
    private static let controlInset: CGFloat = 6
    @ObservedObject var appState: AppState
    @ObservedObject var videoSink: LiveVideoSink
    var edgeToEdge = false
    private var imageInset: CGFloat { edgeToEdge ? 0 : 4 }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var isHovering = false
    @State private var clickPoint: CGPoint?
    @State private var clickSourceID: String?
    @State private var clickTarget: OverlayTargetWindow?
    @State private var clickOpacity: Double = 1
    @State private var clickScale: CGFloat = 1

    private var showsActivityLight: Bool {
        (appState.hudDeck.first?.isBusy ?? appState.isAgentBusy)
            && !appState.isFrontBrowserOperationBlocked
            && !appState.isHandoffPreviewPrivate
            && !appState.isAutomationPaused
            && !appState.status.killSwitchTripped
            && !browserPreviewHidden
    }

    private var browserPreviewHidden: Bool {
        appState.chromePreviewHidden && !appState.isBrowserStreamActive
    }

    var body: some View {
        ZStack {
            if appState.isHandoffPreviewPrivate {
                VStack(spacing: 6) {
                    Image(systemName: "lock").accessibilityHidden(true)
                    Text("Preview paused for privacy")
                        .font(.system(size: 11))
                }
                .foregroundStyle(.secondary)
                .padding(12)
            } else if browserPreviewHidden {
                Label("Your own tabs are not shown in the preview.", systemImage: "eye.slash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else if videoSink.hasReceivedFrame {
                ZStack {
                    LiveVideoSurfaceView(videoSink: videoSink, edgeToEdge: edgeToEdge)
                    videoSpatialOverlay
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .padding(imageInset)
            } else if appState.streamStatus == .permissionRequired || !appState.status.permissions.screenRecordingGranted {
                VStack(spacing: 8) {
                    Text("Screen Recording required")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button("Enable Live View") {
                        appState.triggerPermissionFlow(for: .screenRecording, prompt: true)
                    }
                    .buttonStyle(SubtleOutlineButtonStyle())
                }
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .topTrailing) {
            if !appState.isHandoffPreviewPrivate && (isHovering || voiceOverEnabled) {
                GeometryReader { geo in
                    controls(in: geo.size)
                        .padding(Self.controlInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }
        }
        .overlay(alignment: .bottom) {
            Capsule()
                .fill(.primary.opacity(0.38))
                .frame(width: 22, height: 1)
                .padding(.bottom, 2)
                .opacity(showsActivityLight ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showsActivityLight)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .modifier(PreviewWindowFinish(showsVideo: videoSink.hasReceivedFrame && !appState.isHandoffPreviewPrivate && !browserPreviewHidden,
                                      edgeToEdge: edgeToEdge))
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Live Preview")
        .accessibilityValue(accessibilityActivity)
        .task(id: appState.virtualClickPulseId) {
            guard appState.virtualClickPulseId != nil, let point = appState.virtualAgentPoint else {
                clickPoint = nil
                return
            }
            clickPoint = point
            clickSourceID = appState.hudDeck.first?.id
            clickTarget = appState.virtualAgentTarget
            clickOpacity = 1
            clickScale = reduceMotion ? 1 : 0.72
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 180 : 50))
            guard !Task.isCancelled else { return }
            if !reduceMotion {
                withAnimation(.easeOut(duration: 0.25)) {
                    clickOpacity = 0
                    clickScale = 1.15
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled else { return }
            clickPoint = nil
        }
    }

    private var accessibilityActivity: String {
        if appState.isFrontBrowserOperationBlocked { return String(localized: "Paused") }
        if showsActivityLight { return String(localized: "Agent working") }
        return ""
    }

    private func controls(in panel: CGSize) -> some View {
        let inner = CGRect(origin: .zero, size: panel).insetBy(dx: imageInset, dy: imageInset)
        let picture = LivePreviewGeometry.displayedRect(sourceSize: videoSink.frameSize, in: inner.size)
        let rightMargin = (panel.width - picture.width) / 2
        let capsuleInset: CGFloat = 2
        // A portrait frame leaves room for buttons alongside the page. Keep their usual corner in both layouts.
        let useMargin = !picture.isEmpty && rightMargin >= PreviewControl.width + 2 * capsuleInset + Self.controlInset
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 1) { controlButtons }.fixedSize()
            VStack(spacing: 1) { controlButtons }
        }
            .padding(capsuleInset)
            .background {
                if !useMargin {
                    Capsule().fill(.regularMaterial)
                        .overlay(Capsule().strokeBorder(UseMacTheme.strongHairline(colorScheme), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: useMargin ? rightMargin - Self.controlInset : nil, alignment: .trailing)
    }

    @ViewBuilder
    private var controlButtons: some View {
        if appState.hudDeck.count > 1 {
            PreviewControl(systemName: "rectangle.on.rectangle", help: String(localized: "Show next active preview")) {
                appState.markControlTap()
                appState.showNextPreviewTarget()
            }
        }
        PreviewControl(systemName: "minus", help: String(localized: "Minimize to Pill")) {
            appState.markControlTap()
            appState.toggleHUDCollapsed()
        }
        if appState.canActivateFrontHUDTarget {
            PreviewControl(systemName: "arrow.up.forward.app", help: appState.frontHUDTargetHelp) {
                appState.markControlTap()
                appState.activateFrontHUDTarget(dismissAfter: false)
            }
        }
    }

    // MARK: - Proportional Spatial Overlays

    private var videoSpatialOverlay: some View {
        GeometryReader { geo in
            if let bounds = videoSink.sourceBounds, bounds.width > 0, bounds.height > 0 {
                let source = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)

                ZStack(alignment: .topLeading) {
                    if let rect = appState.highlightedRect, previewShowsOverlay(for: appState.highlightTarget) {
                        highlightBox(rect: rect, source: source, previewSize: geo.size)
                    }

                    if let point = clickPoint, clickSourceID == appState.hudDeck.first?.id,
                       previewShowsOverlay(for: clickTarget),
                       let mapped = LivePreviewGeometry.previewPoint(
                        point, sourceBounds: source, previewSize: geo.size, frameSize: videoSink.frameSize
                       ) {
                        Circle()
                            .strokeBorder(.white.opacity(0.78), lineWidth: 1)
                            .overlay(Circle().strokeBorder(.black.opacity(0.38), lineWidth: 1).padding(-1))
                            .frame(width: 13, height: 13)
                            .scaleEffect(clickScale)
                            .opacity(clickOpacity)
                            .position(mapped)
                    }

                    if let point = appState.virtualAgentPoint {
                        let target = appState.virtualAgentTarget
                        if previewShowsOverlay(for: target) {
                            virtualPointer(
                                point: point,
                                source: source,
                                previewSize: geo.size,
                                // Events without a window identity keep the old 5% slack around the edges.
                                tolerance: target == nil ? 0.05 : 0
                            )
                            .transition(.opacity)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
        }
    }

    /// Only draw a window's highlight or cursor on the preview when the preview shows that window.
    private func previewShowsOverlay(for target: OverlayTargetWindow?) -> Bool {
        LivePreviewGeometry.previewShowsOverlay(
            overlayPid: target?.pid,
            overlayWindowId: target?.windowId,
            sourceIsBrowserFrame: videoSink.isBrowserStream,
            sourceIsWindow: videoSink.isWindowCapture,
            sourcePid: videoSink.sourcePid,
            sourceWindowId: videoSink.sourceWindowId
        )
    }

    @ViewBuilder
    private func highlightBox(
        rect: ScreenRect,
        source: CGRect,
        previewSize: CGSize
    ) -> some View {
        if let mapped = LivePreviewGeometry.previewRect(
            CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
            sourceBounds: source,
            previewSize: previewSize,
            frameSize: videoSink.frameSize
        ) {
            let boxW = max(4, mapped.width)
            let boxH = max(4, mapped.height)

            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .strokeBorder(.white.opacity(0.70), lineWidth: 1)
                .shadow(color: .black.opacity(0.45), radius: 1)
                .frame(width: boxW, height: boxH)
                .position(x: mapped.minX + boxW / 2, y: mapped.minY + boxH / 2)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: rect)
        }
    }

    @ViewBuilder
    private func virtualPointer(
        point: CGPoint,
        source: CGRect,
        previewSize: CGSize,
        tolerance: CGFloat
    ) -> some View {
        if let mapped = LivePreviewGeometry.previewPoint(
            point,
            sourceBounds: source,
            previewSize: previewSize,
            frameSize: videoSink.frameSize,
            tolerance: tolerance
        ) {
            AgentCursorShape()
                .fill(.black)
                .overlay(AgentCursorShape().stroke(.white, style: StrokeStyle(lineWidth: 1.8, lineJoin: .round)))
                .frame(width: 12, height: 15)
                .frame(width: 0, height: 0, alignment: .topLeading)
                .position(mapped)
                .animation(reduceMotion ? nil : .linear(duration: 0.075), value: point)
        }
    }
}

private struct AgentCursorShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 17.0
        let sy = rect.height / 21.0
        var path = Path()
        path.move(to: CGPoint(x: 0.0 * sx, y: 0.0 * sy))
        path.addLine(to: CGPoint(x: 0.0 * sx, y: 17.2 * sy))
        path.addLine(to: CGPoint(x: 4.6 * sx, y: 13.6 * sy))
        path.addLine(to: CGPoint(x: 7.8 * sx, y: 20.4 * sy))
        path.addLine(to: CGPoint(x: 10.4 * sx, y: 19.3 * sy))
        path.addLine(to: CGPoint(x: 7.2 * sx, y: 12.5 * sy))
        path.addLine(to: CGPoint(x: 13.8 * sx, y: 12.2 * sy))
        path.closeSubpath()
        return path
    }
}
