import AppKit
import UseMacEngine
import UseMacProtocol
import QuartzCore
import SwiftUI

private enum MinimalHUDPalette {
    static let ink = Color(red: 0.153, green: 0.153, blue: 0.165)          // #27272A
    static let softIcon = Color(red: 0.443, green: 0.443, blue: 0.478)     // #71717A
    static let whisper = Color(red: 0.631, green: 0.631, blue: 0.667)      // #A1A1AA
    static let softPillBg = Color(red: 0.957, green: 0.957, blue: 0.965)   // #F4F4F6
    static let softPillHover = Color(red: 0.925, green: 0.925, blue: 0.937)// #ECECEF
    static let hairline = Color.black.opacity(0.055)
    static let stopRed = Color(red: 0.863, green: 0.149, blue: 0.149)      // #DC2626
    static let liveGreen = Color(red: 0.086, green: 0.639, blue: 0.290)    // #16A34A
    static let activeSky = Color(red: 0.231, green: 0.549, blue: 0.961)      // #3B8CF5
    static let cursorInkTop = Color(red: 0.155, green: 0.159, blue: 0.175)   // #27282D
    static let cursorInkBottom = Color(red: 0.075, green: 0.078, blue: 0.090)// #131417
}

/// Transparent margin around the HUD that its own soft shadow draws into. The panel has no system shadow, and
/// ActivityHUDController makes the panel this much larger on every side.
let hudShadowInset: CGFloat = 18
let hudRecordingStackHeight: CGFloat = 36

private extension View {
    /// The HUD's shadow: a 1.5 pt contact shadow, plus a soft ambient one under the front card and the pill.
    func hudSoftShadow<S: Shape>(_ shape: S, ambient: Bool) -> some View {
        background(
            shape
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.07), radius: 0.75, x: 0, y: 0.5)
                .shadow(color: Color.black.opacity(ambient ? 0.11 : 0), radius: 8, x: 0, y: 5)
        )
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
                StackedPiPDeckView(appState: appState, videoSink: appState.videoSink)
            }
            if recording && !bottom {
                HUDRecordingPill(appState: appState)
            }
        }
        .padding(hudShadowInset)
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
                .fill(MinimalHUDPalette.stopRed)
                .frame(width: 6, height: 6)
                .opacity(pulsing && !reduceMotion ? 0.38 : 1)
            Text("Recording · \(appState.chromeRecorderState.stepCount) steps")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .fixedSize()
            Button("Stop") {
                appState.markControlTap()
                Task { await appState.stopChromeRecording() }
            }
            .font(.system(size: 11, weight: .semibold))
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

    /// The size of what the frames show (the page or the window). The picture fills the card at this aspect,
    /// centered horizontally and aligned to the top, with any overflow cropped.
    var sourceSize: CGSize = .zero {
        didSet {
            if sourceSize != oldValue { needsLayout = true }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        let containerLayer = CALayer()
        containerLayer.backgroundColor = NSColor.white.cgColor
        containerLayer.masksToBounds = true
        self.layer = containerLayer

        videoLayer.contentsGravity = .resizeAspectFill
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
        let shown = LivePreviewGeometry.displayedRect(sourceSize: sourceSize, in: bounds.size)
        if shown.isEmpty {
            videoLayer.frame = bounds
        } else {
            // The layer uses a bottom-left origin. Keep the centered x offset and convert y to align the
            // picture's top edge with the card's top edge.
            videoLayer.frame = CGRect(
                x: shown.minX,
                y: bounds.height - shown.maxY,
                width: shown.width,
                height: shown.height
            )
        }
        CATransaction.commit()
    }
}

private struct LiveVideoSurfaceView: NSViewRepresentable {
    @ObservedObject var videoSink: LiveVideoSink

    func makeNSView(context: Context) -> LiveVideoContainerView {
        let view = LiveVideoContainerView()
        videoSink.attach(layer: view.videoLayer)
        view.sourceSize = Self.sourceSize(of: videoSink)
        return view
    }

    func updateNSView(_ nsView: LiveVideoContainerView, context: Context) {
        videoSink.attach(layer: nsView.videoLayer)
        nsView.sourceSize = Self.sourceSize(of: videoSink)
    }

    private static func sourceSize(of sink: LiveVideoSink) -> CGSize {
        guard let bounds = sink.sourceBounds else { return .zero }
        return CGSize(width: bounds.width, height: bounds.height)
    }
}

// MARK: - Whisper-Subtle Ghost Control Button

private struct WhisperIconButton: View {
    let systemName: String
    let showGlassBackdrop: Bool
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(isHovered ? MinimalHUDPalette.ink : MinimalHUDPalette.ink.opacity(0.68))
                .frame(width: 19, height: 18)
                .background(
                    (isHovered
                        ? Color.black.opacity(0.07)
                        : (showGlassBackdrop ? Color.clear : Color.clear)),
                    in: Circle()
                )
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Collapsed Micro-Pill (196 x 34)

/// Size of the collapsed pill. ActivityHUDController sizes the panel with the same values. The pill only shows what is
/// happening: stopping and resuming are in the UseMac menu and on ⌘⇧⎋.
let hudCollapsedPillSize = CGSize(width: 196, height: 34)

private struct CollapsedMicroPill: View {
    @ObservedObject var appState: AppState
    @ObservedObject var videoSink: LiveVideoSink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseActive = false

    var body: some View {
        let isStopped = appState.status.killSwitchTripped
        let pillSize = hudCollapsedPillSize

        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 5, height: 5)
                .scaleEffect(isPulsing && !reduceMotion ? (pulseActive ? 1.25 : 0.85) : 1.0)

            Text(headline)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(MinimalHUDPalette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(headline)

            HStack(spacing: 0) {
                WhisperIconButton(
                    systemName: expandSymbol,
                    showGlassBackdrop: false,
                    help: String(localized: "Expand Live View")
                ) {
                    appState.markControlTap()
                    appState.toggleHUDCollapsed()
                }

                WhisperIconButton(
                    systemName: "xmark",
                    showGlassBackdrop: false,
                    help: String(localized: "Hide HUD (⌥Space)")
                ) {
                    if isStopped {
                        appState.dismissAllHUDCards()
                    } else {
                        appState.dismissFrontHUDCard()
                    }
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(width: pillSize.width, height: pillSize.height)
        .background(Color.white.opacity(0.97), in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    !appState.isHandoffPreviewPrivate && appState.isAgentBusy && !appState.status.killSwitchTripped
                        ? MinimalHUDPalette.liveGreen.opacity(0.4)
                        : MinimalHUDPalette.hairline,
                    lineWidth: 0.5
                )
        )
        .clipShape(Capsule(style: .continuous))
        .hudSoftShadow(Capsule(style: .continuous), ambient: true)
        .environment(\.colorScheme, .light)
        .onAppear { updatePulse() }
        .onChange(of: appState.isAgentBusy) { _, _ in updatePulse() }
        .onChange(of: reduceMotion) { _, _ in updatePulse() }
    }

    private var headline: String {
        if appState.status.killSwitchTripped { return String(localized: "Stopped") }
        if appState.isHandoffPreviewPrivate { return String(localized: "Needs you") }
        let baseTitle = appState.latestCaptionItem?.title ?? videoSink.sourceName
        guard let agent = appState.frontAgentName else { return baseTitle }
        return "\(agent) · \(baseTitle)"
    }

    private var expandSymbol: String {
        switch appState.hudCorner {
        case .bottomLeading, .bottomTrailing: return "chevron.up"
        case .topLeading, .topTrailing: return "chevron.down"
        }
    }

    private var isPulsing: Bool {
        appState.isAgentBusy && !appState.status.killSwitchTripped
    }

    private var statusColor: Color {
        if appState.status.killSwitchTripped { return MinimalHUDPalette.stopRed }
        if appState.isHandoffPreviewPrivate || appState.status.policy == .paused { return UseMacTheme.statusAmber }
        if appState.isAgentBusy || videoSink.hasReceivedFrame { return MinimalHUDPalette.liveGreen }
        return MinimalHUDPalette.whisper.opacity(0.7)
    }

    private func updatePulse() {
        if isPulsing && !reduceMotion {
            pulseActive = false
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulseActive = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                pulseActive = false
            }
        }
    }
}

// MARK: - Multi-Agent PiP Deck (a stack that shuffles itself)

/// Edge of each card behind the front one that shows above (or below) it. ActivityHUDController grows the panel by
/// this much per card behind.
let hudDeckPeek: CGFloat = 7
/// Most cards drawn behind the front one.
let hudDeckMaxBehind = 2
/// The front card is the live preview; up to two neutral cards sit behind it, each with a 7 pt edge showing.
/// Background activity briefly brightens the edge, and the deck shuffles cards forward in turn.
/// The stack grows up from a bottom corner and down from a top corner.
private struct StackedPiPDeckView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var videoSink: LiveVideoSink

    var body: some View {
        let deck = appState.hudDeck
        let depth = min(max(deck.count - 1, 0), hudDeckMaxBehind)
        let growsUp = appState.hudCorner == .bottomLeading || appState.hudCorner == .bottomTrailing
        let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        GeometryReader { geo in
            let cardHeight = max(120, geo.size.height - CGFloat(depth) * hudDeckPeek)
            let frontY = growsUp ? CGFloat(depth) * hudDeckPeek : 0

            ZStack(alignment: .topLeading) {
                if deck.isEmpty {
                    // Nothing in the deck yet (a pinned preview, the full display): the live card on its own.
                    FramelessLivePiPCard(appState: appState, videoSink: videoSink)
                        .hudSoftShadow(cardShape, ambient: true)
                        .frame(width: geo.size.width, height: cardHeight)
                }
                ForEach(Array(deck.enumerated()), id: \.element.id) { index, card in
                    let step = CGFloat(min(index, hudDeckMaxBehind))
                    let dips = index == 0 && appState.isDeckFrontDipping
                    DeckCardView(
                        appState: appState,
                        videoSink: videoSink,
                        card: card,
                        position: index
                    )
                    .frame(width: geo.size.width, height: cardHeight)
                    .scaleEffect(dips ? 0.97 : 1 - 0.06 * step, anchor: growsUp ? .top : .bottom)
                    .offset(y: frontY + (growsUp ? -1 : 1) * step * hudDeckPeek + (dips ? (growsUp ? 10 : -10) : 0))
                    .opacity(index > hudDeckMaxBehind ? 0 : 1)
                    .zIndex(Double(deck.count - index))
                    .allowsHitTesting(index == 0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onHover { hovering in
                appState.isHUDHovered = hovering
            }
        }
    }
}

/// One card of the deck: the live preview in front, a neutral card behind.
private struct DeckCardView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var videoSink: LiveVideoSink
    let card: HUDSessionCard
    let position: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var flash = false
    @State private var frontFade: Double = 1

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let isFront = position == 0

        // A card swaps faces at once when it reaches or leaves the front (it still slides into place): a cross-fade
        // drew both faces at the same time, with the caption twice and the live picture washed out.
        ZStack {
            if isFront {
                FramelessLivePiPCard(appState: appState, videoSink: videoSink)
                    .opacity(frontFade)
                    .transition(.identity)
            } else {
                backFace(shape: shape, depth: min(position, hudDeckMaxBehind))
                    .transition(.identity)
            }
        }
        .hudSoftShadow(shape, ambient: isFront)
        .onChange(of: card.backgroundStepCount) { _, _ in
            guard !isFront else { return }
            var start = Transaction()
            start.disablesAnimations = true
            withTransaction(start) { flash = true }
            withAnimation(.easeOut(duration: 0.6).delay(0.09)) { flash = false }
        }
        .onChange(of: isFront) { _, nowFront in
            // With Reduce Motion the cards change places without moving; the new front fades in instead.
            guard nowFront, reduceMotion else { return }
            var start = Transaction()
            start.disablesAnimations = true
            withTransaction(start) { frontFade = 0 }
            withAnimation(.easeInOut(duration: 0.25)) { frontFade = 1 }
        }
    }

    /// Only a neutral edge shows behind the front card; the card further back is a little paler.
    private func backFace(shape: RoundedRectangle, depth: Int) -> some View {
        let base = depth <= 1 ? 0.06 : 0.04
        return ZStack {
            Color.white
            Color.black.opacity(flash ? 0.12 : base)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.black.opacity(0.07), lineWidth: 0.75))
    }
}

/// Shown instead of Chrome's window when it is showing one of the user's own tabs: the agent is reading
/// Chrome's interface, but the user's tabs are never put on the preview.
private struct PrivatePreviewPlaceholder: View {
    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: "eye.slash")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(MinimalHUDPalette.softIcon)
            Text("Working in Chrome")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MinimalHUDPalette.ink)
            Text("Your own tabs are not shown in the preview.")
                .font(.system(size: 10.5))
                .foregroundStyle(MinimalHUDPalette.softIcon)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.975, green: 0.975, blue: 0.98))
    }
}

// MARK: - Frameless Edge-to-Edge Live PiP Card (280px / 400px)

private struct FramelessLivePiPCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject var videoSink: LiveVideoSink

    @State private var isHovering = false
    @State private var isEnableHovered = false
    @State private var completionReveal: Bool = false
    @State private var completionRingScale: CGFloat = 0.65
    @State private var completionRingOpacity: Double = 0.0
    @State private var cursorPressScale: CGFloat = 1.0
    @State private var outerRippleScale: CGFloat = 0.25
    @State private var outerRippleOpacity: Double = 0.0
    @State private var innerRippleScale: CGFloat = 0.20
    @State private var innerRippleOpacity: Double = 0.0

    private var isFrontBusy: Bool {
        !appState.status.killSwitchTripped && (appState.hudDeck.first?.isBusy ?? appState.isAgentBusy)
    }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let isStopped = appState.status.killSwitchTripped
        let isPrivate = appState.isHandoffPreviewPrivate
        let isCompleted = appState.hasCompletedHUDAction && !isStopped && !isFrontBusy && !isPrivate

        ZStack {
            Color.white

            if isPrivate {
                handoffPrivacyCard
                    .transition(.identity)
            } else if appState.chromePreviewHidden && !appState.isBrowserStreamActive {
                PrivatePreviewPlaceholder()
                    .transition(.opacity)
            } else if videoSink.hasReceivedFrame {
                LiveVideoSurfaceView(videoSink: videoSink)
                    .transition(.opacity)

                if !isCompleted {
                    videoSpatialOverlay
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            } else {
                softOnboardingState
                    .transition(.opacity)
            }

            // Keep active preview frameless and calm; only show a soft red aura when Emergency Stop is tripped
            if isStopped {
                cardShape
                    .stroke(MinimalHUDPalette.stopRed.opacity(0.20), lineWidth: 4.0)
                    .blur(radius: 3.5)
                    .clipShape(cardShape)
                    .allowsHitTesting(false)
            }

            // OpenAI-style airy translucent white frosted completion overlay + soft light-green check
            if isCompleted {
                completionVeilOverlay
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }

            if !isPrivate {
                whisperFloatingChrome(isCompleted: isCompleted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(cardShape)
        .overlay(
            Group {
                if isPrivate {
                    cardShape.strokeBorder(UseMacTheme.statusAmber, lineWidth: 1.75)
                } else if isStopped {
                    cardShape
                        .strokeBorder(MinimalHUDPalette.stopRed.opacity(0.75), lineWidth: 1.75)
                } else {
                    cardShape
                        .strokeBorder(
                            Color.black.opacity(isHovering ? 0.13 : 0.085),
                            lineWidth: 0.75
                        )
                }
            }
            .allowsHitTesting(false)
        )
        .environment(\.colorScheme, .light)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.16)) {
                isHovering = hovering
            }
        }
        .animation(isPrivate ? nil : .easeInOut(duration: 0.18), value: videoSink.hasReceivedFrame)
        .animation(isPrivate ? nil : .easeInOut(duration: 0.16), value: appState.latestCaptionItem?.id)
        .animation(isPrivate ? nil : .easeOut(duration: 0.28), value: isCompleted)
        .onAppear {
            guard isCompleted else { return }
            completionReveal = false
            completionRingScale = 0.65
            completionRingOpacity = 0.85
            withAnimation(.spring(response: 0.36, dampingFraction: 0.72)) {
                completionReveal = true
            }
            withAnimation(.easeOut(duration: 0.65)) {
                completionRingScale = 1.65
                completionRingOpacity = 0.0
            }
        }
        .onChange(of: isCompleted) { _, completed in
            guard completed else {
                completionReveal = false
                completionRingScale = 0.65
                completionRingOpacity = 0.0
                return
            }
            completionReveal = false
            completionRingScale = 0.65
            completionRingOpacity = 0.85
            withAnimation(.spring(response: 0.36, dampingFraction: 0.72)) {
                completionReveal = true
            }
            withAnimation(.easeOut(duration: 0.65)) {
                completionRingScale = 1.65
                completionRingOpacity = 0.0
            }
        }
        .onChange(of: appState.virtualClickPulseId) { _, pulseId in
            guard pulseId != nil else { return }
            withAnimation(.spring(response: 0.14, dampingFraction: 0.65)) {
                cursorPressScale = 0.85
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 110_000_000)
                withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
                    cursorPressScale = 1.0
                }
            }

            outerRippleScale = 0.25
            outerRippleOpacity = 0.92
            innerRippleScale = 0.20
            innerRippleOpacity = 0.78
            withAnimation(.easeOut(duration: 0.50)) {
                outerRippleScale = 2.6
                outerRippleOpacity = 0.0
            }
            withAnimation(.easeOut(duration: 0.38).delay(0.04)) {
                innerRippleScale = 1.75
                innerRippleOpacity = 0.0
            }
        }
    }

    // MARK: - OpenAI-Style Frosted White Completion Veil

    private var completionVeilOverlay: some View {
        let mintSurface = Color(red: 0.902, green: 0.980, blue: 0.941) // #E6FAF0
        let mintBorder = Color(red: 0.235, green: 0.773, blue: 0.533)  // #3CC588
        let mintCheck = Color(red: 0.118, green: 0.659, blue: 0.431)   // #1EA86E
        let labelText: String = {
            if let title = appState.latestCaptionItem?.title.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty,
               title.count <= 34 {
                return title
            }
            return String(localized: "Done")
        }()

        return ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(0.62)

            Color.white.opacity(0.72)

            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .stroke(mintBorder.opacity(0.32), lineWidth: 1.5)
                        .frame(width: 46, height: 46)
                        .scaleEffect(completionRingScale)
                        .opacity(completionRingOpacity)

                    Circle()
                        .fill(mintSurface)
                        .frame(width: 46, height: 46)
                        .overlay(
                            Circle()
                                .strokeBorder(mintBorder.opacity(0.28), lineWidth: 1.0)
                        )
                        .shadow(color: mintCheck.opacity(0.10), radius: 10, x: 0, y: 3)

                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(mintCheck)
                }
                .scaleEffect(completionReveal ? 1.0 : 0.62)
                .opacity(completionReveal ? 1.0 : 0.0)

                Text(labelText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MinimalHUDPalette.ink.opacity(0.74))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 16)
                    .offset(y: completionReveal ? 0 : 5)
                    .opacity(completionReveal ? 1.0 : 0.0)

                if let agent = appState.frontAgentName {
                    Text("by \(agent)")
                        .font(.system(size: 10))
                        .foregroundStyle(MinimalHUDPalette.softIcon)
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .opacity(completionReveal ? 1.0 : 0.0)
                }
            }
        }
    }

    // MARK: - Whisper-Quiet Floating Chrome (No Screen Pill, Nearly Invisible CTAs)

    private var handoffPrivacyCard: some View {
        VStack(spacing: 6) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(UseMacTheme.statusAmber)
                .accessibilityHidden(true)
            Text("Your turn")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MinimalHUDPalette.ink)
            Text("Preview paused for privacy")
                .font(.system(size: 11))
                .foregroundStyle(MinimalHUDPalette.softIcon)
            if let target = appState.activeHumanHandoff?.target.targetDisplayName {
                Text(target)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MinimalHUDPalette.ink)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(UseMacTheme.surface(.light))
        .accessibilityElement(children: .combine)
    }

    private func whisperFloatingChrome(isCompleted: Bool) -> some View {
        let controlsOpacity: Double = {
            if isHovering { return 1.0 }
            if isCompleted { return 0.0 }
            if !videoSink.hasReceivedFrame { return 0.55 }
            if !isFrontBusy { return 0.80 }
            return 0.0
        }()
        let controlsInteractive = isHovering || (!isCompleted && (!videoSink.hasReceivedFrame || !isFrontBusy))

        return VStack(spacing: 0) {
            HStack(spacing: 2) {
                if !isCompleted, let agent = appState.frontAgentName {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(isFrontBusy ? MinimalHUDPalette.liveGreen : MinimalHUDPalette.softIcon)
                        Text(agent)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MinimalHUDPalette.ink)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.90), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.10), radius: 3, x: 0, y: 1)
                    .help(agent)
                }
                Spacer(minLength: 0)

                HStack(spacing: 1) {
                    WhisperIconButton(
                        systemName: "minus",
                        showGlassBackdrop: false,
                        help: String(localized: "Minimize to Pill")
                    ) {
                        appState.markControlTap()
                        appState.toggleHUDCollapsed()
                    }

                    WhisperIconButton(
                        systemName: "xmark",
                        showGlassBackdrop: false,
                        help: appState.hudDeck.count > 1 ? String(localized: "Close Front Card") : String(localized: "Close Preview (⌥Space)")
                    ) {
                        appState.dismissFrontHUDCard()
                    }
                }
                .padding(.horizontal, 3)
                .padding(.vertical, 2)
                .background(
                    Color.white.opacity(isHovering ? 0.96 : 0.86),
                    in: Capsule(style: .continuous)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.14), radius: 4, x: 0, y: 1.5)
                .opacity(controlsOpacity)
                .allowsHitTesting(controlsInteractive)
            }

            Spacer(minLength: 0)

            // Only what is happening: stopping and resuming are in the UseMac menu and on ⌘⇧⎋.
            HStack(spacing: 6) {
                if !isCompleted, let caption = appState.latestCaptionItem {
                    captionPill(caption)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                Spacer(minLength: 0)
            }
        }
        .padding(7)
    }

    private func captionPill(_ caption: LiveActivityItem) -> some View {
        // A failed caption is finished work: a failure mark and its reason, never a spinner (ActivityCaption.mark).
        let mark = ActivityCaption.mark(
            isInProgress: caption.isInProgress,
            success: caption.success,
            agentBusy: isFrontBusy,
            stopped: appState.status.killSwitchTripped
        )
        let reason = mark == .failed ? caption.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        return HStack(spacing: 5) {
            switch mark {
            case .progress:
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.6)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MinimalHUDPalette.stopRed)
            case .done:
                Circle()
                    .fill(MinimalHUDPalette.liveGreen)
                    .frame(width: 4.5, height: 4.5)
            }

            if let agent = caption.agentName, agent != appState.frontAgentName {
                Text(agent)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MinimalHUDPalette.ink)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text("·")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MinimalHUDPalette.whisper)
            }

            Text(caption.title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(MinimalHUDPalette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if let reason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 10))
                    .foregroundStyle(MinimalHUDPalette.ink.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .help(reason.map { "\(caption.title): \($0)" } ?? caption.title)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.88), in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.black.opacity(0.05), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.07), radius: 3, x: 0, y: 1)
    }

    // MARK: - Soft, Gentle Onboarding State

    @ViewBuilder
    private var softOnboardingState: some View {
        if appState.streamStatus == .permissionRequired || !appState.status.permissions.screenRecordingGranted {
            VStack(spacing: 8) {
                Image(systemName: "display")
                    .font(.system(size: 17, weight: .light))
                    .foregroundStyle(MinimalHUDPalette.whisper)

                Text("Screen Recording required")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(MinimalHUDPalette.whisper)

                Button {
                    appState.triggerPermissionFlow(for: .screenRecording, prompt: true)
                } label: {
                    Text("Enable Live View")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MinimalHUDPalette.ink.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            isEnableHovered ? MinimalHUDPalette.softPillHover : MinimalHUDPalette.softPillBg,
                            in: Capsule(style: .continuous)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .onHover { isEnableHovered = $0 }
            }
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .opacity(0.42)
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
                            .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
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
            previewSize: previewSize
        ) {
            let boxW = max(4, mapped.width)
            let boxH = max(4, mapped.height)

            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .fill(Color.accentColor.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.0)
                )
                .frame(width: boxW, height: boxH)
                .position(x: mapped.minX + boxW / 2, y: mapped.minY + boxH / 2)
                .animation(.easeOut(duration: 0.14), value: rect)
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
            tolerance: tolerance
        ) {
            let px = mapped.x
            let py = mapped.y

            ZStack(alignment: .topLeading) {
                if outerRippleOpacity > 0.01 {
                    Circle()
                        .stroke(MinimalHUDPalette.activeSky, lineWidth: 1.25)
                        .frame(width: 13, height: 13)
                        .scaleEffect(outerRippleScale)
                        .opacity(outerRippleOpacity)
                        .offset(x: -6.5, y: -6.5)
                }

                if innerRippleOpacity > 0.01 {
                    Circle()
                        .fill(MinimalHUDPalette.activeSky.opacity(0.20))
                        .overlay(
                            Circle()
                                .stroke(MinimalHUDPalette.activeSky.opacity(0.55), lineWidth: 1.0)
                        )
                        .frame(width: 10, height: 10)
                        .scaleEffect(innerRippleScale)
                        .opacity(innerRippleOpacity)
                        .offset(x: -5, y: -5)
                }

                ZStack {
                    AgentCursorShape()
                        .stroke(
                            Color.white,
                            style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                        )
                        .shadow(color: Color.black.opacity(0.24), radius: 2.5, x: 0, y: 1.0)

                    AgentCursorShape()
                        .fill(
                            LinearGradient(
                                colors: [
                                    MinimalHUDPalette.cursorInkTop,
                                    MinimalHUDPalette.cursorInkBottom
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
                .frame(width: 11.5, height: 14)
                .scaleEffect(cursorPressScale, anchor: .topLeading)

                if let label = appState.virtualAgentLabel, !label.isEmpty {
                    let displayLabel = label.count > 22 ? String(label.prefix(21)) + "…" : label
                    let flipLeft = previewSize.width > 0 ? (px / previewSize.width) > 0.62 : false
                    let flipUp = previewSize.height > 0 ? (py / previewSize.height) > 0.80 : false
                    ZStack(alignment: flipLeft ? .topTrailing : .topLeading) {
                        Text(displayLabel)
                            .font(.system(size: 8.0, weight: .medium, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                LinearGradient(
                                    colors: [
                                        MinimalHUDPalette.cursorInkTop,
                                        MinimalHUDPalette.cursorInkBottom
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                in: Capsule(style: .continuous)
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                            )
                            .shadow(color: Color.black.opacity(0.18), radius: 2.5, x: 0, y: 1)
                    }
                    .frame(width: 0, height: 0, alignment: flipLeft ? .topTrailing : .topLeading)
                    .offset(x: flipLeft ? -4 : 9, y: flipUp ? -14 : 10)
                }
            }
            .frame(width: 0, height: 0, alignment: .topLeading)
            .position(x: px, y: py)
            .animation(.spring(response: 0.20, dampingFraction: 0.82), value: point)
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
