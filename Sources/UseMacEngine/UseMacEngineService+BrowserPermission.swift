import Foundation
import UseMacProtocol

/// `browser_permission`: reads Chrome's permission prompt for a tab and presses one of its buttons.
extension UseMacEngineService {
    /// How long a tab UseMac made active gets to show its prompt.
    static let permissionPromptRevealSeconds: TimeInterval = 1.5

    func handleBrowserPermission(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        var params = request.browserPermission ?? BrowserPermissionParams()
        let respond = params.normalizedRespond
        let profileLabel = params.profile ?? "Browser"
        if let reason = killSwitch.isBlocked(forSensitiveAction: false, isMutatingAction: respond != nil) {
            return blockedPolicyResponse(request: request, startNs: startNs, targetApp: "Chrome (\(profileLabel))",
                                         activityTitle: "Permission prompt blocked", reason: reason)
        }
        guard let session = chromeBridge.handoffSession(profileQuery: params.profile) else {
            return permissionFailure(request, startNs: startNs, code: "EXTENSION_NOT_CONNECTED",
                                     message: "No paired Chrome profile matched. Check browser_status.")
        }
        let target = "Chrome (\(session.profile))"
        let listing = await chromeBridge.unfilteredTabs(profile: session.profile, timeoutSeconds: 2, sessionId: session.id)
        guard listing.ok, let tabs = listing.tabs else {
            return permissionFailure(request, startNs: startNs, code: listing.error?.code ?? "EXTENSION_ERROR",
                                     message: listing.error?.message ?? "Chrome did not list its tabs.", target: target)
        }
        guard let tab = ChromeExtensionBridge.commandTargetTab(requested: params.tabId, lastTabId: listing.tabId, in: tabs) else {
            return params.tabId == nil
                ? permissionFailure(request, startNs: startNs, code: "NO_USEMAC_TAB",
                                    message: "No tab to check. Pass tabId (browser_tabs lists them).", target: target)
                : permissionFailure(request, startNs: startNs, code: "INVALID_ARGUMENT",
                                    message: "Chrome has no tab \(params.tabId ?? 0).", target: target)
        }
        let rules = TargetRulesStore.shared.rules
        if rules.blocksBrowser || rules.blocksURL(tab.url) {
            return permissionFailure(request, startNs: startNs, code: TargetRules.errorCode,
                                     message: TargetRules.blockedSiteMessage(host: nil), target: target)
        }

        let pids = ChromePermissionPrompt.browserPids(preferredBundleId: chromeBridge.browserBundleId(forProfileQuery: session.profile))
        var live = ChromePermissionPrompt.find(forURL: tab.url, pids: pids).first
        // When UseMac first saw the prompt: Chrome ignores a press on a prompt that only just appeared.
        var visibleSince = Date()
        var activated = false
        // The tab the user had in front in that window, to switch back to.
        let previous = tab.active ? nil : tabs.first { $0.windowId == tab.windowId && $0.active && $0.tabId != tab.tabId }
        if live == nil, !tab.active, params.activate != false {
            let open = await chromeBridge.open(
                BrowserOpenParams(url: "", profile: session.profile, tabId: tab.tabId, stream: false, activate: true),
                workTab: nil, targetSessionId: session.id
            )
            if open.ok {
                activated = true
                let deadline = Date().addingTimeInterval(Self.permissionPromptRevealSeconds)
                repeat {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    live = ChromePermissionPrompt.find(forURL: tab.url, pids: pids).first
                } while live == nil && Date() < deadline
                visibleSince = Date()
            }
        }

        var result = BrowserPermissionResult(tabId: tab.tabId, url: AuditRedactor.redactURL(tab.url), prompt: live?.prompt,
                                             activatedTab: activated ? true : nil)
        func finish(_ response: RPCResponse) async -> RPCResponse {
            var response = response
            if activated, let previous {
                let back = await chromeBridge.open(
                    BrowserOpenParams(url: "", profile: session.profile, tabId: previous.tabId, stream: false, activate: true),
                    workTab: nil, targetSessionId: session.id
                )
                if back.ok, response.ok { response.browserPermission?.restoredTabId = previous.tabId }
            }
            return response
        }

        guard let found = live, let respond else {
            let summary = live.map { "Permission prompt: \($0.prompt.heading) \($0.prompt.requests.joined(separator: ", "))" }
                ?? "No permission prompt on tab \(tab.tabId)"
            appendAudit(method: request.method.rawValue, targetApp: target, summary: summary,
                        latencyMs: elapsedMs(since: startNs), success: true)
            return await finish(success(request, startNs: startNs, result: result, tabId: tab.tabId))
        }

        let index: Int
        switch ChromePermissionPrompt.resolve(respond, buttons: found.prompt.buttons) {
        case .success(let resolved): index = resolved
        case .failure(let error):
            var response = permissionFailure(request, startNs: startNs, code: "INVALID_ARGUMENT", message: error.message, target: target)
            response.browserPermission = result
            return await finish(response)
        }
        let label = found.prompt.buttons[index]
        let kind = ChromePermissionPrompt.kind(ofButton: label)
        let grants = kind != .deny && kind != .close
        if let reason = killSwitch.isBlocked(forSensitiveAction: grants, isMutatingAction: true) {
            return await finish(blockedPolicyResponse(request: request, startNs: startNs, targetApp: target,
                                                      activityTitle: "Permission prompt blocked", reason: reason))
        }
        let origin = ChromePermissionPrompt.originLabel(for: tab.url) ?? ""
        let asks = ([found.prompt.heading] + found.prompt.requests).joined(separator: " ")
        params.tabId = tab.tabId
        params.profile = session.profile
        params.pendingPress = .init(line: "Click “\(label)” on Chrome's prompt: \(asks)", origin: origin, grants: grants)
        var checked = request
        checked.browserPermission = params
        if let refusal = await approvalRefusal(for: checked, startNs: startNs) {
            return await finish(refusal)
        }

        // The user may have taken a while to answer: press only the same prompt, still on the same site.
        let current = await chromeBridge.unfilteredTabs(profile: session.profile, timeoutSeconds: 2, sessionId: session.id)
        let now = current.tabs?.first { $0.tabId == tab.tabId }
        guard let now, ChromePermissionPrompt.originLabel(for: now.url) == origin, !rules.blocksURL(now.url),
              let fresh = ChromePermissionPrompt.find(forURL: now.url, pids: pids).first(where: { $0.prompt == found.prompt }) else {
            var response = permissionFailure(request, startNs: startNs, code: "PROMPT_GONE",
                                             message: "The permission prompt closed or the tab changed site before UseMac pressed “\(label)”. Nothing was pressed.",
                                             target: target)
            result.prompt = nil
            response.browserPermission = result
            return await finish(response)
        }
        emitLiveActivity(LiveActivityItem(kind: .actionStart, appName: target, title: "Pressing “\(label)” on Chrome's permission prompt",
                                          isInProgress: true, browserTabId: tab.tabId, browserProfile: session.profile))
        let (pressed, closed) = await ChromePermissionPrompt.press(fresh, buttonIndex: index, url: now.url, visibleSince: visibleSince)
        let latencyMs = elapsedMs(since: startNs)
        appendAudit(method: request.method.rawValue, targetApp: target,
                    summary: pressed ? "Pressed “\(label)”: \(asks)" : "Could not press “\(label)”: \(asks)",
                    latencyMs: latencyMs, success: pressed)
        emitLiveActivity(LiveActivityItem(kind: .actionStep, appName: target,
                                          title: pressed ? "Pressed “\(label)” on Chrome's permission prompt" : "Permission prompt press failed",
                                          subtitle: asks, latencyMs: latencyMs, success: pressed, isInProgress: false,
                                          browserTabId: tab.tabId, browserProfile: session.profile))
        guard pressed else {
            var response = permissionFailure(request, startNs: startNs, code: "INTERNAL",
                                             message: "Chrome did not accept the press on “\(label)”.", target: target)
            response.browserPermission = result
            return await finish(response)
        }
        result.pressed = label
        result.closed = closed
        return await finish(success(request, startNs: startNs, result: result, tabId: tab.tabId))
    }

    private func success(_ request: RPCRequest, startNs: UInt64, result: BrowserPermissionResult, tabId: Int) -> RPCResponse {
        var response = RPCResponse.success(id: request.id, latencyMs: elapsedMs(since: startNs), browserTabId: tabId,
                                           browserUrl: result.url)
        response.browserPermission = result
        return response
    }

    private func permissionFailure(
        _ request: RPCRequest, startNs: UInt64, code: String, message: String, target: String? = nil
    ) -> RPCResponse {
        let latencyMs = elapsedMs(since: startNs)
        appendAudit(method: request.method.rawValue, targetApp: target ?? "Chrome", summary: message, latencyMs: latencyMs, success: false)
        return .failure(id: request.id, code: code, message: message, latencyMs: latencyMs)
    }
}
