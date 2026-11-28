import AppKit
import SwiftUI
import UseMacEngine
import UseMacProtocol

/// One connected Chrome profile in Settings > Chrome Extension: tabs, the extension version and where Chrome loads
/// it from, a note when it is outdated or loaded from another folder, and a Reload button.
struct ChromeExtensionProfileRow: View {
    @ObservedObject var appState: AppState
    let profile: BrowserProfileStatus
    @State private var isReloading = false

    private var outdated: Bool { profile.extensionOutdated == true }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text(profile.profileName)
                    .font(.system(size: 13.5, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if let note = profile.extensionNote {
                    Text(note)
                        .font(.system(size: 11.5))
                        .foregroundStyle(outdated ? UseMacTheme.statusAmber : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 16)

            HStack(spacing: 10) {
                if profile.extensionReloadable == true {
                    Button(isReloading ? "Reloading…" : "Reload") {
                        reload()
                    }
                    .buttonStyle(SubtleOutlineButtonStyle())
                    .disabled(isReloading)
                    .help("Reload the extension so Chrome runs the code now in its folder")
                } else if outdated || profile.extensionSource == "other_folder" {
                    Button("Open \(profile.browserLabel)") {
                        appState.openExtensionsPage(for: profile)
                    }
                    .buttonStyle(SubtleOutlineButtonStyle())
                    .help("This extension predates remote reload: click its reload button in \(extensionsPage) once")
                }

                StatusDot(
                    color: outdated ? UseMacTheme.statusAmber : UseMacTheme.statusGreen,
                    label: outdated ? String(localized: "Outdated") : String(localized: "Connected")
                )
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var extensionsPage: String {
        (NativeBrowserSiteRules.browser(bundleId: profile.browserBundleId) ?? NativeBrowserSiteRules.googleChrome).extensionsPage
    }

    private var subtitle: String {
        var parts = [
            profile.browserName ?? NativeBrowserSiteRules.googleChrome.appName,
            profile.tabCount == 1
                ? String(localized: "1 open tab")
                : String(localized: "\(profile.tabCount) open tabs"),
            String(localized: "extension \(profile.extensionVersion)")
        ]
        switch profile.extensionSource {
        case "app": parts.append(String(localized: "from UseMac"))
        case "web_store": parts.append(String(localized: "from the Chrome Web Store"))
        case "other_folder": parts.append(String(localized: "from another folder"))
        default: break
        }
        return parts.joined(separator: " · ")
    }

    private func reload() {
        isReloading = true
        Task { @MainActor in
            await appState.reloadChromeExtension(profile)
            isReloading = false
        }
    }
}

extension BrowserProfileStatus {
    /// The profile's browser in short UI text: "Chrome" for Google Chrome (and when unknown), else its app name.
    var browserLabel: String {
        guard let name = browserName,
              browserBundleId?.caseInsensitiveCompare(TargetRules.chromeBundleId) != .orderedSame else { return "Chrome" }
        return name
    }
}

extension AppState {
    /// Settings > Chrome Extension > Reload. Asks first when agents still have Chrome commands running in that
    /// profile, because reloading stops them. The row updates when the extension reconnects.
    func reloadChromeExtension(_ profile: BrowserProfileStatus) async {
        var outcome = await engine.chromeBridge.reloadExtension(sessionId: profile.id)
        if outcome.error?.code == "BROWSER_BUSY" {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Agents are using Chrome")
            alert.informativeText = String(localized: "Reloading the extension in “\(profile.profileName)” stops their browser work.")
            alert.addButton(withTitle: String(localized: "Reload Anyway"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            outcome = await engine.chromeBridge.reloadExtension(sessionId: profile.id, force: true)
        }
        if let error = outcome.error {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Couldn't reload the extension")
            alert.informativeText = error.message
            alert.runModal()
        }
    }
}
