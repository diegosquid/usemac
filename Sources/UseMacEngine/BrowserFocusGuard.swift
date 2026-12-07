import AppKit
import ApplicationServices
import Foundation

/// Chrome came to the front during background browser work and UseMac put the user's app back.
public struct BrowserFocusRestoration: Equatable, Sendable {
    public let browserName: String
    public let restoredAppName: String
    /// False when macOS kept the browser in front despite both ways of handing focus back.
    public let succeeded: Bool
    public let taskId: String?
    public let agent: String?
}

/// The bookkeeping behind `BrowserFocusGuard`, without AppKit, so the rules can be tested.
///
/// A session is one background browser request. It remembers the app the user was in when it started. A browser
/// that comes to the front while a session runs, or within `graceSeconds` after it ended, goes back behind that app
/// unless the user brought it forward (`userCaused`), in which case every open session stops guarding.
struct BrowserFocusLedger {
    struct Session {
        let previousPid: Int32
        let previousName: String
        let armedAt: TimeInterval
        let taskId: String?
        let agent: String?
        var endedAt: TimeInterval?
        var restores: [BrowserFocusRestoration] = []
        var userTookOver = false
    }

    enum Decision: Equatable {
        case ignore
        case userTookOver
        case restore(session: UUID, pid: Int32, name: String)
    }

    /// Long enough for work a click sets off after it returns (an extension that answers a page message).
    static let graceSeconds: TimeInterval = 3
    /// A browser that keeps taking focus back is left alone after this many restores in one session.
    static let maxRestoresPerSession = 3

    private(set) var sessions: [UUID: Session] = [:]
    private(set) var suspendCount = 0

    mutating func arm(_ id: UUID, previousPid: Int32, previousName: String, now: TimeInterval,
                      taskId: String? = nil, agent: String? = nil) {
        prune(now: now)
        sessions[id] = Session(previousPid: previousPid, previousName: previousName, armedAt: now, taskId: taskId, agent: agent)
    }

    /// Ends a session. It keeps guarding for the grace period. Returns the restores it has made so far.
    mutating func end(_ id: UUID, now: TimeInterval) -> [BrowserFocusRestoration] {
        guard var session = sessions[id] else { return [] }
        session.endedAt = now
        sessions[id] = session
        return session.restores
    }

    mutating func suspend() { suspendCount += 1 }
    mutating func resume() { suspendCount = max(0, suspendCount - 1) }

    mutating func prune(now: TimeInterval) {
        sessions = sessions.filter { _, session in
            guard let endedAt = session.endedAt else { return true }
            return now - endedAt <= Self.graceSeconds
        }
    }

    var isGuarding: Bool { !sessions.isEmpty }

    mutating func decide(activatedPid: Int32, activatedIsBrowser: Bool, userCaused: Bool, now: TimeInterval) -> Decision {
        prune(now: now)
        guard activatedIsBrowser, suspendCount == 0 else { return .ignore }
        let candidates = sessions.filter { _, session in
            !session.userTookOver && session.previousPid != activatedPid
                && session.restores.count < Self.maxRestoresPerSession
        }
        guard !candidates.isEmpty else { return .ignore }
        if userCaused {
            for id in candidates.keys { sessions[id]?.userTookOver = true }
            return .userTookOver
        }
        // The newest request knows best which app the user is in now.
        let (id, session) = candidates.max { $0.value.armedAt < $1.value.armedAt }!
        return .restore(session: id, pid: session.previousPid, name: session.previousName)
    }

    mutating func record(_ restoration: BrowserFocusRestoration, in id: UUID) {
        sessions[id]?.restores.append(restoration)
    }

    func session(_ id: UUID) -> Session? { sessions[id] }
}

/// What the user did just before an app activated, read from the system's input state.
struct UserActivationInput: Equatable {
    /// Seconds since the last mouse button went down anywhere (a Dock icon, a window, a notification).
    var secondsSinceMouseDown: Double
    /// Seconds since ⌘, ⌃ or ⌥ last went down (⌘-Tab, a launcher hotkey, a shortcut).
    var secondsSinceShortcutModifier: Double

    static let mouseWindowSeconds: Double = 0.8
    static let shortcutWindowSeconds: Double = 2.0

    /// Whether the user, not a page, most likely brought the browser forward. Plain typing does not count: Chrome
    /// taking focus while the user types in another app is exactly what the guard undoes.
    var userCaused: Bool {
        secondsSinceMouseDown < Self.mouseWindowSeconds || secondsSinceShortcutModifier < Self.shortcutWindowSeconds
    }
}

/// Background browser work must not change which app the user is in. A page or another Chrome extension can still
/// bring the browser to the front while UseMac drives a tab from behind (`chrome.windows.update({ focused: true })`
/// when a share button hands off to WhatsApp Web, for one). Neither Chrome nor macOS lets UseMac refuse that, so the
/// guard undoes it: while a background browser request runs, and briefly after, a Chromium browser that comes to the
/// front without the user asking goes back behind the app the user was in, and the extension puts back the tab it
/// switched (`ChromeExtensionBridge.restoreTabsAfterFocusGuard`).
final class BrowserFocusGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var ledger = BrowserFocusLedger()
    private var observersInstalled = false
    private var activationObserver: NSObjectProtocol?
    private var modifierMonitor: Any?
    private var lastShortcutModifierAt: TimeInterval = -.infinity

    /// Called on the main thread after each restore, including ones after the request already answered.
    var onRestore: (@Sendable (BrowserFocusRestoration) -> Void)?

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Starts guarding one request. Nil when there is nothing to protect: the user is in the browser already.
    func begin(taskId: String? = nil, agent: String? = nil) -> UUID? {
        guard let front = NSWorkspace.shared.frontmostApplication, !front.isTerminated,
              !Self.isBrowser(front) else { return nil }
        installObserversIfNeeded()
        let id = UUID()
        lock.withLock {
            ledger.arm(id, previousPid: front.processIdentifier, previousName: front.localizedName ?? "the previous app",
                       now: Self.now(), taskId: taskId, agent: agent)
        }
        return id
    }

    /// Ends a request's guard (it keeps watching for the grace period) and returns the restores made during it.
    func end(_ id: UUID?) -> [BrowserFocusRestoration] {
        guard let id else { return [] }
        return lock.withLock { ledger.end(id, now: Self.now()) }
    }

    /// Native work that may bring an app forward on purpose (`act` with foreground, a human handoff) turns the guard
    /// off while it runs. Calls nest; each `suspend` needs its `resume`.
    func suspend() { lock.withLock { ledger.suspend() } }
    func resume() { lock.withLock { ledger.resume() } }

    static func isBrowser(_ app: NSRunningApplication) -> Bool {
        NativeBrowserSiteRules.isChromiumApp(bundleId: app.bundleIdentifier, name: app.localizedName)
    }

    private func installObserversIfNeeded() {
        let install = lock.withLock { () -> Bool in
            guard !observersInstalled else { return false }
            observersInstalled = true
            return true
        }
        guard install else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.applicationActivated(app)
            }
            // Global monitors see other apps' events only, which is what ⌘-Tab to the browser is.
            self.modifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                let flags = event.modifierFlags.intersection([.command, .control, .option])
                guard !flags.isEmpty else { return }
                self?.lock.withLock { self?.lastShortcutModifierAt = Self.now() }
            }
        }
    }

    private func currentInput() -> UserActivationInput {
        let mouse = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
            .min() ?? .infinity
        let modifier: Double
        if AXIsProcessTrusted() {
            modifier = Self.now() - lock.withLock { lastShortcutModifierAt }
        } else {
            // Without Accessibility the monitor sees nothing: any modifier change counts, which errs toward leaving
            // focus where it is.
            modifier = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .flagsChanged)
        }
        return UserActivationInput(secondsSinceMouseDown: mouse, secondsSinceShortcutModifier: modifier)
    }

    private func applicationActivated(_ app: NSRunningApplication) {
        let isBrowser = Self.isBrowser(app)
        guard isBrowser, lock.withLock({ ledger.isGuarding }) else { return }
        let input = currentInput()
        let decision = lock.withLock {
            ledger.decide(activatedPid: app.processIdentifier, activatedIsBrowser: isBrowser,
                          userCaused: input.userCaused, now: Self.now())
        }
        guard case .restore(let sessionId, let pid, let name) = decision,
              let previous = NSRunningApplication(processIdentifier: pid), !previous.isTerminated else { return }
        let browserName = app.localizedName ?? "The browser"
        let session = lock.withLock { ledger.session(sessionId) }
        // Recorded now, so the request that is still running reports it and a browser that fights back runs out
        // of restores.
        lock.withLock {
            ledger.record(BrowserFocusRestoration(browserName: browserName, restoredAppName: name, succeeded: true,
                                                  taskId: session?.taskId, agent: session?.agent), in: sessionId)
        }
        _ = previous.activate(options: [])
        // activate() can be refused when UseMac is not the active app. Setting AXFrontmost through Accessibility is not.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                let succeeded = NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier
                self?.onRestore?(BrowserFocusRestoration(
                    browserName: browserName, restoredAppName: name, succeeded: succeeded,
                    taskId: session?.taskId, agent: session?.agent
                ))
            }
        }
    }
}
