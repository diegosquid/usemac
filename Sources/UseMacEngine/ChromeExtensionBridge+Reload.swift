import Foundation
import UseMacProtocol
import Network

extension ChromeExtensionBridge {
    func invalidWirePayload(steps: [ActionStep], emulation: BrowserEmulationParams?, profile: String?) -> BridgeResponse? {
        if steps.contains(where: { $0.action == .waitForHuman }) {
            return BridgeResponse(ok: false, error: .init(code: "DAEMON_REQUIRED", message: "The daemon must run human handoff steps."))
        }
        guard let emulation else { return nil }
        if let invalid = emulation.validationError() {
            return BridgeResponse(ok: false, error: .init(code: "INVALID_ARGUMENT", message: invalid))
        }
        return capabilityRefusal("emulation", profileQuery: profile)
    }

    // MARK: - Extension Reload

    public struct ReloadOutcome: Sendable {
        public let ok: Bool
        /// Each reloaded profile as it reconnected (its new extension version).
        public let profiles: [BrowserProfileStatus]
        public let error: RPCErrorPayload?
    }

    /// Makes the extension answer, then call `chrome.runtime.reload()`, so Chrome runs the code now in its folder.
    /// Waits until it has reconnected and paired again. `sessionId` (a `BrowserProfileStatus.id`) or `profile` picks
    /// one profile; with neither, every connected profile reloads. Nothing reloads when a target cannot do it, or,
    /// without `force`, while agents still have Chrome commands running in it.
    public func reloadExtension(
        profile: String? = nil,
        sessionId: String? = nil,
        force: Bool = false,
        reconnectTimeoutSeconds: Double = 15
    ) async -> ReloadOutcome {
        let (plans, waitingForKey) = reloadPlans(profile: profile, sessionId: sessionId)

        func failure(_ code: String, _ message: String) -> ReloadOutcome {
            ReloadOutcome(ok: false, profiles: [], error: RPCErrorPayload(code: code, message: message))
        }

        guard !plans.isEmpty else {
            if waitingForKey && profile == nil && sessionId == nil {
                return failure("EXTENSION_NOT_PAIRED", Self.notPairedMessage)
            }
            return failure("EXTENSION_NOT_CONNECTED", profile.map { "No Chrome extension profile matched '\($0)'" }
                ?? "No Chrome extension is connected.")
        }
        if let old = plans.first(where: { !$0.reloadable }) {
            return failure("EXTENSION_RELOAD_UNSUPPORTED", Self.reloadUnsupportedMessage(profile: old.name, version: old.version))
        }
        if !force, let busy = plans.first(where: { $0.running > 0 }) {
            return failure(
                "BROWSER_BUSY",
                "Agents have \(busy.running) Chrome command(s) running in profile '\(busy.name)'. Reloading the extension would stop them. Wait until they finish, or pass force."
            )
        }

        var reloaded: [BrowserProfileStatus] = []
        for plan in plans {
            let startedAt = Date()
            let resp = await sendCommand(profileQuery: nil, timeoutSeconds: 5, targetSessionId: plan.id) { requestId in
                ReloadExtensionWireCommand(id: requestId)
            }
            // The socket can close before the answer arrives: the extension is already reloading.
            if !resp.ok && resp.error?.code != "EXTENSION_NOT_CONNECTED" {
                if resp.error?.code == "UNKNOWN_COMMAND" {
                    return failure("EXTENSION_RELOAD_UNSUPPORTED", Self.reloadUnsupportedMessage(profile: plan.name, version: plan.version))
                }
                return ReloadOutcome(ok: false, profiles: reloaded, error: RPCErrorPayload(
                    code: resp.error?.code ?? "EXTENSION_ERROR",
                    message: "Profile '\(plan.name)': \(resp.error?.message ?? "the extension did not reload")"
                ))
            }
            guard let status = await waitForReloadedSession(
                profileName: plan.name,
                acceptedAfter: startedAt,
                timeoutSeconds: reconnectTimeoutSeconds
            ) else {
                return ReloadOutcome(ok: false, profiles: reloaded, error: RPCErrorPayload(
                    code: "EXTENSION_RELOAD_TIMEOUT",
                    message: "Chrome reloaded the extension in profile '\(plan.name)', but it did not reconnect within \(Int(reconnectTimeoutSeconds)) s. Open chrome://extensions in that profile and check UseMac Browser Bridge for errors."
                ))
            }
            reloaded.append(status)
        }
        return ReloadOutcome(ok: true, profiles: reloaded, error: nil)
    }

    private struct ReloadPlan {
        let id: String
        let name: String
        let version: String
        let reloadable: Bool
        /// Commands still waiting for this session's answer.
        let running: Int
    }

    private func reloadPlans(profile: String?, sessionId: String?) -> (plans: [ReloadPlan], waitingForKey: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let targets: [ExtensionSession]
        if let sessionId {
            targets = sessions[sessionId].map { $0.isReady ? [$0] : [] } ?? []
        } else if let profile, !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            targets = resolveSessionLocked(profileQuery: profile).map { [$0] } ?? []
        } else {
            targets = readySessionsLocked()
        }
        let plans = targets.map { session in
            ReloadPlan(
                id: session.id,
                name: session.profileName,
                version: session.extensionVersion,
                reloadable: session.health?.reloadable ?? false,
                running: pendingRequests.values.filter { $0.sessionId == session.id }.count
            )
        }
        return (plans, sessions.values.contains { $0.isPairingRequired })
    }

    private static func reloadUnsupportedMessage(profile: String, version: String) -> String {
        "The UseMac extension in Chrome profile '\(profile)' (v\(version)) predates remote reload. Open chrome://extensions in that profile and click the reload button on UseMac Browser Bridge once. After that, UseMac can reload it for you."
    }

    private func waitForReloadedSession(profileName: String, acceptedAfter startedAt: Date, timeoutSeconds: Double) async -> BrowserProfileStatus? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let name = profileName.lowercased()
        while true {
            if let match = readySessionStatus(profileName: name, acceptedAfter: startedAt) { return match }
            if Date() >= deadline { return nil }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func readySessionStatus(profileName lowercasedName: String, acceptedAfter startedAt: Date) -> BrowserProfileStatus? {
        lock.lock()
        defer { lock.unlock() }
        return readySessionsLocked().first { $0.acceptedAt >= startedAt && $0.profileName.lowercased() == lowercasedName }?.status
    }
}
