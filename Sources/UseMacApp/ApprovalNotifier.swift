import AppKit
import Combine
import SwiftUI
import UserNotifications
import UseMacEngine

/// Posts a macOS notification while an Ask prompt waits, so someone working in another app or Space sees it, and
/// replaces it with an "expired" notice when nobody answered in time.
///
/// It is a reminder only. It never answers anything: the notifications carry no action buttons, and clicking one
/// only brings the prompt forward (or, after it expired, opens History). Approvals still take a physical click on
/// the prompt. What to post and when is decided by `ApprovalNotificationPlanner`; the text, which leaves out the
/// prompt's step lines, by `ApprovalNotificationText`.
@MainActor
final class ApprovalNotifier: ObservableObject {
    static let shared = ApprovalNotifier()

    enum Authorization: Equatable {
        case unknown
        case notDetermined
        case allowed
        case denied
        /// No app bundle (`swift run`): the notification center can't be used.
        case unavailable
    }

    /// The user's setting (Settings → General → Safety). Plain UserDefaults, not sealed: it is not a safety limit.
    @Published private(set) var isEnabled: Bool
    @Published private(set) var authorization: Authorization

    /// Brings the prompt forward (the prompt window sets it).
    var onShowPrompt: (() -> Void)?
    /// Opens Settings at History (the app delegate sets it).
    var onOpenHistory: (() -> Void)?

    private let canUseNotificationCenter: Bool
    private var planner = ApprovalNotificationPlanner()
    private var delegate: ApprovalNotificationDelegate?

    private init() {
        let canUse = ApprovalNotificationText.canUseNotificationCenter(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            bundleURL: Bundle.main.bundleURL
        )
        self.canUseNotificationCenter = canUse
        self.isEnabled = ApprovalNotificationText.isEnabled(
            storedValue: UserDefaults.standard.object(forKey: ApprovalNotificationText.enabledDefaultsKey)
        )
        self.authorization = canUse ? .unknown : .unavailable
    }

    // MARK: - Called by the prompt window

    /// The prompt on screen changed or was refreshed (nil: none).
    func promptChanged(to prompt: ApprovalPrompt?) {
        let actions = planner.promptChanged(
            to: prompt,
            now: Date(),
            enabled: isEnabled,
            canPost: canUseNotificationCenter
        )
        perform(actions)
    }

    /// The broker accepted a physical click's answer for this prompt.
    func promptAnswered(promptId: String) {
        planner.markAnswered(promptId: promptId)
    }

    // MARK: - Settings

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ApprovalNotificationText.enabledDefaultsKey)
        guard let center = notificationCenter() else { return }
        if enabled {
            // The first time it is needed: asks only while macOS hasn't recorded an answer yet. The handlers here are
            // @Sendable because the center calls them on a background queue (a @MainActor closure would trap there).
            center.requestAuthorization(options: [.alert, .sound]) { @Sendable [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refreshAuthorization()
                }
            }
        } else if let shownId = planner.shown?.id {
            perform([.remove(identifier: ApprovalNotificationText.requestIdentifier(promptId: shownId))])
        }
    }

    func refreshAuthorization() {
        guard let center = notificationCenter() else {
            authorization = .unavailable
            return
        }
        center.getNotificationSettings { @Sendable [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor [weak self] in
                self?.authorization = ApprovalNotifier.authorization(for: status)
            }
        }
    }

    /// System Settings → Notifications, at UseMac when macOS supports that.
    func openNotificationSettings() {
        var address = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            address += "?id=" + bundleId
        }
        if let url = URL(string: address) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Private

    private static func authorization(for status: UNAuthorizationStatus) -> Authorization {
        if status == .denied { return .denied }
        if status == .notDetermined { return .notDetermined }
        return .allowed
    }

    /// The notification center, only inside an app bundle: `UNUserNotificationCenter.current()` raises an
    /// exception in a process without one. Every use goes through here.
    private func notificationCenter() -> UNUserNotificationCenter? {
        guard canUseNotificationCenter else { return nil }
        let center = UNUserNotificationCenter.current()
        if delegate == nil {
            let delegate = ApprovalNotificationDelegate()
            delegate.onOpen = { [weak self] kind, promptId in
                Task { @MainActor [weak self] in
                    self?.handleOpen(kind: kind, promptId: promptId)
                }
            }
            // The center holds its delegate weakly.
            self.delegate = delegate
            center.delegate = delegate
        }
        return center
    }

    private func perform(_ actions: [ApprovalNotificationPlanner.Action]) {
        guard !actions.isEmpty, let center = notificationCenter() else { return }
        for action in actions {
            switch action {
            case .remove(let identifier):
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
            case .post(let identifier, let content):
                post(content, identifier: identifier, center: center)
            }
        }
    }

    /// Asks for permission the first time (macOS shows its own alert once), then posts if the notice still applies.
    private func post(_ content: ApprovalNotificationContent, identifier: String, center: UNUserNotificationCenter) {
        center.requestAuthorization(options: [.alert, .sound]) { @Sendable [weak self] granted, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshAuthorization()
                guard granted, self.isEnabled, self.planner.stillApplies(content) else { return }
                self.deliver(content, identifier: identifier)
            }
        }
    }

    private func deliver(_ content: ApprovalNotificationContent, identifier: String) {
        guard let center = notificationCenter() else { return }
        let note = UNMutableNotificationContent()
        note.title = content.title
        note.body = content.body
        note.threadIdentifier = "usemac.approval"
        note.userInfo = [
            ApprovalNotificationKeys.kind: content.kind.rawValue,
            ApprovalNotificationKeys.promptId: content.promptId
        ]
        if content.kind == .waiting {
            note.sound = .default
        }
        // No category and no actions: the notification can't answer the prompt.
        let request = UNNotificationRequest(identifier: identifier, content: note, trigger: nil)
        center.add(request, withCompletionHandler: nil)
    }

    private func handleOpen(kind: String, promptId: String) {
        guard let kind = ApprovalNotificationContent.Kind(rawValue: kind) else { return }
        switch kind {
        case .waiting:
            // Only brings the prompt forward; after it left the screen there is nothing to show.
            if planner.shown?.id == promptId {
                onShowPrompt?()
            }
        case .expired:
            onOpenHistory?()
        }
    }
}

/// What a notification carries to find its prompt again: no step, path or text.
private enum ApprovalNotificationKeys {
    static let kind = "usemac.approvalNotification.kind"
    static let promptId = "usemac.approvalNotification.promptId"
}

/// Receives clicks on UseMac's notifications (on any thread) and shows them while UseMac is frontmost too.
private final class ApprovalNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// Set once, before the delegate is installed.
    var onOpen: (@Sendable (String, String) -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // A click on the notification itself; there are no other actions.
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            let info = response.notification.request.content.userInfo
            if let kind = info[ApprovalNotificationKeys.kind] as? String,
               let promptId = info[ApprovalNotificationKeys.promptId] as? String {
                onOpen?(kind, promptId)
            }
        }
        completionHandler()
    }
}

/// Settings → General → Safety: the notification toggle, and a way to System Settings when macOS blocks them.
struct ApprovalNotificationSettingsRow: View {
    @ObservedObject var notifier: ApprovalNotifier

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text("Notify me when an agent asks for approval")
                        .font(.system(size: 13.5, weight: .medium))
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 16)

                CodexToggle(
                    isOn: Binding(
                        get: { notifier.isEnabled },
                        set: { notifier.setEnabled($0) }
                    ),
                    accessibilityLabel: String(localized: "Notify me when an agent asks for approval")
                )
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            if notifier.isEnabled && notifier.authorization == .denied {
                HStack(spacing: 12) {
                    Text("Notifications for UseMac are turned off in System Settings.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(UseMacTheme.statusAmber)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 8)

                    Button("Open Notifications") {
                        notifier.openNotificationSettings()
                    }
                    .buttonStyle(SubtleOutlineButtonStyle())
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
            }
        }
        .onAppear { notifier.refreshAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            notifier.refreshAuthorization()
        }
    }

    private var subtitle: String {
        if notifier.authorization == .unavailable {
            return String(localized: "Available when UseMac runs as an app.")
        }
        return String(localized: "A macOS notification while an Ask prompt waits, and when one expires. It can't answer the prompt.")
    }
}
