import AppKit
import Combine
import CoreImage
import Foundation
import ImageIO
import IOSurface
import SwiftUI
import UseMacProtocol
import UseMacEngine
import UseMacIPC

extension AppState {
    // MARK: - Live Activity Stream Handling

    static func renewsIdleTimeout(_ kind: LiveActivityKind) -> Bool {
        switch kind {
        case .taskStart, .actionStart, .actionStep, .actionComplete, .observe, .screenshot:
            return true
        case .taskComplete, .highlight, .policyOrSafety:
            return false
        }
    }

    func handleLiveActivity(_ item: LiveActivityItem) {
        liveActivities.append(item)
        if liveActivities.count > 80 {
            liveActivities.removeFirst(liveActivities.count - 80)
        }
        let canAct = !engine.isKillSwitchTripped() && status.policy != .paused
        let isChromeBridgeActivity = item.browserTabId != nil || item.browserProfile != nil
            || (item.appPid == nil && (item.bundleId == "com.google.Chrome" || item.appName?.hasPrefix("Chrome (") == true))
        let resolvedTarget = resolveTargetApp(from: item)
        let cardAppDescriptor = !isChromeBridgeActivity && (resolvedTarget?.pid ?? 0) > 0 ? resolvedTarget : nil
        let nativeCardId = cardAppDescriptor.map {
            RestrictedWindowIndicator.nativeCardId(pid: $0.pid, windowId: $0.windowId, taskId: item.taskId)
        }
        updateRestrictedWindowOverlay(
            for: item, app: cardAppDescriptor, isChromeBridgeActivity: isChromeBridgeActivity, canAct: canAct
        )

        // Golden rule: the preview only shows UseMac's tabs and apps an agent named. Work on a guessed target (no app
        // named, so the app in front, usually the user's own) stays in the activity log and never reaches it.
        guard PreviewDeckFocus.previewShows(targetGuessed: item.targetGuessed == true) else { return }
        if Self.renewsIdleTimeout(item.kind) && canAct {
            isAgentBusy = true
            if item.kind == .taskStart {
                dismissedDuringActiveRun = false
                lastUserDismissDate = nil
            }
            hudAutoHideTask?.cancel()
            hudAutoHideTask = nil
            scheduleTaskIdleSettle(
                hasExplicitTask: item.taskId != nil || hudDeck.contains { $0.taskId != nil && $0.isBusy }
            )
            pulseActivityIndicator()
        }

        // A profile-wide observation isn't another browser tab. Show its caption on the task's existing card,
        // if there is one, without creating a placeholder, starting the HUD, or moving a card to the front.
        if let observation = PreviewDeckFocus.ProfileObservation(item) {
            if let index = hudDeck.firstIndex(where: { card in
                card.isBrowser && !card.isCompleted && observation.matchesCard(
                    tabId: card.browserTabId, profile: card.browserProfile, taskId: card.taskId
                )
            }) {
                let card = hudDeck[index]
                upsertHUDCard(
                    id: card.id,
                    isBrowser: true,
                    isBusy: canAct,
                    caption: item,
                    agentName: item.agentName,
                    promote: false
                )
                if index == 0 {
                    hasCompletedHUDAction = false
                    latestCaptionItem = item
                    scheduleCaptionClearIfIdle()
                }
            }
            return
        }

        // Another agent's work on a card that is not in front updates that card only: it must not put its caption,
        // cursor or stream target on the large preview of the card the user is watching.
        let isBackgroundActivity: Bool
        if let front = hudDeck.first, !front.isBrowser,
           let app = cardAppDescriptor, front.appDescriptor?.pid == app.pid {
            isBackgroundActivity = front.id != nativeCardId
        } else {
            isBackgroundActivity = PreviewDeckFocus.isBackgroundActivity(
                front: deckFront,
                tabId: item.browserTabId,
                appPid: item.appPid,
                isChromiumApp: resolvedTarget.map(Self.isChromium) ?? false
            )
        }

        switch item.kind {
        case .taskStart, .actionStart, .actionStep, .actionComplete, .observe, .screenshot:
            if canAct && !isBackgroundActivity {
                hasCompletedHUDAction = false
            }
        case .taskComplete:
            break
        case .policyOrSafety:
            if !canAct || (!item.success && !hudDeck.contains(where: \.isBusy)) {
                taskIdleSettleTask?.cancel()
                taskIdleSettleTask = nil
                isAgentBusy = false
                hasCompletedHUDAction = false
                clearActivityIndicator()
            }
        case .highlight:
            if canAct {
                pulseActivityIndicator()
            }
        }

        if !isBackgroundActivity {
            latestCaptionItem = item
            scheduleCaptionClearIfIdle()
        }

        let friendlyLabel = friendlyActionLabel(for: item)
        if isBackgroundActivity {
            // The virtual cursor and click pulse belong to the front card's agent.
        } else if let frame = item.elementFrame {
            let targetPoint = CGPoint(x: frame.centerX, y: frame.centerY)
            if virtualAgentPoint == nil, let bounds = item.windowBounds ?? activeTargetApp?.windowBounds {
                virtualAgentPoint = CGPoint(x: bounds.centerX, y: bounds.centerY)
                virtualAgentLabel = friendlyLabel
                virtualAgentMoveTask?.cancel()
                virtualAgentMoveTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 24_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.virtualAgentPoint = targetPoint
                }
            } else {
                virtualAgentMoveTask?.cancel()
                virtualAgentPoint = targetPoint
                virtualAgentLabel = friendlyLabel
            }
            scheduleVirtualAgentFade()
        } else if item.kind == .actionComplete && virtualAgentPoint != nil {
            scheduleVirtualAgentFade(delaySeconds: 1.15)
        } else if (item.kind == .observe || item.kind == .screenshot || item.kind == .taskComplete) && virtualAgentPoint != nil {
            clearVirtualPointerSmoothly()
        }

        if !isBackgroundActivity && item.kind == .actionStep && shouldEmitClickPulse(for: item) {
            virtualClickPulseId = UUID()
        }

        var cardId: String?
        var cardProfile = item.browserProfile
        let previousFrontId = hudDeck.first?.id

        if isChromeBridgeActivity {
            let rawProfile = cardProfile ?? item.appName?
                .replacingOccurrences(of: "Chrome (", with: "")
                .replacingOccurrences(of: ")", with: "") ?? connectedBrowserProfiles.first?.profileName ?? "Chrome"
            let prof = resolvedBrowserProfile(rawProfile)
            cardProfile = prof
            cardId = browserCardIdForTab(item.browserTabId) ?? Self.browserCardId(profile: prof, tabId: item.browserTabId)
        } else if let app = cardAppDescriptor {
            cardId = nativeCardId
            if item.kind != .taskComplete {
                hudDeck.removeAll { card in
                    guard !card.isWaitingForHuman, card.taskId == item.taskId else { return false }
                    if card.isBrowser {
                        // A generic task_start may have created a placeholder before naming a native target.
                        return card.browserTabId == nil && card.previewImage == nil
                    }
                    // Once this task names an exact window, its old app-level card no longer has a target.
                    return app.windowId != nil && card.appDescriptor?.pid == app.pid
                        && card.appDescriptor?.windowId == nil
                }
            }
        }
        // Otherwise the activity names no app (a task_start without one, a vision query, a resume): it must not
        // pick whatever app is in front as the target, or the preview would show the user's own screen.

        // Native work in Chrome on one of the user's own tabs (not a UseMac tab): no card and no preview.
        // The answer is cached per window; until the first check returns, treat the window as the user's.
        var suppressNativeChromePreview = false
        if !isChromeBridgeActivity, let app = cardAppDescriptor, Self.isChromium(app),
           !connectedBrowserProfiles.isEmpty, hudStreamMode == .autoWindow,
           item.kind != .taskComplete {
            if chromeWindowShowsUsemacTab(app) != true {
                cardId = nil
                suppressNativeChromePreview = true
            } else if let tabCard = browserCard(shownIn: app) {
                // Native work in a window that shows a UseMac tab is that tab's work: reuse its card instead of
                // adding a second, imageless "Google Chrome" card for the same page.
                cardId = tabCard.id
            }
            if cardId != nativeCardId {
                hudDeck.removeAll { card in
                    guard !card.isWaitingForHuman, !card.isBrowser, let target = card.appDescriptor, target.pid == app.pid else { return false }
                    return app.windowId == nil || target.windowId == nil || target.windowId == app.windowId
                }
            }
        }
        if hudDeck.first?.id != previousFrontId {
            syncFrontCardToUI()
        }
        if suppressNativeChromePreview, hudDeck.isEmpty, let app = cardAppDescriptor {
            activeTargetApp = app
            syncLiveStream()
        }

        if item.kind == .taskComplete, let finishedTabs = item.taskTabIds.map(Set.init) {
            // UseMac knows which task finished: only its tabs' cards (and a native app it named) are done. The cards of
            // other agents' running tasks stay as they are.
            let finishedAt = Date()
            for idx in hudDeck.indices {
                let card = hudDeck[idx]
                if let finishedTask = item.taskId, let cardTask = card.taskId {
                    guard finishedTask == cardTask else { continue }
                    markHUDCardCompleted(at: idx, with: item, finishedAt: finishedAt)
                    continue
                }
                let isFinishedTasks = PreviewCardLifecycle.taskCompleteFinishes(
                    isBrowser: card.isBrowser,
                    browserTabId: card.browserTabId,
                    appPid: card.appDescriptor?.pid,
                    finishedTabIds: finishedTabs,
                    finishedTabId: item.browserTabId,
                    finishedAppPid: item.appPid,
                    finishedAppPids: item.taskAppPids.map(Set.init)
                )
                if isFinishedTasks {
                    markHUDCardCompleted(at: idx, with: item, finishedAt: finishedAt)
                }
            }
        } else if item.kind == .taskComplete {
            let finishedAt = Date()
            var matchedAny = false
            for idx in hudDeck.indices {
                if let finishedTask = item.taskId, let cardTask = hudDeck[idx].taskId {
                    guard finishedTask == cardTask else { continue }
                    markHUDCardCompleted(at: idx, with: item, finishedAt: finishedAt)
                    matchedAny = true
                    continue
                }
                let matchBrowser: Bool = {
                    guard hudDeck[idx].isBrowser else { return false }
                    if let targetTab = item.browserTabId, hudDeck[idx].browserTabId != targetTab {
                        return false
                    }
                    if let targetProf = item.browserProfile, !targetProf.isEmpty,
                       hudDeck[idx].browserProfile?.caseInsensitiveCompare(targetProf) != .orderedSame {
                        return false
                    }
                    return true
                }()
                let matchNative: Bool = {
                    guard !hudDeck[idx].isBrowser else { return false }
                    if let pid = item.appPid, hudDeck[idx].appDescriptor?.pid == pid {
                        return true
                    }
                    return item.browserProfile == nil && item.browserTabId == nil
                }()
                if matchBrowser || matchNative || (item.browserTabId == nil && item.appPid == nil && idx == 0) {
                    markHUDCardCompleted(at: idx, with: item, finishedAt: finishedAt)
                    matchedAny = true
                }
            }
            if !matchedAny, let front = hudDeck.first, item.taskId == nil || front.taskId == nil {
                markHUDCardCompleted(at: 0, with: item, finishedAt: finishedAt)
            }
        } else if let cardId {
            let busyState: Bool? = {
                switch item.kind {
                case .taskStart, .actionStart, .actionStep, .actionComplete, .observe, .screenshot:
                    return !engine.isKillSwitchTripped() && status.policy != .paused
                case .taskComplete, .policyOrSafety:
                    return false
                case .highlight:
                    return nil
                }
            }()
            let completedState: Bool? = {
                switch item.kind {
                case .taskStart, .actionStart, .actionStep, .actionComplete, .observe, .screenshot, .policyOrSafety:
                    return false
                case .taskComplete:
                    return item.success && !engine.isKillSwitchTripped()
                case .highlight:
                    return nil
                }
            }()
            let shouldPromote: Bool = {
                switch item.kind {
                case .taskStart, .actionStart, .actionStep, .observe, .screenshot:
                    return true
                case .actionComplete, .taskComplete, .highlight, .policyOrSafety:
                    return false
                }
            }()
            let cardTitle: String? = {
                if let wt = item.windowTitle, !wt.isEmpty { return wt }
                return cardAppDescriptor?.name ?? item.appName
            }()
            let cardUrl: String? = {
                guard isChromeBridgeActivity, let sub = item.subtitle,
                      sub.hasPrefix("http://") || sub.hasPrefix("https://") else {
                    return nil
                }
                return sub
            }()
            // A step on a tab with no card yet adds nothing: the tab's card comes with its first real frame. Otherwise
            // a step on a closed tab (or one that is not UseMac's) left an empty globe card and reopened the preview.
            let cardExists = hudDeck.contains(where: { $0.id == cardId })
            guard cardExists || PreviewDeckFocus.activityAddsCard(
                isBrowser: isChromeBridgeActivity,
                namesTab: item.browserTabId != nil,
                success: item.success
            ) else {
                // A frame can precede the engine's observation/step. Reuse that real frame once
                // the named tab has live activity instead of constructing an empty card.
                if canAct, Self.renewsIdleTimeout(item.kind), let tabId = item.browserTabId, let profile = cardProfile {
                    if let index = pendingBrowserFramePlaceholder(profile: profile, activity: item) {
                        upsertHUDCard(
                            id: hudDeck[index].id, isBrowser: true, caption: item,
                            agentName: item.agentName, promote: false
                        )
                    }
                    let isStreaming = engine.chromeBridge.connectedProfiles().contains {
                        $0.streamingTabId == tabId && $0.profileName.caseInsensitiveCompare(profile) == .orderedSame
                    }
                    if isStreaming, let frame = engine.chromeBridge.latestFrame(profileQuery: profile, tabId: tabId),
                       frame.tabId == tabId, frame.profileName.caseInsensitiveCompare(profile) == .orderedSame {
                        decodeBrowserFrame(
                            tabId: tabId, jpegData: frame.jpegData, width: frame.viewportWidth,
                            height: frame.viewportHeight, profileName: frame.profileName, title: frame.title
                        )
                    }
                }
                return
            }
            upsertHUDCard(
                id: cardId,
                isBrowser: isChromeBridgeActivity,
                browserProfile: cardProfile,
                browserTabId: item.browserTabId,
                browserUrl: cardUrl,
                appDescriptor: cardAppDescriptor,
                title: cardTitle,
                isBusy: busyState,
                isCompleted: completedState,
                caption: item,
                taskId: item.taskId,
                agentName: item.agentName,
                isStep: [.actionStart, .actionStep, .observe, .screenshot].contains(item.kind),
                promote: shouldPromote
            )
            if hudDeck.first?.id == cardId {
                syncFrontCardToUI()
            }
            deckCardDidRecordActivity(cardId: cardId)
        }

        if item.kind == .taskComplete {
            syncFrontCardToUI()
            if hudDeck.isEmpty {
                hasCompletedHUDAction = item.success && !engine.isKillSwitchTripped()
            }
            if isAgentBusy {
                scheduleTaskIdleSettle(hasExplicitTask: hudDeck.contains { $0.taskId != nil && $0.isBusy })
            } else {
                taskIdleSettleTask?.cancel()
                taskIdleSettleTask = nil
                scheduleCaptionClearIfIdle(delaySeconds: Self.activityIndicatorHoldSeconds)
            }
            pulseActivityIndicator()
            if item.success && !engine.isKillSwitchTripped() {
                // Keep the final menu-bar pulse visible even when the preview's check would close sooner.
                scheduleCompletionAutoClose(delaySeconds: isAgentBusy ? 1.85 : Self.activityIndicatorHoldSeconds)
            }
        }

        let hasStreamTarget = (pairedApp != nil || activeTargetApp != nil || hudStreamMode == .fullDisplay || isBrowserStreamActive || showingFrozenBrowserFrame || !hudDeck.isEmpty)
        if autoShowHUDOnActivity && !isHUDVisible && hasStreamTarget && !suppressNativeChromePreview && !engine.isKillSwitchTripped() && status.policy != .paused {
            let recentlyDismissed = lastUserDismissDate.map { Date().timeIntervalSince($0) < 4.0 } ?? false
            switch item.kind {
            case .taskStart:
                showHUD(manual: false)
            case .observe, .actionStart, .screenshot:
                if !recentlyDismissed {
                    showHUD(manual: false)
                }
            case .actionStep, .actionComplete, .taskComplete:
                if !dismissedDuringActiveRun && !recentlyDismissed {
                    showHUD(manual: false)
                }
            case .highlight, .policyOrSafety:
                break
            }
        }

        if item.kind == .taskComplete {
            dismissedDuringActiveRun = false
        }
    }

    private func markHUDCardCompleted(at index: Int, with item: LiveActivityItem, finishedAt: Date) {
        guard !hudDeck[index].isWaitingForHuman else { return }
        var card = hudDeck[index]
        card.isBusy = false
        card.isCompleted = item.success && !engine.isKillSwitchTripped()
        card.lastActivityDate = finishedAt
        card.caption = item
        card.agentName = card.agentName ?? item.agentName
        hudDeck[index] = card
    }

    private func friendlyActionLabel(for item: LiveActivityItem) -> String? {
        let title = item.title
        if title.hasPrefix("Double-clicked") { return String(localized: "Double-clicking") }
        if title.hasPrefix("Right-clicked") { return String(localized: "Right-clicking") }
        if title.hasPrefix("Clicked") { return String(localized: "Clicking") }
        if title.hasPrefix("Set ") || title.hasPrefix("Typed") { return String(localized: "Typing…") }
        if title.hasPrefix("Pressed") { return String(localized: "Pressing key") }
        if title.hasPrefix("Scrolled") { return String(localized: "Scrolling") }
        if title.hasPrefix("Focused") { return String(localized: "Focusing") }
        if item.kind == .observe { return String(localized: "Observing") }
        if item.kind == .highlight { return String(localized: "Inspecting") }
        return nil
    }

    func friendlyCursorLabel(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("@") else { return nil }
        let lower = trimmed.lowercased()
        if lower.contains("double") { return String(localized: "Double-clicking") }
        if lower.contains("right") { return String(localized: "Right-clicking") }
        if lower.contains("click") { return String(localized: "Clicking") }
        if lower.contains("type") || lower.contains("set") { return String(localized: "Typing…") }
        if lower.contains("scroll") { return String(localized: "Scrolling") }
        return trimmed
    }

    private func scheduleHUDAutoHide(delayNanoseconds: UInt64 = 4_000_000_000) {
        hudAutoHideTask?.cancel()
        guard !isHandoffPreviewPrivate, !chromeRecorderState.isRecording, isHUDVisible, !isAgentBusy, !isHUDManuallyPinned else { return }
        hudAutoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled, let self else { return }
            if !self.isAgentBusy && !self.isHUDManuallyPinned && self.isHUDVisible && !self.status.killSwitchTripped {
                self.hideHUD(userInitiated: false)
            }
        }
    }

    private func shouldEmitClickPulse(for item: LiveActivityItem) -> Bool {
        let prefixes = ["Clicked", "Double-clicked", "Right-clicked", "Set ", "Typed "]
        return prefixes.contains(where: { item.title.hasPrefix($0) })
    }

    private static let activityIndicatorHoldSeconds: TimeInterval = 2.5

    private func pulseActivityIndicator() {
        activityIndicatorHoldTask?.cancel()
        isActivityIndicatorLit = true
        guard !isAgentBusy else { return }
        activityIndicatorHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.activityIndicatorHoldSeconds))
            guard !Task.isCancelled, let self else { return }
            if !self.isAgentBusy {
                self.isActivityIndicatorLit = false
            }
        }
    }

    func clearActivityIndicator() {
        activityIndicatorHoldTask?.cancel()
        activityIndicatorHoldTask = nil
        isActivityIndicatorLit = false
    }

    func scheduleCaptionClearIfIdle(delaySeconds: TimeInterval = 2) {
        captionClearTask?.cancel()
        guard !isAgentBusy, let currentId = latestCaptionItem?.id else { return }
        captionClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            if !self.isAgentBusy && self.latestCaptionItem?.id == currentId {
                self.latestCaptionItem = nil
            }
        }
    }

    private func clearVirtualPointerSmoothly() {
        virtualAgentFadeTask?.cancel()
        virtualAgentFadeTask = nil
        virtualAgentMoveTask?.cancel()
        virtualAgentMoveTask = nil
        withAnimation(.easeOut(duration: 0.25)) {
            self.virtualAgentPoint = nil
            self.virtualAgentLabel = nil
            for idx in self.hudDeck.indices {
                self.hudDeck[idx].cursorPoint = nil
                self.hudDeck[idx].cursorLabel = nil
            }
        }
    }

    func scheduleVirtualAgentFade(delaySeconds: Double = 1.65) {
        virtualAgentFadeTask?.cancel()
        virtualAgentFadeTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.25, delaySeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            self.clearVirtualPointerSmoothly()
        }
    }

    private func resolveTargetApp(from item: LiveActivityItem) -> AppDescriptor? {
        if let pid = item.appPid,
           let matched = runningApps.first(where: { $0.pid == pid }) {
            return AppDescriptor(
                pid: matched.pid,
                name: item.appName ?? matched.name,
                bundleId: item.bundleId ?? matched.bundleId,
                isActive: matched.isActive,
                isHidden: matched.isHidden,
                windowTitle: item.windowTitle ?? matched.windowTitle,
                windowBounds: item.windowBounds ?? matched.windowBounds,
                windowId: item.windowId
            )
        }

        guard let appName = item.appName, !appName.isEmpty else {
            return nil
        }

        return AppDescriptor(
            pid: item.appPid ?? 0,
            name: appName,
            bundleId: item.bundleId,
            isActive: true,
            isHidden: false,
            windowTitle: item.windowTitle,
            windowBounds: item.windowBounds,
            windowId: item.windowId
        )
    }
}
