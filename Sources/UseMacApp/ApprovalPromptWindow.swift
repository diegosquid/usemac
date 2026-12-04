import AppKit
import Combine
import SwiftUI
import UseMacEngine
import UseMacProtocol

/// Lays out the two physical-click panels together, independently of their brokers.
@MainActor
final class HUDPromptDock {
    private let appState: AppState
    private let hud: ActivityHUDController
    private var panels: [String: ApprovalPromptPanel] = [:]
    private var active: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    private let gap: CGFloat = 8
    static let width: CGFloat = 368

    init(appState: AppState, hud: ActivityHUDController) {
        self.appState = appState
        self.hud = hud

        appState.$hudCorner.map { _ in () }
            .merge(with: appState.$hudOffset.map { _ in () })
            .merge(with: appState.$isHUDVisible.map { _ in () })
            .merge(with: appState.$isHUDCollapsed.map { _ in () })
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification).map { _ in () })
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didMoveNotification)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didResizeNotification))
                .filter { $0.object is ActivityHUDPanel }
                .map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.layout() }
            .store(in: &cancellables)
    }

    func update(_ panel: ApprovalPromptPanel, id: String, visible: Bool) {
        panels[id] = panel
        if visible {
            active.insert(id)
            layout()
            panel.orderFrontRegardless()
            // SwiftUI draws the new content on its next pass; measure again once it has.
            DispatchQueue.main.async { [weak self] in self?.layout() }
        } else {
            active.remove(id)
            if panel.isVisible { panel.orderOut(nil) }
            appState.engine.setProtectedPromptFrame(nil, id: id)
            layout()
        }
    }

    private func layout() {
        let visiblePanels = ["human_handoff", "approval"].compactMap { id in
            active.contains(id) ? panels[id].map { (id, $0) } : nil
        }
        guard !visiblePanels.isEmpty else { return }

        let previewFrame = hud.panelFrame
        let screen = NSScreen.screens.first {
            $0.frame.contains(CGPoint(x: previewFrame.midX, y: previewFrame.midY))
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame.insetBy(dx: 14, dy: 14) else { return }
        let corner = appState.hudCorner
        let trailing = corner == .topTrailing || corner == .bottomTrailing
        let bottom = corner == .bottomLeading || corner == .bottomTrailing
        let besidePreview = hud.isVisible && !appState.isHUDCollapsed && !active.contains("human_handoff")
        let heights = visiblePanels.map { _, panel -> CGFloat in
            panel.contentView?.layoutSubtreeIfNeeded()
            return max(44, ceil(panel.contentView?.fittingSize.height ?? 180))
        }
        let total = heights.reduce(0, +) + CGFloat(visiblePanels.count - 1) * gap
        let preferredY = bottom
            ? (besidePreview ? previewFrame.maxY + gap : visible.minY)
            : (besidePreview ? previewFrame.minY - gap : visible.maxY) - total
        let y = min(max(preferredY, visible.minY), max(visible.minY, visible.maxY - total))
        // Line up with the preview's outer edge wherever the user put it; without a preview, use the screen's edge.
        let alignedX = hud.isVisible
            ? (trailing ? previewFrame.maxX - Self.width : previewFrame.minX)
            : (trailing ? visible.maxX - Self.width : visible.minX)
        let x = min(max(alignedX, visible.minX), max(visible.minX, visible.maxX - Self.width))
        var edge = bottom ? y : y + total
        let layout = zip(visiblePanels, heights).map { entry, height in
            let (id, panel) = entry
            let frame = CGRect(x: round(x), y: round(bottom ? edge : edge - height),
                               width: Self.width, height: height)
            edge += bottom ? height + gap : -(height + gap)
            return (id, panel, frame)
        }

        // Protect both the old and new areas until every window has moved.
        for (id, panel, frame) in layout {
            let protected = panel.isVisible ? frame.union(panel.frame) : frame
            appState.engine.setProtectedPromptFrame(Self.globalTopLeftRect(protected), id: id)
        }
        for (_, panel, frame) in layout where panel.frame != frame {
            panel.rearm()
            panel.setFrame(frame, display: true)
        }
        for (id, _, frame) in layout {
            appState.engine.setProtectedPromptFrame(Self.globalTopLeftRect(frame), id: id)
        }
    }

    /// Cocoa screen coordinates (bottom-left origin) to global CGEvent coordinates.
    private static func globalTopLeftRect(_ frame: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.maxY
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }
}

@MainActor
final class ApprovalPromptController {
    private let appState: AppState
    private let dock: HUDPromptDock
    private let panel = ApprovalPromptPanel()
    private let model = ApprovalPromptModel()
    /// A reminder in Notification Center; it never answers the prompt.
    private let notifier = ApprovalNotifier.shared

    init(appState: AppState, dock: HUDPromptDock) {
        self.appState = appState
        self.dock = dock
        let broker = appState.engine.approvals
        let rawTimeout = UserDefaults.standard.object(forKey: ApprovalTiming.timeoutDefaultsKey) as? Int
        broker.timeoutSeconds = ApprovalTiming.clampedTimeoutSeconds(rawTimeout)

        let notifier = notifier
        panel.contentView = NSHostingView(rootView: ApprovalPromptView(model: model, arming: panel.arming) {
            promptId, decision, click in
            if broker.decide(promptId: promptId, decision: decision, click: click.click) {
                notifier.promptAnswered(promptId: promptId)
            }
        })
        panel.onIgnoredInput = { [weak self] sourcePid in
            guard let self, let prompt = self.model.prompt else { return }
            self.appState.engine.noteIgnoredApprovalInput(promptId: prompt.id, sourcePid: sourcePid)
        }
        notifier.onShowPrompt = { [weak self] in
            self?.refresh()
        }
        broker.onChange = { [weak self] in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        let prompt = appState.engine.approvals.currentPrompt
        if model.prompt != prompt { panel.rearm() }
        panel.promptId = prompt?.id
        model.prompt = prompt
        dock.update(panel, id: "approval", visible: prompt != nil)
        notifier.promptChanged(to: prompt)
    }
}

@MainActor
final class HumanHandoffPromptController {
    private let panel = ApprovalPromptPanel()
    private let model = HumanHandoffPromptModel()
    private var subscription: AnyCancellable?

    init(appState: AppState, dock: HUDPromptDock) {
        panel.sharingType = .none
        panel.isPrivateHandoff = true
        panel.contentView = NSHostingView(rootView: HumanHandoffPromptView(model: model, arming: panel.arming) {
            [weak appState] prompt, decision, click in
            Task { @MainActor in
                guard let appState else { return }
                let accepted = await appState.engine.humanHandoffs.decide(
                    handoffId: prompt.id, generation: prompt.generation, decision: decision, click: click
                )
                if accepted, decision == .takeOver {
                    appState.focusVerifiedHandoffTarget(prompt.target)
                }
            }
        })
        subscription = appState.$activeHumanHandoff.removeDuplicates().sink { [weak self] prompt in
            guard let self else { return }
            self.panel.rearm()
            self.panel.promptId = prompt?.id
            self.panel.promptGeneration = prompt?.generation ?? 0
            self.model.prompt = prompt
            // After Open tab, a Chrome handoff is answered from the pill inside the tab (Done or Cancel there);
            // the HUD's "Your turn" card still brings the user back to it. A native app keeps the pill here.
            let answeredInTab = prompt?.userTookOver == true && prompt?.target.kind == .browser
            dock.update(self.panel, id: "human_handoff", visible: prompt != nil && !answeredInTab)
        }
        appState.engine.hasTrustedHandoffPresenter = true
    }
}

@MainActor
private final class PromptClickArming: ObservableObject {
    @Published var readyAt: TimeInterval = .greatestFiniteMagnitude
}

@MainActor
final class ApprovalPromptModel: ObservableObject {
    @Published var prompt: ApprovalPrompt?
}

/// A panel that never becomes key (so no keystroke reaches it) and drops pointer events some process posted.
final class ApprovalPromptPanel: NSPanel {
    var onIgnoredInput: ((Int64) -> Void)?

    fileprivate let arming = PromptClickArming()
    var promptId: String?
    var promptGeneration: UInt64 = 0
    var isPrivateHandoff = false

    func rearm() {
        arming.readyAt = ProcessInfo.processInfo.systemUptime + ApprovalInputCheck.armingDelaySeconds
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: HUDPromptDock.width, height: 160),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if Self.isPointerEvent(event.type), !ApprovalInputCheck.isPhysical(event.cgEvent) {
            if Self.isPress(event.type) {
                onIgnoredInput?(ApprovalInputCheck.sourcePid(of: event.cgEvent) ?? -1)
            }
            return
        }
        super.sendEvent(event)
    }

    private static func isPointerEvent(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .mouseMoved, .mouseEntered, .mouseExited, .scrollWheel,
             .pressure, .tabletPoint, .tabletProximity:
            return true
        default:
            return false
        }
    }

    private static func isPress(_ type: NSEvent.EventType) -> Bool {
        type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
    }
}

private struct InterventionPrompt<Details: View, Actions: View>: View {
    let title: String
    let context: String
    let deadline: Date
    let waitingBehind: Int
    @ViewBuilder let details: Details
    @ViewBuilder let actions: Actions

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    PromptDeadline(deadline: deadline)
                }
                if !context.isEmpty {
                    Text(context)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(context)
                }
            }
            details
            actions
            HStack(spacing: 5) {
                Image(systemName: "lock").accessibilityHidden(true)
                Text("Only you can respond")
                Spacer(minLength: 0)
                if waitingBehind > 0 { Text("+\(waitingBehind) waiting") }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: HUDPromptDock.width, alignment: .leading)
        .promptSurface(colorScheme)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PromptDeadline: View {
    let deadline: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { timeline in
            let seconds = max(0, Int(deadline.timeIntervalSince(timeline.date).rounded(.up)))
            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityLabel("Time remaining")
                .accessibilityValue("\(seconds) seconds")
        }
    }
}

private extension View {
    func promptSurface(_ scheme: ColorScheme) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return background(UseMacTheme.surface(scheme), in: shape)
            .overlay(shape.strokeBorder(UseMacTheme.strongHairline(scheme)).allowsHitTesting(false))
    }
}

private struct ApprovalPromptView: View {
    @ObservedObject var model: ApprovalPromptModel
    @ObservedObject var arming: PromptClickArming
    @Environment(\.colorScheme) private var colorScheme
    let onDecide: (String, ApprovalBroker.Decision, ApprovalInputCheck.BoundPhysicalClick) -> Void

    var body: some View {
        if let prompt = model.prompt {
            InterventionPrompt(
                title: String(localized: "Allow this step?"), context: promptContext(prompt.target, prompt.agentName),
                deadline: prompt.deadline, waitingBehind: prompt.waitingBehind
            ) {
                VStack(alignment: .leading, spacing: 9) {
                    ViewThatFits(in: .vertical) {
                        approvalSteps(prompt.steps).fixedSize(horizontal: false, vertical: true)
                        ScrollView { approvalSteps(prompt.steps) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: 108, alignment: .leading)
                    if prompt.canAllowForTask {
                        let kinds = ListFormatter.localizedString(byJoining: prompt.kinds
                            .sorted { $0.rawValue < $1.rawValue }.map(grantLabel))
                        Text("For this task: also allows \(kinds) here until the task ends.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } actions: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        button(String(localized: "Deny"), .deny, prompt: prompt)
                        Spacer(minLength: 0)
                        if prompt.canAllowForTask { button(String(localized: "Allow for this task"), .allowForTask, prompt: prompt) }
                        button(String(localized: "Allow once"), .allowOnce, prompt: prompt, primary: true)
                    }
                    VStack(alignment: .trailing, spacing: 6) {
                        if prompt.canAllowForTask { button(String(localized: "Allow for this task"), .allowForTask, prompt: prompt) }
                        HStack(spacing: 6) {
                            button(String(localized: "Deny"), .deny, prompt: prompt)
                            button(String(localized: "Allow once"), .allowOnce, prompt: prompt, primary: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
    }

    private func approvalSteps(_ steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                Text(step)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UseMacTheme.subtleFill(colorScheme), in: RoundedRectangle(cornerRadius: 8))
    }

    private func grantLabel(_ kind: ApprovalKind) -> String {
        switch kind {
        case .shortcut: String(localized: "⌘/⌃ shortcuts")
        case .upload: String(localized: "uploads")
        case .script: String(localized: "page scripts")
        case .targetRule: String(localized: "actions in this target")
        case .sitePermission: String(localized: "site permissions")
        }
    }

    private func button(
        _ title: String, _ decision: ApprovalBroker.Decision, prompt: ApprovalPrompt, primary: Bool = false
    ) -> some View {
        PromptPhysicalButton(title: title, promptId: prompt.id, generation: 0,
                             buttonId: decision.rawValue, arming: arming, primary: primary) { click in
            onDecide(prompt.id, decision, click)
        }
    }
}

@MainActor
private final class HumanHandoffPromptModel: ObservableObject {
    @Published var prompt: HumanHandoffPrompt?
}

private struct HumanHandoffPromptView: View {
    @ObservedObject var model: HumanHandoffPromptModel
    @ObservedObject var arming: PromptClickArming
    @Environment(\.colorScheme) private var colorScheme
    let onDecide: (HumanHandoffPrompt, HumanHandoffDecision, ApprovalInputCheck.BoundPhysicalClick) -> Void

    var body: some View {
        if let prompt = model.prompt {
            if prompt.userTookOver {
                HStack(spacing: 8) {
                    Text("You're on \(subject(prompt))")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    PromptDeadline(deadline: prompt.deadline)
                    button(String(localized: "Done"), .continue, prompt: prompt, primary: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(width: HUDPromptDock.width)
                .promptSurface(colorScheme)
            } else {
                InterventionPrompt(
                    title: Self.promptTitle(prompt.title), context: promptContext(subject(prompt), prompt.agentName),
                    deadline: prompt.deadline, waitingBehind: prompt.waitingBehind
                ) {
                    if !prompt.reason.isEmpty {
                        ViewThatFits(in: .vertical) {
                            reason(prompt.reason)
                            ScrollView { reason(prompt.reason) }
                        }
                        .frame(maxWidth: .infinity, maxHeight: 108, alignment: .leading)
                    }
                } actions: {
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        button(String(localized: "Cancel"), .cancel, prompt: prompt)
                        button(prompt.target.kind == .browser ? String(localized: "Open tab") : String(localized: "Open window"),
                               .takeOver, prompt: prompt, primary: true)
                    }
                }
            }
        }
    }

    private func reason(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func subject(_ prompt: HumanHandoffPrompt) -> String {
        let target = prompt.target
        let host = target.browserUrl.flatMap { URL(string: $0)?.host }
        return host ?? target.appName ?? target.targetDisplayName
    }

    private static func promptTitle(_ title: String) -> String {
        if title.isEmpty { return String(localized: "Your turn") }
        if title == "Human input needed" { return String(localized: "Human input needed") }
        return title
    }

    private func button(
        _ title: String, _ decision: HumanHandoffDecision, prompt: HumanHandoffPrompt, primary: Bool = false
    ) -> some View {
        PromptPhysicalButton(title: title, promptId: prompt.id, generation: prompt.generation,
                             buttonId: decision.rawValue, arming: arming, primary: primary) { click in
            onDecide(prompt, decision, click)
        }
    }
}

private func promptContext(_ target: String, _ agentName: String?) -> String {
    [target, agentName ?? ""].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }.joined(separator: " · ")
}

private struct PromptPhysicalButton: View {
    let title: String
    let promptId: String
    let generation: UInt64
    let buttonId: String
    @ObservedObject var arming: PromptClickArming
    let primary: Bool
    let onClick: (ApprovalInputCheck.BoundPhysicalClick) -> Void
    @State private var pressed = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(primary ? UseMacTheme.inkForeground(colorScheme) : .primary)
            .fixedSize()
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(primary ? UseMacTheme.inkBackground(colorScheme) : UseMacTheme.surface(colorScheme), in: shape)
            .overlay(shape.strokeBorder(primary ? .clear : UseMacTheme.strongHairline(colorScheme)))
            .opacity(ProcessInfo.processInfo.systemUptime < arming.readyAt ? 0.58 : (pressed ? 0.78 : 1))
            .accessibilityHidden(true)
            .overlay(
                PromptClickTarget(title: title, promptId: promptId, generation: generation, buttonId: buttonId,
                                  onPressChange: { pressed = $0 }, onClick: onClick)
            )
    }
}

private struct PromptClickTarget: NSViewRepresentable {
    let title: String
    let promptId: String
    let generation: UInt64
    let buttonId: String
    let onPressChange: (Bool) -> Void
    let onClick: (ApprovalInputCheck.BoundPhysicalClick) -> Void

    func makeNSView(context: Context) -> PromptClickTargetView {
        PromptClickTargetView()
    }

    func updateNSView(_ view: PromptClickTargetView, context: Context) {
        view.title = title
        view.promptId = promptId
        view.generation = generation
        view.buttonId = buttonId
        view.onPressChange = onPressChange
        view.onClick = onClick
    }
}

/// Both halves must belong to the same physical button, prompt generation and window layout.
private final class PromptClickTargetView: NSView {
    var title = ""
    var promptId = ""
    var generation: UInt64 = 0
    var buttonId = ""
    var onPressChange: ((Bool) -> Void)?
    var onClick: ((ApprovalInputCheck.BoundPhysicalClick) -> Void)?

    private var down: (event: CGEvent, time: TimeInterval,
                       context: ApprovalInputCheck.PhysicalClickContext, buttonFrame: CGRect)?

    private func clickContext(in panel: ApprovalPromptPanel) -> ApprovalInputCheck.PhysicalClickContext? {
        guard panel.isVisible, panel.promptId == promptId, panel.promptGeneration == generation else { return nil }
        return .init(promptId: promptId, generation: generation, buttonId: buttonId, frame: panel.frame)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        down = nil
        onPressChange?(false)
        guard let panel = window as? ApprovalPromptPanel, let context = clickContext(in: panel),
              isInside(event), let cgEvent = event.cgEvent, ApprovalInputCheck.isPhysical(cgEvent),
              event.timestamp >= panel.arming.readyAt else { return }
        down = (cgEvent, event.timestamp, context, convert(bounds, to: nil))
        onPressChange?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard down != nil else { return }
        onPressChange?(isInside(event))
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            down = nil
            onPressChange?(false)
        }
        guard let down, let panel = window as? ApprovalPromptPanel else { return }
        guard let upContext = clickContext(in: panel), down.context == upContext,
              down.buttonFrame == convert(bounds, to: nil) else {
            panel.rearm()
            return
        }
        guard isInside(event), let click = ApprovalInputCheck.verifyBoundClick(
            down: down.event, up: event.cgEvent, downTime: down.time, upTime: event.timestamp,
            armedAt: panel.arming.readyAt, downContext: down.context, upContext: upContext
        ) else { return }
        onClick?(click)
    }

    private func isInside(_ event: NSEvent) -> Bool {
        bounds.contains(convert(event.locationInWindow, from: nil))
    }

    // Readable by VoiceOver, but not pressable: an Accessibility client must never answer the prompt.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { title }
    override func accessibilityHelp() -> String? {
        "Click it with the mouse or trackpad. Accessibility actions can't press it."
    }
    override func accessibilityPerformPress() -> Bool { false }
}

/// A physical-click-only button area shared by other windows (setup, problem report, Debug capture). It tracks the click itself and hands over a `PhysicalClick` only when
/// both the press and the release came from the HID system. It refuses AXPress.
struct ApprovalClickTarget: NSViewRepresentable {
    let title: String
    let armedAt: TimeInterval
    let onPressChange: (Bool) -> Void
    let onClick: (ApprovalInputCheck.PhysicalClick) -> Void

    func makeNSView(context: Context) -> ApprovalClickTargetView {
        let view = ApprovalClickTargetView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: ApprovalClickTargetView, context: Context) {
        update(nsView)
    }

    private func update(_ view: ApprovalClickTargetView) {
        view.title = title
        view.armedAt = armedAt
        view.onPressChange = onPressChange
        view.onClick = onClick
    }
}

final class ApprovalClickTargetView: NSView {
    var title = ""
    var armedAt: TimeInterval = .greatestFiniteMagnitude
    var onPressChange: ((Bool) -> Void)?
    var onClick: ((ApprovalInputCheck.PhysicalClick) -> Void)?

    private var downEvent: CGEvent?
    private var downTime: TimeInterval = 0

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        // The panel already dropped posted events; check again here so the button never depends on the window.
        guard ApprovalInputCheck.isPhysical(event.cgEvent), event.timestamp >= armedAt else {
            downEvent = nil
            return
        }
        downEvent = event.cgEvent
        downTime = event.timestamp
        onPressChange?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard downEvent != nil else { return }
        onPressChange?(isInside(event))
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            downEvent = nil
            onPressChange?(false)
        }
        guard let down = downEvent, isInside(event),
              let click = ApprovalInputCheck.verifyClick(
                down: down,
                up: event.cgEvent,
                downTime: downTime,
                upTime: event.timestamp,
                armedAt: armedAt
              ) else { return }
        onClick?(click)
    }

    private func isInside(_ event: NSEvent) -> Bool {
        bounds.contains(convert(event.locationInWindow, from: nil))
    }

    // Readable by VoiceOver, but not pressable: an Accessibility client must never answer the prompt.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { title }
    override func accessibilityHelp() -> String? {
        "Click it with the mouse or trackpad. Accessibility actions can't press it."
    }
    override func accessibilityPerformPress() -> Bool { false }
}
