import CoreGraphics
import Foundation
import UseMacProtocol

extension UseMacEngineService {
    func handleBrowserStatus(_ request: RPCRequest, startNs: UInt64) -> RPCResponse {
        let profiles = chromeBridge.connectedProfiles()
        let latencyMs = elapsedMs(since: startNs)
        return .success(
            id: request.id,
            latencyMs: latencyMs,
            status: currentStatus(),
            browserProfiles: profiles
        )
    }

    func handleBrowserReloadExtension(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        let params = request.browserReloadExtension ?? BrowserReloadExtensionParams()
        if let blockReason = killSwitch.isBlocked(forSensitiveAction: false, isMutatingAction: false) {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: "Extension reload blocked",
                reason: blockReason
            )
        }
        let outcome = await chromeBridge.reloadExtension(profile: params.profile, force: params.force ?? false)
        let latencyMs = elapsedMs(since: startNs)
        let summary = outcome.ok
            ? "Reloaded the Chrome extension: " + outcome.profiles.map { "\($0.profileName) v\($0.extensionVersion)" }.joined(separator: ", ")
            : (outcome.error?.message ?? "Extension reload failed")
        appendAudit(method: request.method.rawValue, targetApp: "Chrome (\(params.profile ?? "all profiles"))", summary: summary, latencyMs: latencyMs, success: outcome.ok)
        if outcome.ok {
            return .success(id: request.id, latencyMs: latencyMs, browserProfiles: outcome.profiles)
        } else {
            return .failure(
                id: request.id,
                code: outcome.error?.code ?? "EXTENSION_ERROR",
                message: outcome.error?.message ?? "Extension reload failed",
                latencyMs: latencyMs
            )
        }
    }

    func handleBrowserTabs(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        let params = request.browserTabs ?? BrowserTabsParams()
        if let blockReason = killSwitch.isBlocked(forSensitiveAction: false, isMutatingAction: false) {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: "Browser tabs blocked",
                reason: blockReason
            )
        }
        let bridgeResp = await chromeBridge.tabs(params)
        let latencyMs = elapsedMs(since: startNs)
        let resolvedProfile = bridgeResp.profileName ?? params.profile ?? "Browser"
        if bridgeResp.ok {
            let tabs = bridgeResp.tabs ?? []
            appendAudit(
                method: request.method.rawValue,
                targetApp: "Chrome (\(resolvedProfile))",
                summary: "Listed \(tabs.count) tab(s)",
                latencyMs: latencyMs,
                success: true
            )
            return .success(
                id: request.id,
                latencyMs: latencyMs,
                browserTabs: tabs,
                browserTabId: bridgeResp.tabId
            )
        } else {
            let code = bridgeResp.error?.code ?? "BROWSER_TABS_FAILED"
            let message = bridgeResp.error?.message ?? "Failed to list Chrome tabs"
            appendAudit(method: request.method.rawValue, targetApp: "Chrome (\(resolvedProfile))", summary: message, latencyMs: latencyMs, success: false)
            return .failure(id: request.id, code: code, message: message, latencyMs: latencyMs)
        }
    }

    func handleBrowserOpen(_ request: RPCRequest, startNs: UInt64, recordOwnership: Bool = true) async -> RPCResponse {
        guard var params = request.browserOpen else {
            let latencyMs = elapsedMs(since: startNs)
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "Missing browserOpen payload", latencyMs: latencyMs)
        }

        if let invalid = BrowserStepValidation.invalidEmulationMessage(params.emulation) {
            return .failure(id: request.id, code: "INVALID_ARGUMENT", message: invalid, latencyMs: elapsedMs(since: startNs))
        }

        // With a tabId and activate, an empty url means "only make this tab active" (no navigation).
        let activateOnly = params.activate == true && params.tabId != nil
            && params.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let urlValidation: Result<String, NavigationPolicy.BlockedURL> = activateOnly
            ? .success("")
            : NavigationPolicy.validate(params.url)
        if case .failure(let blocked) = urlValidation {
            let latencyMs = elapsedMs(since: startNs)
            appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: "URL blocked: \(blocked.message)", latencyMs: latencyMs, success: false)
            emitLiveActivity(LiveActivityItem(
                kind: .policyOrSafety,
                appName: "Chrome (\(params.profile ?? "Browser"))",
                title: "Browser open URL blocked",
                subtitle: blocked.message,
                latencyMs: latencyMs,
                success: false,
                isInProgress: false
            ))
            return .failure(id: request.id, code: "URL_BLOCKED", message: blocked.message, latencyMs: latencyMs)
        }
        if case .success(let normalizedURL) = urlValidation {
            params.url = normalizedURL
        }

        if let invalidDialog = BrowserStepValidation.invalidDialogActionMessage(params.dialogAction) {
            let latencyMs = elapsedMs(since: startNs)
            appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: invalidDialog, latencyMs: latencyMs, success: false)
            return .failure(id: request.id, code: "INVALID_REQUEST", message: invalidDialog, latencyMs: latencyMs)
        }

        // Govern any inline `steps` on browser_open identically to browser_act.
        let inlineOpenSteps = params.steps ?? []
        if !inlineOpenSteps.isEmpty {
            if let invalid = BrowserStepValidation.invalidStepMessage(in: inlineOpenSteps) {
                let latencyMs = elapsedMs(since: startNs)
                appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: invalid, latencyMs: latencyMs, success: false)
                return .failure(id: request.id, code: "INVALID_REQUEST", message: invalid, latencyMs: latencyMs)
            }
            var stepUrlErr: String?
            var normalizedSteps = inlineOpenSteps
            for idx in normalizedSteps.indices where normalizedSteps[idx].action == .openURL || normalizedSteps[idx].action == .navigate {
                switch NavigationPolicy.validate(normalizedSteps[idx].url ?? normalizedSteps[idx].text) {
                case .success(let normalized):
                    normalizedSteps[idx].url = normalized
                case .failure(let err):
                    stepUrlErr = err.message
                }
                if stepUrlErr != nil { break }
            }
            if let stepUrlErr {
                let latencyMs = elapsedMs(since: startNs)
                appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: "URL blocked: \(stepUrlErr)", latencyMs: latencyMs, success: false)
                return .failure(id: request.id, code: "URL_BLOCKED", message: stepUrlErr, latencyMs: latencyMs)
            }
            var uploadErr: String?
            for idx in normalizedSteps.indices where normalizedSteps[idx].action == .uploadFile {
                switch ActionExecutor.validateAndNormalizeUploadFiles(normalizedSteps[idx].files) {
                case .success(let canonical):
                    normalizedSteps[idx].files = canonical
                case .failure(let err):
                    uploadErr = err.message
                }
                if uploadErr != nil { break }
            }
            if let uploadErr {
                let latencyMs = elapsedMs(since: startNs)
                appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: "Upload blocked: \(uploadErr)", latencyMs: latencyMs, success: false)
                return .failure(id: request.id, code: "UPLOAD_BLOCKED", message: uploadErr, latencyMs: latencyMs)
            }
            params.steps = normalizedSteps
        }

        let requestedSteps = params.steps ?? []
        let requestedAutoDismiss = params.autoDismissOverlays == true
        let openHasSensitive = requestedSteps.contains { isSensitiveStepForPolicy($0) }
        let openHasMutating = requestedSteps.contains { isMutatingStepForPolicy($0) }
            || requestedAutoDismiss
            || params.dialogAction != nil || params.emulation != nil
        if let blockReason = killSwitch.isBlocked(forSensitiveAction: openHasSensitive, isMutatingAction: openHasMutating) {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: "Browser open blocked",
                reason: blockReason
            )
        }

        if params.emulation != nil, let unsupported = chromeBridge.capabilityRefusal("emulation", profileQuery: params.profile) {
            return .failure(id: request.id, code: "INVALID_ARGUMENT", message: unsupported.error?.message ?? "Emulation is unavailable.")
        }

        let approvalRules = TargetRulesStore.shared.rules
        var verifiedOpenDecision: ChromeExtensionBridge.GovernedSiteDecision?
        if openHasMutating || openHasSensitive {
            var validatedOpen = request
            validatedOpen.browserOpen = params
            let approval = await evaluateApproval(for: validatedOpen, startNs: startNs)
            if let refusal = approval.refusal {
                return refusal
            }
            verifiedOpenDecision = approval.browserSiteDecision
        }

        if let reason = killSwitch.isBlocked(forSensitiveAction: openHasSensitive, isMutatingAction: openHasMutating) {
            return blockedPolicyResponse(request: request, startNs: startNs, targetApp: params.profile,
                                         activityTitle: "Browser open blocked", reason: reason)
        }
        let targetProfile = params.profile ?? chromeBridge.connectedProfiles().first?.profileName ?? "Browser"
        let targetLabel = "Chrome (\(targetProfile))"
        emitLiveActivity(LiveActivityItem(
            kind: .actionStart,
            appName: targetLabel,
            title: "Opening \(AuditRedactor.redactURL(params.url))",
            isInProgress: true,
            browserTabId: nil,
            browserProfile: targetProfile
        ))

        // When site rules or per-site Ask/Read-only policies are active:
        // - Extensions advertising `"site_rules"` receive synced `TargetRules` and validate the committed redirect
        //   URL before executing inline steps/dismiss/emulation in ONE round-trip (returning `deferredMutationsForRule`
        //   whenever a redirect hits a governed rule so the daemon enforces refusal / Ask approval).
        // - Older extensions without `"site_rules"` keep the split path, skipping full observation on the first `open`
        //   leg whenever follow-up steps/emulation will run immediately after and `blockingOverlay` is not needed.
        let currentRules = TargetRulesStore.shared.rules
        let hasInlineMutations = requestedAutoDismiss || !requestedSteps.isEmpty || params.emulation != nil
        let sessionEnforcesSiteRules = currentRules.hasGovernedSiteRules
            && hasInlineMutations
            && chromeBridge.ensureSiteRulesSynced(profileQuery: params.profile, rules: currentRules)
        let deferMutationsForSiteRules = currentRules.hasGovernedSiteRules
            && hasInlineMutations
            && !sessionEnforcesSiteRules
        var wireOpenParams = params
        if deferMutationsForSiteRules {
            wireOpenParams.steps = nil
            wireOpenParams.autoDismissOverlays = nil
            wireOpenParams.emulation = nil
            if !requestedAutoDismiss && (!requestedSteps.isEmpty || params.emulation != nil) {
                wireOpenParams.observationMode = ObservationMode.none
            }
        }

        wireOpenParams.taskId = request.namedTaskId
        let bridgeResp = await openBrowserTab(
            wireOpenParams,
            taskId: request.namedTaskId ?? TaskActivityContext.taskId,
            recordOwnership: recordOwnership,
            verifiedDecision: verifiedOpenDecision
        )
        let resolvedProfile = bridgeResp.profileName ?? params.profile ?? "Browser"
        let resolvedLabel = "Chrome (\(resolvedProfile))"
        if bridgeResp.ok {
            var finalSnapshot = bridgeResp.snapshot ?? bridgeResp.actionResult?.observation
            var finalActionResult = bridgeResp.actionResult
            var finalScreenshot = bridgeResp.screenshot
            let finalUrl = bridgeResp.url
            var finalTitle = bridgeResp.title
            var followUpFailure: (code: String, message: String, hint: String?)?
            if bridgeResp.restricted == true, params.emulation != nil {
                followUpFailure = ("INVALID_ARGUMENT", "Browser emulation cannot be applied to a restricted page.", nil)
            }
            let openDialogs = bridgeResp.actionResult?.dialogs
                ?? (bridgeResp.snapshot?.pageState?.lastDialog.map { [$0] } ?? [])

            // Defense-in-depth validation of the committed redirect URL even on 1-turn `site_rules` extensions.
            let postOpenRules = TargetRulesStore.shared.rules
            let landedUrl = finalUrl ?? params.url
            let landedPolicy = postOpenRules.effectiveSitePolicy(url: landedUrl)
            let deferredRule = bridgeResp.deferredMutationsForRule?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if deferredRule == "denied" || landedPolicy == .block {
                var denied = targetBlockedResponse(
                    request: request,
                    startNs: startNs,
                    targetApp: resolvedLabel,
                    activityTitle: "Browser open blocked",
                    message: TargetRules.blockedSiteMessage(host: nil, afterResult: true)
                )
                denied.browserTabId = bridgeResp.tabId
                return denied
            }
            if hasInlineMutations, (deferredRule == "readonly" || landedPolicy == .readOnly) {
                var denied = targetReadOnlyResponse(
                    request: request,
                    startNs: startNs,
                    targetApp: resolvedLabel,
                    activityTitle: "Browser open blocked",
                    message: TargetRules.readOnlySiteMessage(host: TargetRules.host(ofURL: landedUrl))
                )
                denied.browserTabId = bridgeResp.tabId
                return denied
            }

            // Governed follow-up act: runs when (a) mutations were deferred on daemon side for older extensions,
            // (b) a `site_rules`-capable extension deferred inline mutations after a redirect hit a governed rule
            // (`ask` / `readOnly`), or (c) a legacy extension returned ok for `open` while silently ignoring inline `steps`.
            let extensionDeferredForRule = (deferredRule != nil)
                || (sessionEnforcesSiteRules && landedPolicy == .ask && bridgeResp.actionResult == nil && hasInlineMutations)
            let governedFollowUp = deferMutationsForSiteRules || extensionDeferredForRule
            let legacySkippedSteps = !governedFollowUp && !requestedSteps.isEmpty && bridgeResp.actionResult == nil
            var resolvedFinalUrl = finalUrl
            if bridgeResp.restricted != true && (governedFollowUp || legacySkippedSteps) {
                var followUpSteps: [ActionStep] = []
                if governedFollowUp && requestedAutoDismiss,
                   let ov = bridgeResp.snapshot?.pageState?.blockingOverlay {
                    if let closeId = ov.closeElementId, !closeId.isEmpty {
                        followUpSteps.append(ActionStep(action: .click, elementId: closeId, optional: true))
                    } else if let cx = ov.closeX, let cy = ov.closeY, cx.isFinite, cy.isFinite {
                        followUpSteps.append(ActionStep(action: .click, x: cx, y: cy, optional: true))
                    }
                }
                followUpSteps.append(contentsOf: requestedSteps)

                if !followUpSteps.isEmpty || params.emulation != nil {
                    if let targetTabId = bridgeResp.tabId ?? params.tabId {
                        let followUpParams = BrowserActParams(
                            profile: bridgeResp.profileName ?? params.profile,
                            tabId: targetTabId,
                            steps: followUpSteps,
                            stopOnError: true,
                            returnObservation: true,
                            returnDiffOnly: params.returnDiffOnly ?? false,
                            observationMode: params.observationMode,
                            dialogAction: params.dialogAction,
                            dialogPromptText: params.dialogPromptText,
                            emulation: governedFollowUp ? params.emulation : nil,
                            deferSettle: params.deferSettle,
                            captureSemanticTargets: params.captureSemanticTargets,
                            axDiffMode: params.axDiffMode,
                            includeOffscreen: params.includeOffscreen
                        )
                        var verifiedFollowUpDecision: ChromeExtensionBridge.GovernedSiteDecision?
                        let redirectHitNewAskSite = TargetRules.site(ofURL: landedUrl) != TargetRules.site(ofURL: params.url)
                            || approvalRules.effectiveSitePolicy(url: params.url) != .ask
                        var needsRedirectApproval = deferredRule == "loading"
                            || ((deferredRule == "ask" || (governedFollowUp && landedPolicy == .ask)) && redirectHitNewAskSite)
                            || (governedFollowUp && bridgeResp.url.map {
                                TargetRules.site(ofURL: $0) != TargetRules.site(ofURL: params.url)
                            } == true)
                        if governedFollowUp, params.emulation != nil {
                            let landed = await chromeBridge.governedSiteDecision(
                                profile: followUpParams.profile, tabId: targetTabId, candidateURLs: [], checksTab: true
                            )
                            if let failure = landed.failure {
                                var denied = RPCResponse.failure(id: request.id, code: failure.error?.code ?? "TARGET_BLOCKED",
                                    message: failure.error?.message ?? "The redirect destination could not be confirmed.")
                                denied.browserTabId = targetTabId
                                return denied
                            }
                            if landed.policy == .readOnly {
                                var denied = targetReadOnlyResponse(request: request, startNs: startNs, targetApp: resolvedLabel,
                                    activityTitle: "Browser emulation blocked", message: TargetRules.readOnlySiteMessage(host: landed.site?.host))
                                denied.browserTabId = targetTabId
                                return denied
                            }
                            verifiedFollowUpDecision = landed
                            if landed.policy == .ask,
                               landed.site != TargetRules.site(ofURL: params.url) || approvalRules.effectiveSitePolicy(url: params.url) != .ask {
                                needsRedirectApproval = true
                            }
                        }
                        if needsRedirectApproval {
                            let redirectedAct = RPCRequest(
                                id: request.id,
                                method: .browserAct,
                                browserAct: followUpParams,
                                taskId: request.namedTaskId,
                                agent: request.agent
                            )
                            let followUpApproval = await evaluateApproval(for: redirectedAct, startNs: startNs, browserAct: followUpParams)
                            if let refusal = followUpApproval.refusal {
                                var denied = refusal
                                denied.browserTabId = targetTabId
                                return denied
                            }
                            if let decision = followUpApproval.browserSiteDecision {
                                verifiedFollowUpDecision = decision
                            }
                        }
                        let followUpMutates = followUpSteps.contains(where: isMutatingStepForPolicy)
                            || followUpParams.emulation != nil || followUpParams.dialogAction != nil
                        if let reason = killSwitch.isBlocked(forSensitiveAction: followUpSteps.contains(where: isSensitiveStepForPolicy),
                                                             isMutatingAction: followUpMutates) {
                            var denied = blockedPolicyResponse(request: request, startNs: startNs, targetApp: resolvedLabel,
                                                               activityTitle: "Browser open steps blocked", reason: reason)
                            denied.browserTabId = targetTabId
                            return denied
                        }
                        if let abort = Self.activeHandoffExecution?.failure {
                            return .failure(id: request.id, code: abort.code, message: abort.message)
                        }
                        let actResp = await chromeBridge.act(followUpParams, verifiedDecision: verifiedFollowUpDecision)
                        if actResp.ok {
                            var mergedResult = actResp.actionResult
                            if Self.activeHandoffOperationId != nil, followUpSteps.count > requestedSteps.count, var result = mergedResult {
                                let overlaySteps = followUpSteps.count - requestedSteps.count
                                result.stepResults = result.stepResults.dropFirst(overlaySteps).map { step in
                                    var shifted = step
                                    shifted.index -= overlaySteps
                                    return shifted
                                }
                                mergedResult = result
                            }
                            if !openDialogs.isEmpty, var res = mergedResult {
                                res.dialogs = openDialogs + (res.dialogs ?? [])
                                mergedResult = res
                            }
                            finalActionResult = mergedResult
                            var mergedSnap = actResp.snapshot ?? actResp.actionResult?.observation ?? finalSnapshot
                            if mergedSnap?.pageState != nil, mergedSnap?.pageState?.lastDialog == nil,
                               let lastOpenDialog = openDialogs.last {
                                mergedSnap?.pageState?.lastDialog = lastOpenDialog
                            }
                            finalSnapshot = mergedSnap
                            finalScreenshot = actResp.screenshot ?? finalScreenshot
                            resolvedFinalUrl = actResp.url ?? resolvedFinalUrl
                            finalTitle = actResp.title ?? finalTitle
                        } else {
                            followUpFailure = (
                                code: actResp.error?.code ?? "BROWSER_ACT_FAILED",
                                message: actResp.error?.message ?? "Failed to execute inline browser_open steps",
                                hint: actResp.error?.hint
                            )
                        }
                    } else {
                        followUpFailure = (
                            code: "BROWSER_OPEN_FAILED",
                            message: "Extension opened the page without returning a tabId to execute the requested inline steps.",
                            hint: nil
                        )
                    }
                }
            }

            let latencyMs = elapsedMs(since: startNs)
            if let failure = followUpFailure {
                appendAudit(method: request.method.rawValue, targetApp: resolvedLabel, summary: failure.message, latencyMs: latencyMs, success: false)
                emitLiveActivity(LiveActivityItem(
                    kind: .actionComplete,
                    appName: resolvedLabel,
                    title: ActivityCaption.hostOrText(params.url).map { "Couldn't complete \($0)" } ?? "Couldn't run page steps",
                    subtitle: ActivityCaption.reason(errorCode: failure.code, message: failure.message, inBrowser: true) ?? failure.message,
                    latencyMs: latencyMs,
                    success: false,
                    isInProgress: false,
                    browserTabId: bridgeResp.tabId,
                    browserProfile: resolvedProfile
                ))
                var denied = RPCResponse.failure(id: request.id, code: failure.code, message: failure.message, latencyMs: latencyMs, hint: failure.hint)
                denied.browserTabId = bridgeResp.tabId
                return denied
            } else {
                if let stepCount = finalActionResult?.stepResults.count, stepCount > 0 {
                    incrementActionCount(by: stepCount)
                }
                let auditId = appendAudit(
                    method: request.method.rawValue,
                    targetApp: resolvedLabel,
                    summary: "Opened \(resolvedFinalUrl ?? params.url)",
                    latencyMs: latencyMs,
                    success: true
                )
                if finalActionResult?.success != false {
                    recordSessionTrace(auditId: auditId, method: .browserOpen, steps: requestedSteps,
                                       results: finalActionResult?.stepResults ?? [], profile: resolvedProfile,
                                       url: resolvedFinalUrl ?? params.url, openURL: params.url)
                }
                emitLiveActivity(LiveActivityItem(
                    kind: .actionComplete,
                    appName: resolvedLabel,
                    windowTitle: finalTitle,
                    title: "Opened \(finalTitle ?? params.url)",
                    subtitle: resolvedFinalUrl,
                    latencyMs: latencyMs,
                    success: true,
                    isInProgress: false,
                    browserTabId: bridgeResp.tabId,
                    browserProfile: resolvedProfile
                ))
                return .success(
                    id: request.id,
                    latencyMs: latencyMs,
                    snapshot: finalSnapshot,
                    actionResult: finalActionResult,
                    screenshot: finalScreenshot,
                    browserTabId: bridgeResp.tabId,
                    browserUrl: resolvedFinalUrl,
                    browserTitle: finalTitle
                )
            }
        } else {
            let latencyMs = elapsedMs(since: startNs)
            let code = bridgeResp.error?.code ?? "BROWSER_OPEN_FAILED"
            let message = bridgeResp.error?.message ?? "Failed to open URL in Chrome"
            appendAudit(method: request.method.rawValue, targetApp: resolvedLabel, summary: message, latencyMs: latencyMs, success: false)
            emitLiveActivity(LiveActivityItem(
                kind: .actionComplete,
                appName: resolvedLabel,
                title: ActivityCaption.hostOrText(params.url).map { "Couldn't open \($0)" } ?? "Couldn't open the page",
                subtitle: ActivityCaption.reason(errorCode: code, message: message, inBrowser: true) ?? message,
                latencyMs: latencyMs,
                success: false,
                isInProgress: false
            ))
            return .failure(id: request.id, code: code, message: message, latencyMs: latencyMs, hint: bridgeResp.error?.hint)
        }
    }

    func handleBrowserObserve(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        let params = request.browserObserve ?? BrowserObserveParams()
        if let blockReason = killSwitch.isBlocked(forSensitiveAction: false, isMutatingAction: false) {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: "Browser observe blocked",
                reason: blockReason
            )
        }
        let bridgeResp = await chromeBridge.observe(params)
        let latencyMs = elapsedMs(since: startNs)
        let resolvedProfile = bridgeResp.profileName ?? params.profile ?? "Browser"
        let resolvedLabel = "Chrome (\(resolvedProfile))"

        if bridgeResp.ok, var snapshot = bridgeResp.snapshot {
            recordObserveMetrics(latencyMs: snapshot.latencyMs, fromHotCache: false)
            if let overlay = snapshot.pageState?.blockingOverlay {
                snapshot.agentFeedback = AgentFeedback(
                    severity: overlay.blocksScroll ? "blocked" : "warning",
                    trigger: "blocking_overlay",
                    diagnosis: "Overlay detected on page: \"\(overlay.summary)\"",
                    suggestedAction: overlay.closeElementId != nil || (overlay.closeX != nil && overlay.closeY != nil)
                        ? "Dismiss the overlay before interacting with the page."
                        : "Press Escape or call vision_query(mode: 'diagnose') to locate the close button.",
                    suggestedX: overlay.closeX,
                    suggestedY: overlay.closeY,
                    suggestedElementId: overlay.closeElementId,
                    source: "dom-overlay",
                    latencyMs: snapshot.latencyMs
                )
            }
            appendAudit(
                method: request.method.rawValue,
                targetApp: resolvedLabel,
                summary: "Observed \(snapshot.elements.count) DOM elements",
                latencyMs: latencyMs,
                success: true
            )
            emitLiveActivity(LiveActivityItem(
                kind: .observe,
                appName: resolvedLabel,
                windowTitle: bridgeResp.title ?? snapshot.app.windowTitle,
                windowBounds: snapshot.app.windowBounds,
                title: "Observed \(snapshot.elements.count) elements",
                subtitle: "chrome-dom",
                mechanism: "chrome-dom",
                latencyMs: snapshot.latencyMs,
                success: true,
                isInProgress: false,
                browserTabId: bridgeResp.tabId ?? params.tabId,
                browserProfile: resolvedProfile
            ))
            var obsScreenshot = bridgeResp.screenshot
            if params.returnImageContent != true {
                obsScreenshot?.base64Data = nil
            }
            return .success(
                id: request.id,
                latencyMs: latencyMs,
                snapshot: snapshot,
                screenshot: obsScreenshot,
                browserTabId: bridgeResp.tabId,
                browserUrl: bridgeResp.url,
                browserTitle: bridgeResp.title
            )
        } else {
            let code = bridgeResp.error?.code ?? "BROWSER_OBSERVE_FAILED"
            let message = bridgeResp.error?.message ?? "Failed to observe browser tab"
            appendAudit(method: request.method.rawValue, targetApp: resolvedLabel, summary: message, latencyMs: latencyMs, success: false)
            emitLiveActivity(LiveActivityItem(
                kind: .observe,
                appName: resolvedLabel,
                title: "Couldn't read the page",
                subtitle: ActivityCaption.reason(errorCode: code, message: message, inBrowser: true) ?? message,
                latencyMs: latencyMs,
                success: false,
                isInProgress: false
            ))
            return .failure(id: request.id, code: code, message: message, latencyMs: latencyMs, hint: bridgeResp.error?.hint)
        }
    }

    func handleBrowserExtract(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        let params = request.browserExtract ?? BrowserExtractParams()
        let isEvalMode = (params.normalizedMode == "eval")
        if let blockReason = killSwitch.isBlocked(forSensitiveAction: isEvalMode, isMutatingAction: isEvalMode) {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: isEvalMode ? "Browser eval blocked" : "Browser extract blocked",
                reason: blockReason
            )
        }
        let approval = await evaluateApproval(for: request, startNs: startNs)
        if let refusal = approval.refusal {
            return refusal
        }
        let bridgeResp = await chromeBridge.extract(params, verifiedDecision: approval.browserSiteDecision)
        let latencyMs = elapsedMs(since: startNs)
        let resolvedProfile = bridgeResp.profileName ?? params.profile ?? "Browser"
        let resolvedLabel = "Chrome (\(resolvedProfile))"

        if bridgeResp.ok, let extracted = bridgeResp.extractResult {
            let resultMode = extracted.mode.lowercased()
            let isDownloads = resultMode == "downloads"
            let auditSummary: String
            var subtitle = extracted.rowCount.map { "\($0) rows · \(extracted.columnCount ?? 0) cols" } ?? "chrome-extract"
            if isEvalMode {
                auditSummary = AuditRedactor.evalSummary(params.expression ?? "")
            } else if isDownloads {
                let count = extracted.downloads?.count ?? 0
                subtitle = "\(count) \(count == 1 ? "download" : "downloads")"
                auditSummary = "Extracted downloads (\(subtitle))"
            } else if resultMode == "console" {
                let count = extracted.rowCount ?? 0
                subtitle = "\(count) entries"
                auditSummary = "Extracted console logs (\(subtitle))"
            } else if resultMode == "network" {
                let count = extracted.rowCount ?? 0
                subtitle = "\(count) \(count == 1 ? "response" : "responses")"
                auditSummary = "Extracted network (\(subtitle))"
            } else {
                auditSummary = "Extracted \(extracted.mode) (\(extracted.rowCount ?? 0) rows, \(extracted.columnCount ?? 0) cols)"
            }
            appendAudit(
                method: request.method.rawValue,
                targetApp: resolvedLabel,
                summary: auditSummary,
                latencyMs: latencyMs,
                success: true
            )
            emitLiveActivity(LiveActivityItem(
                kind: .observe,
                appName: resolvedLabel,
                windowTitle: bridgeResp.title ?? extracted.title,
                title: "Extracted \(extracted.mode) data",
                subtitle: subtitle,
                mechanism: "chrome-extract",
                latencyMs: extracted.latencyMs,
                success: true,
                isInProgress: false,
                browserTabId: isDownloads ? nil : (bridgeResp.tabId ?? params.tabId),
                browserProfile: resolvedProfile
            ))
            return .success(
                id: request.id,
                latencyMs: latencyMs,
                browserExtract: extracted,
                browserTabId: isDownloads ? nil : (bridgeResp.tabId ?? extracted.tabId),
                browserUrl: bridgeResp.url ?? extracted.url,
                browserTitle: bridgeResp.title ?? extracted.title
            )
        } else {
            let code = bridgeResp.error?.code ?? "BROWSER_EXTRACT_FAILED"
            let message = bridgeResp.error?.message ?? "Failed to extract browser data"
            appendAudit(method: request.method.rawValue, targetApp: resolvedLabel, summary: message, latencyMs: latencyMs, success: false)
            return .failure(id: request.id, code: code, message: message, latencyMs: latencyMs, hint: bridgeResp.error?.hint)
        }
    }

    func handleBrowserScreenshot(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        let params = request.browserScreenshot ?? BrowserScreenshotParams()
        if let blockReason = killSwitch.isBlocked(forSensitiveAction: false, isMutatingAction: false) {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: "Browser screenshot blocked",
                reason: blockReason
            )
        }
        let beforeShotFrame = (params.diffCrop == true)
            ? chromeBridge.latestFrame(profileQuery: params.profile, tabId: params.tabId)
            : nil
        let bridgeResp = await chromeBridge.screenshot(params)
        let latencyMs = elapsedMs(since: startNs)
        let resolvedProfile = bridgeResp.profileName ?? params.profile ?? "Browser"
        let resolvedLabel = "Chrome (\(resolvedProfile))"

        if bridgeResp.ok, let rawShot = bridgeResp.screenshot {
            var shot = rawShot
            let includeBase64 = params.returnImageContent != false
            let resolvedTabId = bridgeResp.tabId ?? params.tabId
            let targetKey = "browser:\(resolvedProfile.lowercased()):\(resolvedTabId ?? -1)"
            let rawData = bridgeResp.screenshotData
                ?? rawShot.base64Data.flatMap { Data(base64Encoded: $0) }
                ?? (try? Data(contentsOf: URL(fileURLWithPath: rawShot.path)))
            if let rawData {
                if params.diffCrop == true, cachedScreenshotJPEG(forKey: targetKey) == nil,
                   let beforeFrame = beforeShotFrame, !beforeFrame.showsIndicator {
                    storeScreenshotJPEG(beforeFrame.jpegData, forKey: targetKey)
                }
                let maxDim = max(params.viewportWidth ?? 1280, params.viewportHeight ?? 1280)
                let quality = Double(params.quality ?? 84) / 100.0
                let cropped = applyRegionOrDiffCrop(
                    jpegData: rawData,
                    original: rawShot,
                    targetKey: targetKey,
                    region: params.region,
                    diffCrop: params.diffCrop == true,
                    maxDimension: maxDim,
                    quality: quality,
                    includeBase64: includeBase64
                )
                shot = cropped.screenshot
            }
            if !includeBase64 {
                shot.base64Data = nil
            }
            appendAudit(
                method: request.method.rawValue,
                targetApp: resolvedLabel,
                summary: "Captured browser \(shot.width)x\(shot.height) JPEG (\(shot.byteCount) bytes)",
                latencyMs: latencyMs,
                success: true
            )
            emitLiveActivity(LiveActivityItem(
                kind: .screenshot,
                appName: resolvedLabel,
                windowTitle: bridgeResp.title,
                title: (params.selector != nil || params.elementId != nil) ? "Inspecting element" : "Inspecting page",
                subtitle: "\(shot.width)×\(shot.height) · \(max(1, shot.byteCount / 1024)) KB",
                latencyMs: shot.latencyMs,
                success: true,
                isInProgress: false,
                browserTabId: bridgeResp.tabId ?? params.tabId,
                browserProfile: resolvedProfile
            ))
            return .success(
                id: request.id,
                latencyMs: latencyMs,
                screenshot: shot,
                browserTabId: bridgeResp.tabId,
                browserUrl: bridgeResp.url,
                browserTitle: bridgeResp.title
            )
        } else {
            let code = bridgeResp.error?.code ?? "BROWSER_SCREENSHOT_FAILED"
            let message = bridgeResp.error?.message ?? "Failed to capture browser screenshot"
            appendAudit(method: request.method.rawValue, targetApp: resolvedLabel, summary: message, latencyMs: latencyMs, success: false)
            return .failure(id: request.id, code: code, message: message, latencyMs: latencyMs, hint: bridgeResp.error?.hint)
        }
    }

    func handleBrowserAct(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        guard var params = request.browserAct else {
            let latencyMs = elapsedMs(since: startNs)
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "Missing browserAct payload", latencyMs: latencyMs)
        }
        if let invalid = BrowserStepValidation.invalidEmulationMessage(params.emulation) {
            return .failure(id: request.id, code: "INVALID_ARGUMENT", message: invalid, latencyMs: elapsedMs(since: startNs))
        }
        if let invalidDialog = BrowserStepValidation.invalidDialogActionMessage(params.dialogAction) {
            let latencyMs = elapsedMs(since: startNs)
            appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: invalidDialog, latencyMs: latencyMs, success: false)
            return .failure(id: request.id, code: "INVALID_REQUEST", message: invalidDialog, latencyMs: latencyMs)
        }
        if let invalid = BrowserStepValidation.invalidStepMessage(in: params.steps) {
            let latencyMs = elapsedMs(since: startNs)
            appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: invalid, latencyMs: latencyMs, success: false)
            return .failure(id: request.id, code: "INVALID_REQUEST", message: invalid, latencyMs: latencyMs)
        }

        var urlValidationError: String?
        for idx in params.steps.indices where params.steps[idx].action == .openURL || params.steps[idx].action == .navigate {
            switch NavigationPolicy.validate(params.steps[idx].url ?? params.steps[idx].text) {
            case .success(let normalizedURL):
                params.steps[idx].url = normalizedURL
            case .failure(let err):
                urlValidationError = err.message
            }
            if urlValidationError != nil { break }
        }
        if let urlErr = urlValidationError {
            let latencyMs = elapsedMs(since: startNs)
            appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: "URL blocked: \(urlErr)", latencyMs: latencyMs, success: false)
            emitLiveActivity(LiveActivityItem(
                kind: .policyOrSafety,
                appName: "Chrome (\(params.profile ?? "Browser"))",
                title: "Browser URL blocked",
                subtitle: urlErr,
                latencyMs: latencyMs,
                success: false,
                isInProgress: false
            ))
            return .failure(id: request.id, code: "URL_BLOCKED", message: urlErr, latencyMs: latencyMs)
        }

        let hasSensitive = params.steps.contains { isSensitiveStepForPolicy($0) }
        let hasMutating = params.steps.contains { isMutatingStepForPolicy($0) } || params.dialogAction != nil || params.emulation != nil
        var blockReason = killSwitch.isBlocked(forSensitiveAction: hasSensitive, isMutatingAction: hasMutating)
        let readOnlyRequested = blockReason == nil && params.readOnly == true && hasMutating
        if readOnlyRequested {
            blockReason = "Mutating browser step blocked because readOnly=true was requested (only scroll, hover, wait, and target are permitted)."
        }
        if let blockReason {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: "Browser action blocked",
                reason: blockReason,
                readOnlyRequested: readOnlyRequested
            )
        }

        // Validate & canonicalize local file paths before sending uploadFile steps to Chrome CDP
        var uploadValidationError: String?
        for idx in params.steps.indices where params.steps[idx].action == .uploadFile {
            switch ActionExecutor.validateAndNormalizeUploadFiles(params.steps[idx].files) {
            case .success(let canonicalPaths):
                params.steps[idx].files = canonicalPaths
            case .failure(let err):
                uploadValidationError = err.message
            }
            if uploadValidationError != nil { break }
        }
        if let uploadErr = uploadValidationError {
            let latencyMs = elapsedMs(since: startNs)
            appendAudit(method: request.method.rawValue, targetApp: params.profile ?? "Chrome", summary: "Upload blocked: \(uploadErr)", latencyMs: latencyMs, success: false)
            emitLiveActivity(LiveActivityItem(
                kind: .policyOrSafety,
                appName: "Chrome (\(params.profile ?? "Browser"))",
                title: "File upload blocked",
                subtitle: uploadErr,
                latencyMs: latencyMs,
                success: false,
                isInProgress: false
            ))
            return .failure(id: request.id, code: "UPLOAD_BLOCKED", message: uploadErr, latencyMs: latencyMs)
        }

        if params.emulation != nil, let unsupported = chromeBridge.capabilityRefusal("emulation", profileQuery: params.profile) {
            return .failure(id: request.id, code: "INVALID_ARGUMENT", message: unsupported.error?.message ?? "Emulation is unavailable.")
        }
        let approval = await evaluateApproval(for: request, startNs: startNs, browserAct: params)
        if let refusal = approval.refusal {
            return refusal
        }
        if let decision = approval.browserSiteDecision {
            if params.tabId == nil { params.tabId = decision.tabId }
            if params.profile == nil { params.profile = decision.profile }
        }
        if let reason = killSwitch.isBlocked(forSensitiveAction: hasSensitive, isMutatingAction: hasMutating) {
            return blockedPolicyResponse(request: request, startNs: startNs, targetApp: params.profile,
                                         activityTitle: "Browser action blocked", reason: reason)
        }
        let targetProfile = params.profile ?? chromeBridge.connectedProfiles().first?.profileName ?? "Browser"
        let targetLabel = "Chrome (\(targetProfile))"
        emitLiveActivity(LiveActivityItem(
            kind: .actionStart,
            appName: targetLabel,
            title: "Running \(params.steps.count) browser step\(params.steps.count == 1 ? "" : "s")…",
            isInProgress: true,
            browserTabId: params.tabId,
            browserProfile: targetProfile
        ))

        let beforeFrame = chromeBridge.latestFrame(profileQuery: params.profile, tabId: params.tabId)
        let bridgeResp = await chromeBridge.act(params, verifiedDecision: approval.browserSiteDecision)
        let afterFrame = chromeBridge.latestFrame(profileQuery: bridgeResp.profileName ?? params.profile, tabId: bridgeResp.tabId ?? params.tabId)
        let resolvedProfile = bridgeResp.profileName ?? params.profile ?? "Browser"
        let resolvedLabel = "Chrome (\(resolvedProfile))"

        if bridgeResp.ok {
            var enrichedActionResult = bridgeResp.actionResult
            var responseScreenshot = bridgeResp.screenshot
            var noVisualEffectStep: ActionStepType?
            var noVisualEffectDiffPct: Double?
            var computedDirty: DirtyRegionResult?

            let resolvedTabId = bridgeResp.tabId ?? params.tabId
            let browserTargetKey = "browser:\(resolvedProfile.lowercased()):\(resolvedTabId ?? -1)"
            let afterShotJPEG: Data? = bridgeResp.screenshotData
                ?? bridgeResp.screenshot?.base64Data.flatMap { Data(base64Encoded: $0) }
                ?? (bridgeResp.screenshot.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0.path)) })
            let effectiveAfterJPEG = afterShotJPEG ?? afterFrame?.jpegData
            let effectiveBeforeJPEG: Data? = {
                if let before = beforeFrame?.jpegData {
                    let indicatorMismatch = afterShotJPEG != nil && beforeFrame?.showsIndicator == true
                    if !indicatorMismatch, (afterShotJPEG != nil || beforeFrame?.capturedAt != afterFrame?.capturedAt) {
                        return before
                    }
                }
                return cachedScreenshotJPEG(forKey: browserTargetKey)
            }()

            let verifyPromptTrimmed = params.verify?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasVerifyPrompt = !verifyPromptTrimmed.isEmpty
            let lastNonWaitStepAction: ActionStepType? = {
                if let steps = enrichedActionResult?.stepResults, !steps.isEmpty {
                    let idx = steps.lastIndex(where: { $0.action != .wait }) ?? (steps.count - 1)
                    return steps[idx].action
                }
                return params.steps.last(where: { $0.action != .wait })?.action
            }()
            let hasObservation = params.returnObservation
                && params.observationMode != ObservationMode.none
                && (enrichedActionResult?.observation != nil)
            let scrollStallEligible = hasObservation && lastNonWaitStepAction == .scroll
            let shouldComputeDirtyRegion = params.diffCrop == true || hasVerifyPrompt || scrollStallEligible

            // Decode `afterCG` at most ONCE across dirty-region diff, dirty-rect OCR, crop, and auto-reflex.
            var decodedAfterCG: CGImage?

            if shouldComputeDirtyRegion,
               let beforeJPEG = effectiveBeforeJPEG,
               let afterJPEG = effectiveAfterJPEG {
                let afterCG = LocalVisionEngine.decodeCGImage(fromJPEG: afterJPEG)
                decodedAfterCG = afterCG
                let dirty: DirtyRegionResult
                if let beforeCG = LocalVisionEngine.decodeCGImage(fromJPEG: beforeJPEG), let afterCG {
                    dirty = LocalVisionEngine.computeDirtyRegion(before: beforeCG, after: afterCG)
                } else {
                    dirty = LocalVisionEngine.computeDirtyRegion(beforeJPEG: beforeJPEG, afterJPEG: afterJPEG)
                }
                computedDirty = dirty
                let diffPct = dirty.overallDiffPercent

                if var actionRes = enrichedActionResult {
                    if let dirtyRect = dirty.dirtyRect {
                        actionRes.dirtyRect = dirtyRect
                    }
                    if !actionRes.stepResults.isEmpty {
                        let lastActionIdx = actionRes.stepResults.lastIndex(where: { $0.action != .wait }) ?? (actionRes.stepResults.count - 1)
                        actionRes.stepResults[lastActionIdx].visualChangePercent = diffPct
                        let stepAction = actionRes.stepResults[lastActionIdx].action
                        let mechLower = actionRes.stepResults[lastActionIdx].mechanism.lowercased()
                        let isDownloadClick = mechLower.contains("download") || actionRes.stepResults[lastActionIdx].downloadPath != nil
                        // Only flag low visual diff on scroll, or no-effect click/key when BOTH DOM is unchanged AND max 16x10 tile diff < 0.8%.
                        let urlChanged = beforeFrame?.url != nil && afterFrame?.url != nil && beforeFrame?.url != afterFrame?.url
                        let domUnchanged = Self.isDOMUnchanged(actionResult: actionRes, params: params)
                        if diffPct < 1.2 && !isDownloadClick && !urlChanged && stepAction == .scroll && actionRes.stepResults[lastActionIdx].blockedWarning == nil {
                            actionRes.stepResults[lastActionIdx].blockedWarning = String(
                                format: "Visual diff after %@ was only %.2f%% — screen barely changed (possible popup/overlay or scroll lock).",
                                stepAction.rawValue,
                                diffPct
                            )
                        } else if (stepAction == .click || stepAction == .doubleClick || stepAction == .pressKey),
                                  !isDownloadClick,
                                  !urlChanged,
                                  domUnchanged && dirty.maxTileDiffPercent < 0.8,
                                  actionRes.stepResults[lastActionIdx].blockedWarning == nil {
                            noVisualEffectStep = stepAction
                            noVisualEffectDiffPct = diffPct
                        }

                        // Fast <20 ms dirty-rect Apple Vision OCR delta when pixels changed locally without a DOM diff (e.g. canvas/toast).
                        if let dirtyRect = dirty.dirtyRect,
                           dirty.maxTileDiffPercent >= 0.8,
                           (domUnchanged || params.diffCrop == true) {
                            let ocrCG = afterCG
                            let deltaOCR = await Task.detached(priority: .userInitiated) {
                                if let ocrCG {
                                    return LocalVisionEngine.recognizeText(in: ocrCG, region: dirtyRect, fast: true)
                                }
                                return LocalVisionEngine.recognizeText(inJPEG: afterJPEG, region: dirtyRect, fast: true)
                            }.value
                            if !deltaOCR.text.isEmpty {
                                actionRes.visualDeltaOCR = deltaOCR.text
                            }
                        }
                    }
                    enrichedActionResult = actionRes
                }
            }
            if let effectiveAfterJPEG {
                storeScreenshotJPEG(effectiveAfterJPEG, forKey: browserTargetKey)
            }

            let includeActBase64: Bool = {
                if let explicit = params.returnImageContent { return explicit }
                return params.diffCrop == true
            }()

            // Wire `diffCrop: true` on browser_act: crop post-action JPEG to dirtyRect without re-decoding.
            if params.diffCrop == true,
               let afterJPEG = effectiveAfterJPEG,
               let dirtyRect = computedDirty?.dirtyRect {
                let croppedShot: ScreenshotResult?
                if let cg = decodedAfterCG {
                    croppedShot = saveCroppedJPEG(
                        fromCGImage: cg,
                        rect: dirtyRect,
                        padding: 24,
                        maxDimension: 1024,
                        quality: 0.80,
                        includeBase64: includeActBase64,
                        latencyMs: bridgeResp.screenshot?.latencyMs ?? 0
                    )
                } else {
                    croppedShot = saveCroppedJPEG(
                        fromJPEG: afterJPEG,
                        rect: dirtyRect,
                        padding: 24,
                        maxDimension: 1024,
                        quality: 0.80,
                        includeBase64: includeActBase64,
                        latencyMs: bridgeResp.screenshot?.latencyMs ?? 0
                    )
                }
                if let croppedShot {
                    responseScreenshot = croppedShot
                    enrichedActionResult?.screenshot = croppedShot
                    enrichedActionResult?.observation?.screenshotPath = croppedShot.path
                }
            }

            // Two-Way Auto-Visual Reflex: when a scroll stalls or an overlay blocks the page,
            // UseMac immediately diagnoses what happened locally (DOM + fast <20ms dirty-rect Apple Vision OCR) with zero disk I/O.
            if var actionRes = enrichedActionResult {
                let blockedStep = actionRes.stepResults.last(where: { $0.blockedWarning != nil })
                let domOverlay = actionRes.observation?.pageState?.blockingOverlay
                if blockedStep != nil || domOverlay != nil {
                    if let overlay = domOverlay, (overlay.closeElementId != nil || (overlay.closeX != nil && overlay.closeY != nil)) {
                        actionRes.agentFeedback = AgentFeedback(
                            severity: "blocked",
                            trigger: blockedStep?.action == .scroll ? "scroll_blocked" : "blocking_overlay",
                            diagnosis: blockedStep?.blockedWarning ?? "Overlay blocking page: \"\(overlay.summary)\"",
                            suggestedAction: "Click the overlay close control, then retry your action.",
                            suggestedX: overlay.closeX,
                            suggestedY: overlay.closeY,
                            suggestedElementId: overlay.closeElementId,
                            source: "dom-overlay",
                            latencyMs: 0.2
                        )
                    } else if let afterJPEG = effectiveAfterJPEG {
                        let reflexStartNs = DispatchTime.now().uptimeNanoseconds
                        let vpW = Double(afterFrame?.viewportWidth ?? Int(actionRes.observation?.pageState?.viewportWidth ?? 1280))
                        let vpH = Double(afterFrame?.viewportHeight ?? Int(actionRes.observation?.pageState?.viewportHeight ?? 800))
                        let reflexRegion = computedDirty?.dirtyRect
                        let preDecodedCG = decodedAfterCG
                        let diag = await Task.detached(priority: .userInitiated) {
                            if let preDecodedCG {
                                return Self.diagnoseInMemoryWithAppleVision(
                                    cgImage: preDecodedCG,
                                    dirtyRect: reflexRegion,
                                    viewportWidth: vpW,
                                    viewportHeight: vpH
                                )
                            }
                            return Self.diagnoseInMemoryWithAppleVision(
                                jpegData: afterJPEG,
                                dirtyRect: reflexRegion,
                                viewportWidth: vpW,
                                viewportHeight: vpH
                            )
                        }.value
                        let reflexMs = elapsedMs(since: reflexStartNs)
                        if actionRes.visualDeltaOCR == nil, !diag.deltaText.isEmpty {
                            actionRes.visualDeltaOCR = diag.deltaText
                        }
                        if diag.blockingDetected {
                            let suggestion: String
                            if let rx = diag.closeX, let ry = diag.closeY {
                                suggestion = String(format: "Click the detected dismiss/close control at (%.1f, %.1f), then retry.", rx, ry)
                            } else {
                                suggestion = "Check the validation error / disabled control or press Escape before retrying."
                            }
                            actionRes.agentFeedback = AgentFeedback(
                                severity: "blocked",
                                trigger: blockedStep?.action == .scroll
                                    ? "scroll_blocked"
                                    : (noVisualEffectStep != nil ? "action_no_visual_change" : "blocking_overlay"),
                                diagnosis: "\(blockedStep?.blockedWarning ?? "") \(diag.summary)".trimmingCharacters(in: .whitespaces),
                                suggestedAction: suggestion,
                                suggestedX: diag.closeX,
                                suggestedY: diag.closeY,
                                source: "apple-vision-ocr",
                                latencyMs: (reflexMs * 100).rounded() / 100
                            )
                        } else if let warn = blockedStep?.blockedWarning {
                            actionRes.agentFeedback = AgentFeedback(
                                severity: "warning",
                                trigger: "scroll_blocked",
                                diagnosis: "\(warn) Apple Vision OCR saw no popup overlay.",
                                suggestedAction: "Try scrolling inside a specific inner container or check if you reached the end of the page.",
                                source: "apple-vision-ocr",
                                latencyMs: (reflexMs * 100).rounded() / 100
                            )
                        } else if let noEff = noVisualEffectStep, !diag.summary.isEmpty {
                            actionRes.agentFeedback = AgentFeedback(
                                severity: "info",
                                trigger: "action_no_visual_change",
                                diagnosis: String(format: "After %@ (visualDiff=%.2f%%), Apple Vision OCR reports: %@", noEff.rawValue, noVisualEffectDiffPct ?? 0, diag.summary),
                                suggestedAction: "Use vision_query(mode: 'ask') if you need more visual detail without taking a full screenshot.",
                                source: "apple-vision-ocr",
                                latencyMs: (reflexMs * 100).rounded() / 100
                            )
                        }
                    }
                    enrichedActionResult = actionRes
                }

                // Tiered fast inline verification (`params.verify`): DOM text first (<1 ms), then negation-safe Apple Vision OCR (~20 ms).
                if hasVerifyPrompt {
                    let verifyRes = await runTieredVerify(
                        assertion: verifyPromptTrimmed,
                        snapshot: bridgeResp.snapshot ?? actionRes.observation,
                        visionParams: VisionQueryParams(
                            mode: "verify",
                            query: verifyPromptTrimmed,
                            profile: resolvedProfile,
                            tabId: resolvedTabId
                        ),
                        inMemoryJPEG: effectiveAfterJPEG,
                        viewportWidth: Double(afterFrame?.viewportWidth ?? Int(actionRes.observation?.pageState?.viewportWidth ?? 1280)),
                        viewportHeight: Double(afterFrame?.viewportHeight ?? Int(actionRes.observation?.pageState?.viewportHeight ?? 800))
                    )
                    if let vr = verifyRes {
                        actionRes.visualVerification = vr
                        if vr.verified == false && actionRes.agentFeedback == nil {
                            actionRes.agentFeedback = AgentFeedback(
                                severity: "warning",
                                trigger: "visual_verify_failed",
                                diagnosis: vr.answer,
                                suggestedAction: "Inspect the local verification result or call vision_query(mode: 'ask') before retrying.",
                                source: vr.backend,
                                latencyMs: vr.latencyMs
                            )
                        }
                        enrichedActionResult = actionRes
                    }
                }
            }

            if !includeActBase64 {
                responseScreenshot?.base64Data = nil
                enrichedActionResult?.screenshot?.base64Data = nil
            }
            if let shot = responseScreenshot {
                enrichedActionResult?.screenshot = shot
                if enrichedActionResult?.observation != nil && enrichedActionResult?.observation?.screenshotPath == nil {
                    enrichedActionResult?.observation?.screenshotPath = shot.path
                }
            }
            let stepCount = enrichedActionResult?.stepResults.count ?? params.steps.count
            let actionSuccess = enrichedActionResult?.success ?? true
            incrementActionCount(by: stepCount)
            let latencyMs = elapsedMs(since: startNs)
            let auditId = appendAudit(
                method: request.method.rawValue,
                targetApp: resolvedLabel,
                summary: "Executed \(stepCount) browser step(s): \(actionSuccess ? "ok" : "failed") · \(AuditRedactor.describeSteps(params.steps))",
                latencyMs: latencyMs,
                success: actionSuccess
            )
            if actionSuccess {
                recordSessionTrace(auditId: auditId, method: .browserAct, steps: params.steps,
                                   results: enrichedActionResult?.stepResults ?? [], profile: resolvedProfile, url: bridgeResp.url)
            }
            let browserFailure = actionSuccess ? nil : ActivityCaption.batchFailure(
                steps: params.steps,
                results: enrichedActionResult?.stepResults ?? [],
                inBrowser: true,
                elementName: { id in (bridgeResp.snapshot ?? enrichedActionResult?.observation)?.elements.first(where: { $0.id == id })?.title }
            )
            emitLiveActivity(LiveActivityItem(
                kind: .actionComplete,
                appName: resolvedLabel,
                windowTitle: bridgeResp.title,
                title: browserFailure?.title
                    ?? "Finished \(stepCount) browser step\(stepCount == 1 ? "" : "s")",
                subtitle: browserFailure.map { $0.reason } ?? bridgeResp.url,
                latencyMs: enrichedActionResult?.totalLatencyMs ?? latencyMs,
                success: actionSuccess,
                isInProgress: false,
                browserTabId: resolvedTabId,
                browserProfile: resolvedProfile
            ))
            return .success(
                id: request.id,
                latencyMs: latencyMs,
                snapshot: bridgeResp.snapshot ?? enrichedActionResult?.observation,
                actionResult: enrichedActionResult,
                screenshot: responseScreenshot,
                browserTabId: bridgeResp.tabId,
                browserUrl: bridgeResp.url,
                browserTitle: bridgeResp.title
            )
        } else {
            let latencyMs = elapsedMs(since: startNs)
            let code = bridgeResp.error?.code ?? "BROWSER_ACT_FAILED"
            let message = bridgeResp.error?.message ?? "Failed to execute browser action"
            appendAudit(method: request.method.rawValue, targetApp: resolvedLabel, summary: message, latencyMs: latencyMs, success: false)
            let failedSteps = bridgeResp.actionResult.map { ActivityCaption.batchFailure(steps: params.steps, results: $0.stepResults, inBrowser: true) }
            emitLiveActivity(LiveActivityItem(
                kind: .actionComplete,
                appName: resolvedLabel,
                title: failedSteps?.title ?? "Couldn't act in Chrome",
                subtitle: ActivityCaption.reason(errorCode: code, message: message, inBrowser: true) ?? failedSteps?.reason ?? message,
                latencyMs: latencyMs,
                success: false,
                isInProgress: false
            ))
            return .failure(id: request.id, code: code, message: message, latencyMs: latencyMs, hint: bridgeResp.error?.hint)
        }
    }

    /// True ONLY when an observation was actually requested and returned with an explicit empty DOM diff.
    /// Prevents false-positive OCR / visual-reflex triggers when `returnObservation == false` or `observationMode == .none`.
    static func isDOMUnchanged(actionResult: BatchActionResult, params: BrowserActParams) -> Bool {
        guard params.returnObservation,
              params.observationMode != ObservationMode.none,
              let diff = actionResult.observation?.diff else {
            return false
        }
        return diff.added.isEmpty && diff.changed.isEmpty && diff.removedIds.isEmpty
    }

    func handleBrowserBatch(_ request: RPCRequest, startNs: UInt64) async -> RPCResponse {
        guard let params = request.browserBatch, !params.urls.isEmpty else {
            let latencyMs = elapsedMs(since: startNs)
            return .failure(id: request.id, code: "INVALID_REQUEST", message: "browser_batch requires a non-empty urls array.", latencyMs: latencyMs)
        }

        if let invalid = BrowserStepValidation.invalidEmulationMessage(params.emulation) {
            return .failure(id: request.id, code: "INVALID_ARGUMENT", message: invalid, latencyMs: elapsedMs(since: startNs))
        }

        let batchMode = (params.mode ?? "observe").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let extractMode = (params.extractMode ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if extractMode == "downloads" {
            return .failure(
                id: request.id,
                code: "INVALID_ARGUMENT",
                message: "Downloads are listed per Chrome profile. Use browser_extract with mode=\"downloads\" instead of browser_batch.",
                latencyMs: elapsedMs(since: startNs)
            )
        }
        let isEvalMode = (batchMode == "extract" && extractMode == "eval")
        let isMutatingBatch = isEvalMode || params.autoDismissOverlays == true || params.emulation != nil

        if let blockReason = killSwitch.isBlocked(forSensitiveAction: isEvalMode, isMutatingAction: isMutatingBatch) {
            return blockedPolicyResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityAppName: "Chrome (\(params.profile ?? "Browser"))",
                activityTitle: "Browser batch blocked",
                reason: blockReason
            )
        }
        if let browserBlocked = chromeBridge.browserRefusalMessage(profile: params.profile, rules: TargetRulesStore.shared.rules) {
            return targetBlockedResponse(
                request: request,
                startNs: startNs,
                targetApp: params.profile ?? "Chrome",
                activityTitle: "Browser batch blocked",
                message: browserBlocked
            )
        }

        if params.emulation != nil, let unsupported = chromeBridge.capabilityRefusal("emulation", profileQuery: params.profile) {
            return .failure(id: request.id, code: "INVALID_ARGUMENT", message: unsupported.error?.message ?? "Emulation is unavailable.")
        }

        let taskId = request.namedTaskId ?? TaskActivityContext.taskId
        let rules = TargetRulesStore.shared.rules
        let profile = params.profile
        let maxElements = params.maxElements
        let autoDismiss = params.autoDismissOverlays
        let batchUsesSiteRules = rules.hasGovernedSiteRules && autoDismiss == true && params.emulation == nil
            && chromeBridge.ensureSiteRulesSynced(profileQuery: profile, rules: rules)
        let deferDismissForSiteRules = rules.hasGovernedSiteRules && autoDismiss == true && params.emulation == nil
            && !batchUsesSiteRules
        let closeAfter = params.closeAfter == true
        let bridge = self.chromeBridge

        var indexedResults: [(Int, BrowserBatchItemResult, Int?)] = []
        indexedResults.reserveCapacity(params.urls.count)

        let maxBatchConcurrency = 3
        let urls = params.urls

        await withTaskGroup(of: (Int, BrowserBatchItemResult, Int?).self) { group in
            var nextIndex = 0

            func enqueueItem(at index: Int) {
                let rawUrl = urls[index]
                group.addTask {
                    let itemStart = DispatchTime.now().uptimeNanoseconds
                    func itemElapsed() -> Double {
                        ((Double(DispatchTime.now().uptimeNanoseconds - itemStart) / 1_000_000.0) * 100).rounded() / 100
                    }

                    let normalizedUrl: String
                    switch NavigationPolicy.validate(rawUrl) {
                    case .success(let valid):
                        normalizedUrl = valid
                    case .failure(let blocked):
                        return (index, BrowserBatchItemResult(
                            url: rawUrl,
                            tabId: nil,
                            success: false,
                            error: "URL_BLOCKED: \(blocked.message)",
                            latencyMs: itemElapsed()
                        ), nil)
                    }

                    if rules.blocksURL(normalizedUrl) {
                        let msg = TargetRules.blockedSiteMessage(host: TargetRules.host(ofURL: normalizedUrl))
                        return (index, BrowserBatchItemResult(
                            url: normalizedUrl,
                            tabId: nil,
                            success: false,
                            error: "\(TargetRules.errorCode): \(msg)",
                            latencyMs: itemElapsed()
                        ), nil)
                    }

                    let openParams = BrowserOpenParams(
                        url: normalizedUrl,
                        profile: profile,
                        newTab: true,
                        stream: false,
                        taskId: taskId,
                        autoDismissOverlays: deferDismissForSiteRules ? nil : autoDismiss,
                        observationMode: (batchMode == "extract" && !deferDismissForSiteRules && autoDismiss != true) ? ObservationMode.none : nil,
                        emulation: params.emulation
                    )
                    let openResp: ChromeExtensionBridge.BridgeResponse
                    if params.emulation != nil {
                        let openRequest = RPCRequest(id: request.id, method: .browserOpen, browserOpen: openParams,
                                                     taskId: taskId, agent: request.agent ?? TaskActivityContext.agentName)
                        let result = await self.handleBrowserOpen(openRequest, startNs: itemStart, recordOwnership: !closeAfter)
                        openResp = .init(ok: result.ok, tabId: result.browserTabId, profileName: profile,
                                         url: result.browserUrl, title: result.browserTitle, snapshot: result.snapshot, error: result.error)
                    } else {
                        openResp = await self.openBrowserTab(openParams, taskId: taskId, recordOwnership: !closeAfter)
                    }
                    guard openResp.ok, let openedTabId = openResp.tabId else {
                        let code = openResp.error?.code ?? "BROWSER_OPEN_FAILED"
                        let message = openResp.error?.message ?? "Failed to open URL"
                        return (index, BrowserBatchItemResult(
                            url: normalizedUrl,
                            tabId: openResp.tabId,
                            success: false,
                            error: "\(code): \(message)",
                            latencyMs: itemElapsed()
                        ), openResp.tabId)
                    }

                    let resolvedProf = openResp.profileName ?? profile
                    var effectiveSnapshot = openResp.snapshot

                    // When governed site rules are active, dismiss overlays only after the landed redirect URL passed TargetRules as .allow.
                    if deferDismissForSiteRules,
                       openResp.restricted != true,
                       rules.effectiveSitePolicy(url: openResp.url ?? normalizedUrl) == .allow,
                       let ov = openResp.snapshot?.pageState?.blockingOverlay {
                        var dismissStep: ActionStep?
                        if let closeId = ov.closeElementId, !closeId.isEmpty {
                            dismissStep = ActionStep(action: .click, elementId: closeId, optional: true)
                        } else if let cx = ov.closeX, let cy = ov.closeY, cx.isFinite, cy.isFinite {
                            dismissStep = ActionStep(action: .click, x: cx, y: cy, optional: true)
                        }
                        if let step = dismissStep {
                            let dismissResp = await bridge.act(BrowserActParams(
                                profile: resolvedProf,
                                tabId: openedTabId,
                                steps: [step],
                                returnObservation: batchMode != "extract"
                            ))
                            if dismissResp.ok, let refreshed = dismissResp.snapshot ?? dismissResp.actionResult?.observation {
                                effectiveSnapshot = refreshed
                            }
                        }
                    }

                    if batchMode == "extract" {
                        let extParams = BrowserExtractParams(
                            profile: resolvedProf,
                            tabId: openedTabId,
                            mode: extractMode
                        )
                        if isEvalMode, rules.effectiveSitePolicy(url: openResp.url ?? normalizedUrl) == .ask {
                            let itemExtractReq = RPCRequest(
                                id: request.id,
                                method: .browserExtract,
                                browserExtract: extParams,
                                taskId: taskId,
                                agent: request.agent
                            )
                            if let refusal = await self.approvalRefusal(for: itemExtractReq, startNs: itemStart) {
                                let code = refusal.error?.code ?? "APPROVAL_DENIED"
                                let msg = refusal.error?.message ?? "Approval refused"
                                return (index, BrowserBatchItemResult(
                                    url: openResp.url ?? normalizedUrl,
                                    tabId: openedTabId,
                                    success: false,
                                    error: "\(code): \(msg)",
                                    latencyMs: itemElapsed()
                                ), openedTabId)
                            }
                        }
                        let extResp = await bridge.extract(extParams)
                        if extResp.ok {
                            return (index, BrowserBatchItemResult(
                                url: openResp.url ?? normalizedUrl,
                                tabId: openedTabId,
                                success: true,
                                extract: extResp.extractResult,
                                latencyMs: itemElapsed()
                            ), openedTabId)
                        } else {
                            let code = extResp.error?.code ?? "BROWSER_EXTRACT_FAILED"
                            let msg = extResp.error?.message ?? "Failed to extract page"
                            return (index, BrowserBatchItemResult(
                                url: openResp.url ?? normalizedUrl,
                                tabId: openedTabId,
                                success: false,
                                error: "\(code): \(msg)",
                                latencyMs: itemElapsed()
                            ), openedTabId)
                        }
                    } else {
                        var snap = effectiveSnapshot
                        if snap == nil {
                            let obsResp = await bridge.observe(BrowserObserveParams(
                                profile: resolvedProf,
                                tabId: openedTabId,
                                maxElements: maxElements
                            ))
                            if !obsResp.ok {
                                let code = obsResp.error?.code ?? "BROWSER_OBSERVE_FAILED"
                                let msg = obsResp.error?.message ?? "Failed to observe page"
                                return (index, BrowserBatchItemResult(
                                    url: openResp.url ?? normalizedUrl,
                                    tabId: openedTabId,
                                    success: false,
                                    error: "\(code): \(msg)",
                                    latencyMs: itemElapsed()
                                ), openedTabId)
                            }
                            snap = obsResp.snapshot
                        }
                        return (index, BrowserBatchItemResult(
                            url: openResp.url ?? normalizedUrl,
                            tabId: openedTabId,
                            success: true,
                            snapshot: snap,
                            latencyMs: itemElapsed()
                        ), openedTabId)
                    }
                }
            }

            let initialCount = min(maxBatchConcurrency, urls.count)
            while nextIndex < initialCount {
                enqueueItem(at: nextIndex)
                nextIndex += 1
            }

            for await item in group {
                indexedResults.append(item)
                if nextIndex < urls.count {
                    enqueueItem(at: nextIndex)
                    nextIndex += 1
                }
            }
        }

        indexedResults.sort { $0.0 < $1.0 }
        let items = indexedResults.map(\.1)
        let openedTabIds = indexedResults.compactMap(\.2)
        if closeAfter, !openedTabIds.isEmpty {
            _ = await chromeBridge.closeOwnedTabs(profile: profile, keepTabIds: [], closeTabIds: openedTabIds)
            for tid in openedTabIds {
                taskTabs.forgetTab(tid)
            }
        }

        let latencyMs = elapsedMs(since: startNs)
        let okCount = items.filter(\.success).count
        let batchResult = BrowserBatchResult(results: items, totalLatencyMs: (latencyMs * 100).rounded() / 100)
        appendAudit(
            method: request.method.rawValue,
            targetApp: "Chrome (\(params.profile ?? "Browser"))",
            summary: "Batch \(batchMode) \(okCount)/\(items.count) URL(s)",
            latencyMs: latencyMs,
            success: okCount == items.count
        )
        return .success(id: request.id, latencyMs: latencyMs, browserBatchResult: batchResult)
    }

    /// Keep the open pending until its ownership is visible to a concurrent cleanup or reconnect.
    private func openBrowserTab(
        _ params: BrowserOpenParams,
        taskId: String?,
        recordOwnership: Bool = true,
        verifiedDecision: ChromeExtensionBridge.GovernedSiteDecision? = nil
    ) async -> ChromeExtensionBridge.BridgeResponse {
        let createdFallback = params.tabId == nil && (params.newTab != false || params.newWindow == true)
        taskTabs.beginBrowserOpen()
        defer { taskTabs.endBrowserOpen() }
        let reuseTask = params.reuseTaskTab == true && params.tabId == nil && params.newTab == nil
            && params.newWindow != true && params.emulation == nil ? params.taskId : nil
        let reuseTarget: (sessionId: String, tab: TaskTabRegistry.WorkTab)? = reuseTask.flatMap { id in
            guard let session = chromeBridge.handoffSession(profileQuery: params.profile),
                  let tab = taskTabs.workTab(for: id, profileKey: session.instanceId),
                  TargetRulesStore.shared.rules.effectiveSitePolicy(url: tab.url) == .allow,
                  targetReservations.activeReservations.isEmpty else { return nil }
            return (session.id, tab)
        }
        let response = await chromeBridge.open(
            params,
            workTab: reuseTarget?.tab,
            targetSessionId: reuseTarget?.sessionId,
            taskGroup: taskTabs.browserGroup(for: taskId),
            verifiedDecision: verifiedDecision
        )
        let didCreateTab = response.createdTab ?? (response.ok && createdFallback)
        if recordOwnership, didCreateTab, let tabId = response.tabId {
            taskTabs.recordOpenedTab(tabId, taskId: taskId, profile: response.ownershipKey ?? response.profileName ?? params.profile)
        }
        if recordOwnership, response.ok, let reuseTask, let tabId = response.tabId,
           let profileKey = response.ownershipKey, let url = response.url, !url.isEmpty {
            taskTabs.recordWorkTab(.init(tabId: tabId, url: url), taskId: reuseTask, profileKey: profileKey)
        }
        return response
    }

    /// Closes the Chrome tabs UseMac opened during the task once the completion animation has played, so the
    /// user's tab strip does not fill up with agent tabs. The extension never closes tabs the user had open,
    /// the tab the user is looking at, or tabs with a running download.
    func scheduleOwnedTabCleanup(profile: String?, keepTabIds: [Int], closeTabIds: [Int]? = nil) {
        let profiles: [String?] = {
            if let profile, !profile.isEmpty { return [profile] }
            let connected = chromeBridge.connectedProfiles().map(\.profileName)
            return connected.isEmpty ? [] : connected.map { Optional($0) }
        }()
        guard !profiles.isEmpty else { return }
        let delayNs = self.ownedTabCleanupDelayNs
        Task { [chromeBridge, taskTabs, targetReservations] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            if closeTabIds == nil {
                for _ in 0..<15 {
                    guard taskTabs.hasPendingBrowserOpen else { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard !taskTabs.hasPendingBrowserOpen else { return }
            }
            for name in profiles {
                // The previous profile's response could have taken long enough for a new open to start.
                if closeTabIds == nil && taskTabs.hasPendingBrowserOpen { return }
                let handoffTabs = targetReservations.activeReservations.compactMap { reservation -> Int? in
                    guard case .browser(_, let tabId) = reservation.primaryKey else { return nil }
                    return tabId
                }
                let keep = Set(keepTabIds).union(taskTabs.protectedTabIds()).union(handoffTabs).sorted()
                _ = await chromeBridge.closeOwnedTabs(profile: name, keepTabIds: keep, closeTabIds: closeTabIds)
            }
        }
    }
}

extension UseMacEngineService {
    /// Runs a background browser request under `BrowserFocusGuard`. When a page brought the browser to the front and
    /// UseMac put the user's app back, the agent reads it in the result.
    func guardingBrowserFocus(_ request: RPCRequest, _ body: () async -> RPCResponse) async -> RPCResponse {
        let token = browserFocusGuard.begin(taskId: request.namedTaskId ?? TaskActivityContext.taskId, agent: request.agent ?? TaskActivityContext.agentName)
        var response = await body()
        let restores = browserFocusGuard.end(token)
        guard let last = restores.last, var result = response.actionResult, result.agentFeedback == nil else { return response }
        result.agentFeedback = AgentFeedback(
            severity: "info",
            trigger: "focus_restored",
            diagnosis: "\(last.browserName) came to the front during this background step (the page or another extension "
                + "asked for it). UseMac put \(last.restoredAppName) back in front and put back the tab the user was on.",
            suggestedAction: "Nothing to do: keep working by tabId. If the page only works while it is the visible tab, "
                + "ask the user before using browser_open with activate: true.",
            source: "focus-guard"
        )
        response.actionResult = result
        return response
    }

    func browserFocusRestored(_ restoration: BrowserFocusRestoration) {
        if restoration.succeeded { chromeBridge.restoreTabsAfterFocusGuard() }
        appendAudit(
            method: "focus_guard",
            targetApp: restoration.browserName,
            summary: restoration.succeeded
                ? "\(restoration.browserName) came to the front during background browser work; returned focus to \(restoration.restoredAppName)"
                : "\(restoration.browserName) came to the front during background browser work; macOS kept it in front",
            latencyMs: 0,
            success: restoration.succeeded,
            taskId: restoration.taskId,
            agent: restoration.agent
        )
    }
}
