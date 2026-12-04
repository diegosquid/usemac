import Foundation

/// `browser_permission`: find the permission prompt Chrome shows for a tab ("example.com wants to · Download multiple
/// files", camera, location, notifications…) and, with `respond`, press one of its buttons. The prompt is Chrome's
/// own window, outside the page, so DOM steps and the extension can't reach it; UseMac reads and presses it through
/// Accessibility.
public struct BrowserPermissionParams: Codable, Equatable, Sendable {
    public var profile: String?
    public var tabId: Int?
    /// `allow`, `block`, `dismiss` (the prompt's close button), or the exact label of one of its `buttons`. Omit to
    /// only report the prompt.
    public var respond: String?
    /// Chrome shows a prompt only while its tab is the active tab of its window. When the tab is in the background,
    /// UseMac makes it active to reveal the prompt and switches back afterwards. Default true; false only looks.
    public var activate: Bool?
    /// Set by the daemon once it has found the prompt and the button, for the approval prompt. Never on the wire.
    public var pendingPress: PendingPress?

    public struct PendingPress: Equatable, Sendable {
        /// What the user is asked about, e.g. "Click “Allow” on Chrome's prompt: flow.google.com wants to Download
        /// multiple files".
        public var line: String
        /// The site's origin as Chrome shows it.
        public var origin: String
        /// True unless the button blocks or closes the prompt.
        public var grants: Bool

        public init(line: String, origin: String, grants: Bool) {
            self.line = line
            self.origin = origin
            self.grants = grants
        }
    }

    private enum CodingKeys: String, CodingKey {
        case profile, tabId, respond, activate
    }

    public init(profile: String? = nil, tabId: Int? = nil, respond: String? = nil, activate: Bool? = nil) {
        self.profile = profile
        self.tabId = tabId
        self.respond = respond
        self.activate = activate
    }

    /// The trimmed `respond`, or nil when it is absent or blank.
    public var normalizedRespond: String? {
        guard let text = respond?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// A permission prompt as Chrome shows it.
public struct BrowserPermissionPrompt: Codable, Equatable, Sendable {
    /// The prompt's heading, e.g. "flow.google.com wants to".
    public var heading: String
    /// What the site asks for, one line each, e.g. ["Download multiple files"].
    public var requests: [String]
    /// The prompt's button labels in Chrome's order, e.g. ["Close", "Block", "Allow"].
    public var buttons: [String]

    public init(heading: String, requests: [String], buttons: [String]) {
        self.heading = heading
        self.requests = requests
        self.buttons = buttons
    }
}

public struct BrowserPermissionResult: Codable, Equatable, Sendable {
    public var tabId: Int
    public var url: String?
    /// The prompt UseMac found, or nil when the tab has none showing.
    public var prompt: BrowserPermissionPrompt?
    /// The button UseMac pressed, when `respond` was given.
    public var pressed: String?
    /// True when the prompt was gone after the press.
    public var closed: Bool?
    /// True when UseMac made the tab active to reveal the prompt.
    public var activatedTab: Bool?
    /// The tab UseMac made active again afterwards (the one the user had in front).
    public var restoredTabId: Int?

    public init(
        tabId: Int,
        url: String? = nil,
        prompt: BrowserPermissionPrompt? = nil,
        pressed: String? = nil,
        closed: Bool? = nil,
        activatedTab: Bool? = nil,
        restoredTabId: Int? = nil
    ) {
        self.tabId = tabId
        self.url = url
        self.prompt = prompt
        self.pressed = pressed
        self.closed = closed
        self.activatedTab = activatedTab
        self.restoredTabId = restoredTabId
    }
}
