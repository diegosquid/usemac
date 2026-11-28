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
    static let width: CGFloat = 316

    init(appState: AppState, hud: ActivityHUDController) {
        self.appState = appState
        self.hud = hud

        appState.$hudCorner.map { _ in () }
            .merge(with: appState.$isHUDVisible.map { _ in () })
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
        } else {
            active.remove(id)
            if panel.isVisible { panel.orderOut(nil) }
            appState.engine.setProtectedPromptFrame(nil, id: id)
            layout()
        }
    }

    private func layout() {
        let stack = ["human_handoff", "approval"].compactMap { id in
            active.contains(id) ? panels[id].map { (id, $0) } : nil
        }
        guard !stack.isEmpty else { return }

        let hudFrame = appState.isHUDVisible && hud.isVisible ? hud.panelFrame : nil
        let screen = hudFrame.flatMap { frame in
            NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame.insetBy(dx: 4, dy: 4) else { return }
        let corner = appState.hudCorner
        let trailing = corner == .topTrailing || corner == .bottomTrailing
        let bottom = corner == .bottomLeading || corner == .bottomTrailing
        let heights = stack.map { _, panel in
            panel.contentView?.layoutSubtreeIfNeeded()
            return max(120, ceil(panel.contentView?.fittingSize.height ?? 120))
        }
        let total = heights.reduce(0, +) + CGFloat(stack.count - 1) * gap
        let width = Self.width
        let x = trailing ? (hudFrame?.maxX ?? visible.maxX - 10) - width : hudFrame?.minX ?? visible.minX + 10
        let preferredY = bottom
            ? (hudFrame.map { $0.maxY + gap } ?? visible.minY + 10)
            : (hudFrame.map { $0.minY - gap } ?? visible.maxY - 10) - total
        // Clamp the whole stack, not each panel: the gap survives display changes.
        let y = min(max(preferredY, visible.minY), max(visible.minY, visible.maxY - total))
        var edge = bottom ? y : y + total
        let layout = zip(stack, heights).map { entry, height in
            let (id, panel) = entry
            let frame = CGRect(x: round(min(max(x, visible.minX), visible.maxX - width)),
                               y: round(bottom ? edge : edge - height), width: width, height: height)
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

    init(appState: AppState, dock: HUDPromptDock) {
        self.appState = appState
        self.dock = dock
        let broker = appState.engine.approvals
        let rawTimeout = UserDefaults.standard.object(forKey: ApprovalTiming.timeoutDefaultsKey) as? Int
        broker.timeoutSeconds = ApprovalTiming.clampedTimeoutSeconds(rawTimeout)

        panel.contentView = NSHostingView(rootView: ApprovalPromptView(model: model, arming: panel.arming) {
            promptId, decision, click in
            broker.decide(promptId: promptId, decision: decision, click: click.click)
        })
        panel.onIgnoredInput = { [weak self] sourcePid in
            guard let self, let prompt = self.model.prompt else { return }
            self.appState.engine.noteIgnoredApprovalInput(promptId: prompt.id, sourcePid: sourcePid)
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
            dock.update(self.panel, id: "human_handoff", visible: prompt != nil)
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

private struct ApprovalPromptView: View {
    @ObservedObject var model: ApprovalPromptModel
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var arming: PromptClickArming
    let onDecide: (String, ApprovalBroker.Decision, ApprovalInputCheck.BoundPhysicalClick) -> Void

    var body: some View {
        if let prompt = model.prompt {
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                card(prompt, now: context.date)
            }
            .frame(width: HUDPromptDock.width)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card(_ prompt: ApprovalPrompt, now: Date) -> some View {
        let remaining = max(0, Int(prompt.deadline.timeIntervalSince(now).rounded(.up)))
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Circle()
                    .fill(UseMacTheme.statusAmber)
                    .frame(width: 6, height: 6)
                Text("Allow this step?")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 6)
                Text("Denied in \(remaining) s")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(remaining <= 10 ? UseMacTheme.statusAmber : Color.secondary)
            }

            if let agent = prompt.agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !agent.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                        .font(.system(size: 9, weight: .semibold))
                    Text(agent)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(UseMacTheme.codeBackground(colorScheme), in: Capsule())
                .help(agent)
            }

            Text(prompt.target)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.secondary)
                .lineLimit(2)
                .truncationMode(.middle)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(prompt.steps.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color.primary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(UseMacTheme.codeBackground(colorScheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            HStack(spacing: 6) {
                button("Deny", decision: .deny, prompt: prompt, primary: false)
                Spacer(minLength: 0)
                if prompt.canAllowForTask {
                    button("Allow for this task", decision: .allowForTask, prompt: prompt, primary: false)
                }
                button("Allow once", decision: .allowOnce, prompt: prompt, primary: true)
            }

            Text(footer(prompt))
                .font(.system(size: 10.5))
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(UseMacTheme.shellBackground(colorScheme), in: shape)
        .overlay(shape.strokeBorder(UseMacTheme.statusAmber.opacity(0.45), lineWidth: 1))
        .padding(1)
    }

    private func footer(_ prompt: ApprovalPrompt) -> String {
        var parts: [String] = []
        if prompt.waitingBehind > 0 {
            parts.append("\(prompt.waitingBehind) more waiting.")
        }
        if prompt.canAllowForTask {
            let kinds = prompt.kinds.sorted { $0.rawValue < $1.rawValue }.map(\.pluralNoun).joined(separator: " and ")
            parts.append("For this task: also allows \(kinds) here until the task ends.")
        }
        parts.append("Click with your mouse or trackpad; agents can't answer this.")
        return parts.joined(separator: " ")
    }

    private func button(
        _ title: String,
        decision: ApprovalBroker.Decision,
        prompt: ApprovalPrompt,
        primary: Bool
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
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                card(prompt, now: context.date)
            }
            .frame(width: HUDPromptDock.width)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card(_ prompt: HumanHandoffPrompt, now: Date) -> some View {
        let remaining = max(0, Int(prompt.deadline.timeIntervalSince(now).rounded(.up)))
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Circle().fill(UseMacTheme.statusAmber).frame(width: 6, height: 6)
                Text(prompt.title.isEmpty ? "Your turn" : prompt.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("\(remaining) s")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let agent = prompt.agentName, !agent.isEmpty {
                Label(agent, systemImage: "cpu")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(UseMacTheme.codeBackground(colorScheme), in: Capsule())
            }

            Text(prompt.target.targetDisplayName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)

            VStack(alignment: .leading, spacing: 4) {
                Text("Agent note").fontWeight(.semibold)
                Text(prompt.reason).lineLimit(4)
            }
            .font(.system(size: 11, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(UseMacTheme.codeBackground(colorScheme), in: RoundedRectangle(cornerRadius: 7))

            if prompt.userTookOver {
                Text("You're in control · click Continue when done.")
                    .fontWeight(.medium)
            }
            if prompt.hasAutoResumePredicate {
                Text("Will also resume automatically when the condition matches.")
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                button("Cancel", .cancel, prompt: prompt)
                Spacer(minLength: 0)
                button("Take Over", .takeOver, prompt: prompt)
                button("Continue", .continue, prompt: prompt, primary: true)
            }

            Text("Click with your mouse or trackpad; agents can't answer this."
                 + (prompt.waitingBehind > 0 ? " \(prompt.waitingBehind) more waiting." : ""))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 10.5))
        .padding(12)
        .background(UseMacTheme.shellBackground(colorScheme), in: shape)
        .overlay(shape.strokeBorder(UseMacTheme.statusAmber.opacity(0.55), lineWidth: 1))
        .padding(1)
    }

    private func button(_ title: String, _ decision: HumanHandoffDecision,
                        prompt: HumanHandoffPrompt, primary: Bool = false) -> some View {
        PromptPhysicalButton(title: title, promptId: prompt.id, generation: prompt.generation,
                             buttonId: decision.rawValue, arming: arming, primary: primary) { click in
            onDecide(prompt, decision, click)
        }
    }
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
        let shape = RoundedRectangle(cornerRadius: 7)
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(primary ? Color(nsColor: .windowBackgroundColor) : Color.primary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(shape.fill(primary ? Color.primary : UseMacTheme.codeBackground(colorScheme)))
            .overlay(shape.strokeBorder(Color.primary.opacity(primary ? 0 : 0.09), lineWidth: 0.8))
            .opacity(ProcessInfo.processInfo.systemUptime < arming.readyAt ? 0.45 : (pressed ? 0.75 : 1))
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
