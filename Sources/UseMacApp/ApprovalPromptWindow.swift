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
    private var widthSinks: [String: (CGFloat) -> Void] = [:]
    static let width: CGFloat = 316
    /// Transparent margin around the floating human-action card, so its drawn shadow isn't clipped.
    static let floatingShadowInset: CGFloat = 22
    /// How much of the deck stays visible beside the floating card, so it reads as a layer on top of the deck.
    static let deckPeek: CGFloat = 26

    /// The floating card is a little wider than the deck it covers (the panel adds the shadow margin).
    static func floatingWidth(forDeckWidth deckWidth: CGFloat?) -> CGFloat {
        max(width, (deckWidth ?? 0) + 28) + 2 * floatingShadowInset
    }

    /// Lets a panel's view follow the width the dock gives it.
    /// The sink returns true when the width changed; SwiftUI then measures the new height on the next pass.
    func setWidthSink(id: String, _ sink: @escaping (CGFloat) -> Bool) {
        widthSinks[id] = { [weak self] width in
            if sink(width) { DispatchQueue.main.async { self?.layout() } }
        }
    }

    init(appState: AppState, hud: ActivityHUDController) {
        self.appState = appState
        self.hud = hud

        appState.$hudCorner.map { _ in () }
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
        let hudFrame = appState.isHUDVisible && hud.isVisible && !appState.isHUDCollapsed ? hud.panelFrame : nil
        var floating: (String, ApprovalPromptPanel, CGRect)?
        if let hudFrame, active.contains("human_handoff"), let panel = panels["human_handoff"] {
            floating = ("human_handoff", panel, floatingFrame(for: panel, over: hudFrame))
        }
        let stack = ["human_handoff", "approval"].compactMap { id in
            active.contains(id) && id != floating?.0 ? panels[id].map { (id, $0) } : nil
        }
        if stack.isEmpty && floating == nil { return }

        let screen = hudFrame.flatMap { frame in
            NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame.insetBy(dx: 4, dy: 4) else { return }
        let corner = appState.hudCorner
        let trailing = corner == .topTrailing || corner == .bottomTrailing
        let bottom = corner == .bottomLeading || corner == .bottomTrailing
        let heights = stack.map { id, panel in
            if id == "human_handoff" { widthSinks[id]?(Self.floatingWidth(forDeckWidth: nil)) }
            panel.contentView?.layoutSubtreeIfNeeded()
            let fitting = ceil(panel.contentView?.fittingSize.height ?? 120)
            return id == "human_handoff" ? max(44, fitting) : max(120, fitting)
        }
        let total = heights.reduce(0, +) + CGFloat(max(stack.count - 1, 0)) * gap
        var layout: [(String, ApprovalPromptPanel, CGRect)] = []
        // Docked panels sit beside the HUD; the floating card, when there is one, already covers part of it.
        let anchor = floating.map { $0.2.insetBy(dx: Self.floatingShadowInset, dy: Self.floatingShadowInset) } ?? hudFrame
        var edge: CGFloat = 0
        if !stack.isEmpty {
            let preferredY = bottom
                ? (anchor.map { $0.maxY + gap } ?? visible.minY + 10)
                : (anchor.map { $0.minY - gap } ?? visible.maxY - 10) - total
            // Clamp the whole stack, not each panel: the gap survives display changes.
            let y = min(max(preferredY, visible.minY), max(visible.minY, visible.maxY - total))
            edge = bottom ? y : y + total
            for ((id, panel), height) in zip(stack, heights) {
                let width = id == "human_handoff" ? Self.floatingWidth(forDeckWidth: nil) : Self.width
                let x = trailing ? (anchor?.maxX ?? visible.maxX - 10) - width : anchor?.minX ?? visible.minX + 10
                let frame = CGRect(x: round(min(max(x, visible.minX), visible.maxX - width)),
                                   y: round(bottom ? edge : edge - height), width: width, height: height)
                edge += bottom ? height + gap : -(height + gap)
                layout.append((id, panel, frame))
            }
        }
        if let floating { layout.append(floating) }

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

    /// The human-action card floats over the deck: centered on it, a little wider, leaving a strip of the deck
    /// visible on the side that faces the middle of the screen.
    private func floatingFrame(for panel: ApprovalPromptPanel, over deck: CGRect) -> CGRect {
        let width = Self.floatingWidth(forDeckWidth: deck.width)
        widthSinks["human_handoff"]?(width)
        panel.contentView?.layoutSubtreeIfNeeded()
        let height = max(44 + 2 * Self.floatingShadowInset, ceil(panel.contentView?.fittingSize.height ?? 200))
        let inset = Self.floatingShadowInset
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: deck.midX, y: deck.midY)) } ?? NSScreen.main
        let visible = (screen?.visibleFrame ?? deck).insetBy(dx: 4 - inset, dy: 4 - inset)
        let bottomCorner = appState.hudCorner == .bottomLeading || appState.hudCorner == .bottomTrailing
        // Cocoa coordinates: y grows upward. Near the bottom the card rises from the deck; near the top it hangs.
        let cardMinY = bottomCorner ? deck.minY + Self.deckPeek : deck.maxY - Self.deckPeek - (height - 2 * inset)
        var frame = CGRect(x: deck.midX - width / 2, y: cardMinY - inset, width: width, height: height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - height)
        return frame.integral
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
        // The card draws its own rounded shadow into a transparent margin.
        panel.hasShadow = false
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
        dock.setWidthSink(id: "human_handoff") { [weak model] width in
            guard let model, model.width != width else { return false }
            model.width = width
            return true
        }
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
    /// Set by `HUDPromptDock` so the card is a little wider than the deck it floats over.
    @Published var width: CGFloat = HUDPromptDock.floatingWidth(forDeckWidth: nil)
}

/// The human-action card. It floats above the HUD deck as its own layer (see `HUDPromptDock`), carries the tag of
/// the task that asked, and has one way forward: Open tab, which takes the user to the target. After that it
/// shrinks to a pill with Done, which resumes by itself when the agent set a condition.
private struct HumanHandoffPromptView: View {
    @ObservedObject var model: HumanHandoffPromptModel
    @ObservedObject var arming: PromptClickArming
    @Environment(\.colorScheme) private var colorScheme
    let onDecide: (HumanHandoffPrompt, HumanHandoffDecision, ApprovalInputCheck.BoundPhysicalClick) -> Void

    var body: some View {
        if let prompt = model.prompt {
            TimelineView(.periodic(from: .now, by: 0.25)) { context in
                Group {
                    if prompt.userTookOver {
                        pill(prompt, now: context.date)
                    } else {
                        card(prompt, now: context.date)
                    }
                }
                // The window shadow follows the drawn shape; this margin keeps it from being clipped.
                .padding(HUDPromptDock.floatingShadowInset)
            }
            .frame(width: model.width)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func card(_ prompt: HumanHandoffPrompt, now: Date) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let tag = HandoffTaskTag(prompt)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(tag.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tag.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(tag.fill, in: Capsule())
                Spacer(minLength: 8)
                countdown(prompt, now: now)
            }

            Text(Self.cardTitle(prompt.title))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .padding(.top, 12)

            Text(prompt.reason)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)

            HStack(spacing: 8) {
                button(String(localized: "Cancel"), .cancel, prompt: prompt)
                Spacer(minLength: 0)
                button(prompt.target.kind == .browser ? String(localized: "Open tab") : String(localized: "Open window"),
                       .takeOver, prompt: prompt, icon: "arrow.up.right")
            }
            .padding(.top, 16)

            HStack(spacing: 5) {
                Image(systemName: "lock").font(.system(size: 9.5, weight: .medium))
                Text("Only your click answers")
                Spacer(minLength: 6)
                if prompt.waitingBehind > 0 { Text("+\(prompt.waitingBehind) waiting") }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .padding(.top, 12)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(UseMacTheme.surface(colorScheme), in: shape)
        .overlay(shape.strokeBorder(UseMacTheme.strongHairline(colorScheme), lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 16, y: 8)
    }

    private func pill(_ prompt: HumanHandoffPrompt, now: Date) -> some View {
        let tag = HandoffTaskTag(prompt)
        return HStack(spacing: 8) {
            Circle()
                .fill(tag.fill)
                .overlay(Circle().strokeBorder(tag.ink.opacity(0.7), lineWidth: 1.5))
                .frame(width: 9, height: 9)
            Text("You're on \(tag.subject)")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            countdown(prompt, now: now)
            button(String(localized: "Done"), .continue, prompt: prompt, filled: true, compact: true)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(UseMacTheme.surface(colorScheme), in: Capsule())
        .overlay(Capsule().strokeBorder(UseMacTheme.strongHairline(colorScheme), lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 14, y: 7)
    }

    /// The engine's default title is English for agents; an agent's own title is shown as it wrote it.
    static func cardTitle(_ title: String) -> String {
        if title.isEmpty { return String(localized: "Your turn") }
        if title == "Human input needed" { return String(localized: "Human input needed") }
        return title
    }

    private func countdown(_ prompt: HumanHandoffPrompt, now: Date) -> some View {
        let remaining = max(0, Int(prompt.deadline.timeIntervalSince(now).rounded(.up)))
        return Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(.secondary)
    }

    private func button(_ title: String, _ decision: HumanHandoffDecision, prompt: HumanHandoffPrompt,
                        icon: String? = nil, filled: Bool = false, compact: Bool = false) -> some View {
        PromptPhysicalButton(title: title, promptId: prompt.id, generation: prompt.generation,
                             buttonId: decision.rawValue, arming: arming, primary: filled,
                             style: compact ? .pill : .outlined, icon: icon) { click in
            onDecide(prompt, decision, click)
        }
    }
}

/// The task tag on the human-action card: a soft color that stays the same for a task, and a short label.
private struct HandoffTaskTag {
    let label: String
    let subject: String
    let fill: Color
    let ink: Color

    private static let palette: [(fill: (Double, Double, Double), ink: (Double, Double, Double))] = [
        ((0.933, 0.929, 0.996), (0.235, 0.204, 0.537)), // violet
        ((0.882, 0.961, 0.933), (0.031, 0.314, 0.255)), // teal
        ((0.980, 0.925, 0.906), (0.443, 0.169, 0.075)), // coral
        ((0.984, 0.918, 0.941), (0.447, 0.141, 0.243)), // pink
        ((0.902, 0.945, 0.984), (0.047, 0.267, 0.486)), // blue
        ((0.980, 0.933, 0.855), (0.388, 0.220, 0.024))  // amber
    ]

    init(_ prompt: HumanHandoffPrompt) {
        let target = prompt.target
        let host = target.browserUrl.flatMap { URL(string: $0)?.host }.map {
            $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0
        }
        subject = host ?? target.appName ?? target.targetDisplayName
        label = [subject, prompt.agentName].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
        // Same task, same color: a stable hash (String.hashValue changes per launch).
        let key = prompt.taskId ?? prompt.id
        let index = Int(key.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value } % UInt32(Self.palette.count))
        let entry = Self.palette[index]
        fill = Color(red: entry.fill.0, green: entry.fill.1, blue: entry.fill.2)
        ink = Color(red: entry.ink.0, green: entry.ink.1, blue: entry.ink.2)
    }
}

private enum PromptButtonStyle {
    case compact, outlined, pill
}

private struct PromptPhysicalButton: View {
    let title: String
    let promptId: String
    let generation: UInt64
    let buttonId: String
    @ObservedObject var arming: PromptClickArming
    let primary: Bool
    var style: PromptButtonStyle = .compact
    var icon: String? = nil
    let onClick: (ApprovalInputCheck.BoundPhysicalClick) -> Void
    @State private var pressed = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let radius: CGFloat = switch style { case .compact: 7; case .outlined: 9; case .pill: 13 }
        let height: CGFloat = switch style { case .compact: 26; case .outlined: 30; case .pill: 26 }
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        HStack(spacing: 5) {
            if let icon { Image(systemName: icon).font(.system(size: 10.5, weight: .semibold)) }
            Text(title)
        }
            .font(.system(size: style == .outlined ? 12.5 : 11.5, weight: style == .outlined ? .medium : .semibold))
            .foregroundStyle(primary ? Color(nsColor: .windowBackgroundColor) : Color.primary)
            .padding(.horizontal, style == .outlined ? 14 : (style == .pill ? 12 : 9))
            .frame(height: height)
            .background(shape.fill(primary ? Color.primary
                                   : (style == .compact ? UseMacTheme.codeBackground(colorScheme) : Color.clear)))
            .contentShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(primary ? 0 : (style == .compact ? 0.09 : 0.16)),
                                        lineWidth: 0.8))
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
