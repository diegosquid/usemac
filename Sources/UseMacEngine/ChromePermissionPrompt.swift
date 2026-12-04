import AppKit
import ApplicationServices
import Foundation
import UseMacProtocol

/// Chrome's permission prompt ("example.com wants to · Download multiple files" with Block / Allow) is a small
/// window of the browser, not part of the page: the extension and CDP can't see it. Through Accessibility it is a
/// window with no web area, a heading that names the site's origin, one line per request and its buttons.
public enum ChromePermissionPrompt {
    /// A small, plain copy of an accessibility subtree, so matching can be tested without a live browser.
    public struct Node: Equatable, Sendable {
        public var role: String
        /// The element's title, description or string value, first non-empty one.
        public var text: String?
        public var children: [Node]

        public init(role: String, text: String? = nil, children: [Node] = []) {
            self.role = role
            self.text = text
            self.children = children
        }
    }

    /// What pressing a button does to the site's permission.
    public enum ButtonKind: Equatable, Sendable {
        case grant
        case deny
        case close
    }

    /// The largest window that can be a prompt bubble (points). Browser windows are far bigger.
    static let maxPromptSize = CGSize(width: 800, height: 640)
    static let maxNodes = 60
    static let maxDepth = 8

    // MARK: - Matching (pure)

    /// The text Chrome shows for the tab's origin: the host, with the port when the URL names one. Nil for URLs
    /// without a host.
    public static func originLabel(for url: String?) -> String? {
        guard let text = url?.trimmingCharacters(in: .whitespacesAndNewlines),
              let components = URLComponents(string: text), let host = components.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let bareHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard let port = components.port else { return bareHost }
        return "\(bareHost):\(port)"
    }

    /// The prompt in `window` when it is one for `url`'s origin. A window with a web area (a browser window, an
    /// extension popup) never is.
    public static func prompt(in window: Node, forURL url: String?) -> BrowserPermissionPrompt? {
        guard let origin = originLabel(for: url) else { return nil }
        var texts: [(role: String, text: String)] = []
        var buttons: [String] = []
        var hasWebArea = false
        walk(window) { node in
            if node.role == "AXWebArea" { hasWebArea = true }
            guard let text = clean(node.text) else { return }
            switch node.role {
            case "AXButton": buttons.append(text)
            case "AXHeading", "AXStaticText": texts.append((node.role, text))
            default: break
            }
        }
        guard !hasWebArea, buttons.contains(where: { kind(ofButton: $0) != .close }) else { return nil }
        let names = { (text: String) in text.lowercased().contains(origin) }
        guard let heading = texts.first(where: { $0.role == "AXHeading" && names($0.text) })
            ?? texts.first(where: { names($0.text) }) else { return nil }
        var requests: [String] = []
        for entry in texts where entry.text != heading.text && !requests.contains(entry.text) {
            requests.append(entry.text)
        }
        return BrowserPermissionPrompt(heading: heading.text, requests: requests, buttons: buttons)
    }

    private static let grantWords = [
        "allow", "permitir", "autorizar", "erlauben", "zulassen", "autoriser", "consenti", "toestaan",
        "zezwól", "разрешить", "許可", "允许", "允許", "허용"
    ]
    private static let denyWords = [
        "block", "bloquear", "blockieren", "bloquer", "blocca", "blokkeren", "zablokuj", "блокировать",
        "ブロック", "阻止", "封鎖", "차단", "never allow", "nunca permitir", "não permitir", "no permitir",
        "don't allow", "do not allow", "deny", "negar"
    ]
    private static let closeWords = ["close", "fechar", "cerrar", "schließen", "fermer", "chiudi", "sluiten", "dismiss"]

    /// What a button does, from its label. Labels that start with a deny phrase ("Never allow") are denials even
    /// though they contain "allow".
    public static func kind(ofButton label: String) -> ButtonKind? {
        let text = label.lowercased()
        if closeWords.contains(text) { return .close }
        if denyWords.contains(where: { text == $0 || text.hasPrefix($0 + " ") }) { return .deny }
        if grantWords.contains(where: { text == $0 || text.hasPrefix($0 + " ") }) { return .grant }
        return nil
    }

    /// Why `resolve` found no single button.
    public struct ChoiceError: Error, Equatable, Sendable {
        public let message: String
    }

    /// The index of the button `respond` names: an exact label (any case), or `allow` / `block` / `dismiss` when
    /// exactly one button does that. Otherwise a message that lists the buttons.
    public static func resolve(_ respond: String, buttons: [String]) -> Result<Int, ChoiceError> {
        let wanted = respond.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = buttons.firstIndex(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) {
            return .success(exact)
        }
        let target: ButtonKind?
        switch wanted.lowercased() {
        case "allow", "grant", "accept": target = .grant
        case "block", "deny", "never": target = .deny
        case "dismiss", "close", "cancel": target = .close
        default: target = nil
        }
        let list = buttons.map { "\"\($0)\"" }.joined(separator: ", ")
        guard let target else {
            return .failure(ChoiceError(
                message: "The prompt has no button \"\(wanted)\". Pass allow, block, dismiss or one of its buttons: \(list)."
            ))
        }
        let matches = buttons.indices.filter { kind(ofButton: buttons[$0]) == target }
        if target == .grant {
            // "Allow" next to "Allow this time": the plain one is what the agent means.
            let plain = matches.filter { grantWords.contains(buttons[$0].lowercased()) }
            if plain.count == 1 { return .success(plain[0]) }
        }
        guard matches.count == 1 else {
            let why = matches.isEmpty ? "no button that does that" : "more than one button that could mean that"
            return .failure(ChoiceError(
                message: "The prompt has \(why) for \"\(wanted)\". Pass the exact label of one of its buttons: \(list)."
            ))
        }
        return .success(matches[0])
    }

    private static func walk(_ node: Node, _ visit: (Node) -> Void) {
        visit(node)
        for child in node.children { walk(child, visit) }
    }

    private static func clean(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(200))
    }

    // MARK: - Live (Accessibility)

    /// A prompt on screen, with the elements needed to press its buttons.
    struct Live {
        var prompt: BrowserPermissionPrompt
        var pid: pid_t
        var window: AXUIElement
        /// The button elements, in the order of `prompt.buttons`.
        var buttonElements: [AXUIElement]
    }

    /// The prompts Chromium browsers with these PIDs show for `url`'s origin.
    static func find(forURL url: String?, pids: [pid_t]) -> [Live] {
        guard originLabel(for: url) != nil else { return [] }
        var found: [Live] = []
        for pid in pids where pid > 0 {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.35)
            var windows = (copy(kAXWindowsAttribute, of: app) as? [AXUIElement]) ?? []
            if let focused = copyElement(kAXFocusedWindowAttribute, of: app), !windows.contains(where: { CFEqual($0, focused) }) {
                windows.append(focused)
            }
            for window in windows where isSmall(window) {
                var buttons: [AXUIElement] = []
                guard let node = snapshot(window, buttons: &buttons),
                      let prompt = prompt(in: node, forURL: url),
                      buttons.count == prompt.buttons.count else { continue }
                found.append(Live(prompt: prompt, pid: pid, window: window, buttonElements: buttons))
            }
        }
        return found
    }

    /// Chrome drops a press on a prompt that has been on screen for less than about the double-click interval
    /// (its protection against tricking the user into a click), even one that comes through Accessibility.
    static let minimumVisibleBeforePress: TimeInterval = 1.0

    /// Presses the button once the prompt has been visible since `visibleSince` for `minimumVisibleBeforePress`,
    /// and waits for the prompt to close. A press Chrome ignored is tried once more. Returns (pressed, closed).
    static func press(_ live: Live, buttonIndex: Int, url: String?, visibleSince: Date) async -> (Bool, Bool) {
        let ready = visibleSince.addingTimeInterval(minimumVisibleBeforePress)
        if ready > Date() {
            try? await Task.sleep(nanoseconds: UInt64(ready.timeIntervalSinceNow * 1_000_000_000))
        }
        var target = live
        var pressed = false
        for attempt in 0..<2 {
            guard target.buttonElements.indices.contains(buttonIndex) else { break }
            let element = target.buttonElements[buttonIndex]
            AXUIElementSetMessagingTimeout(element, 0.5)
            guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else { break }
            pressed = true
            let deadline = Date().addingTimeInterval(attempt == 0 ? 1.2 : 2)
            repeat {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let still = find(forURL: url, pids: [live.pid]).first(where: { $0.prompt == live.prompt }) else {
                    return (true, true)
                }
                target = still
            } while Date() < deadline
        }
        return (pressed, false)
    }

    /// Running Chromium browsers, the one with `bundleId` only when it runs.
    static func browserPids(preferredBundleId bundleId: String?) -> [pid_t] {
        let browsers = NSWorkspace.shared.runningApplications.filter {
            NativeBrowserSiteRules.isChromiumApp(bundleId: $0.bundleIdentifier, name: $0.localizedName)
        }
        if let bundleId, case let preferred = browsers.filter({ $0.bundleIdentifier?.caseInsensitiveCompare(bundleId) == .orderedSame }),
           !preferred.isEmpty {
            return preferred.map(\.processIdentifier)
        }
        return browsers.map(\.processIdentifier)
    }

    private static func isSmall(_ window: AXUIElement) -> Bool {
        guard let value = copy(kAXSizeAttribute, of: window), CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        var size = CGSize.zero
        // swiftlint:disable:next force_cast
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return false }
        return size.width > 0 && size.height > 0 && size.width <= maxPromptSize.width && size.height <= maxPromptSize.height
    }

    /// A bounded copy of the window's tree; `buttons` collects the AXButton elements in traversal order.
    private static func snapshot(_ window: AXUIElement, buttons: inout [AXUIElement]) -> Node? {
        var count = 0
        func visit(_ element: AXUIElement, depth: Int, buttons: inout [AXUIElement]) -> Node? {
            guard count < maxNodes else { return nil }
            count += 1
            AXUIElementSetMessagingTimeout(element, 0.35)
            let role = copy(kAXRoleAttribute, of: element) as? String ?? ""
            let text = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
                .lazy.compactMap { copy($0, of: element) as? String }
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            var node = Node(role: role, text: text)
            if role == "AXButton", clean(text) != nil { buttons.append(element) }
            // A web area means a page or popup, never a prompt: stop there.
            guard role != "AXWebArea", depth < maxDepth,
                  let children = copy(kAXChildrenAttribute, of: element) as? [AXUIElement] else { return node }
            for child in children {
                guard let childNode = visit(child, depth: depth + 1, buttons: &buttons) else { break }
                node.children.append(childNode)
            }
            return node
        }
        return visit(window, depth: 0, buttons: &buttons)
    }

    private static func copy(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private static func copyElement(_ attribute: String, of element: AXUIElement) -> AXUIElement? {
        guard let value = copy(attribute, of: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement) // swiftlint:disable:this force_cast
    }
}
