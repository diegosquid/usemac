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
        // Browser cards come exclusively from the bridge's current operation and verified frame.
        if isChromeBridgeActivity, item.kind != .taskComplete, item.kind != .policyOrSafety {
            if item.kind == .taskStart {
                dismissedDuringActiveRun = false
                lastUserDismissDate = nil
            }
            return
        }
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

        if !isBackgroundActivity && hudDeck.first?.browserOperation == nil {
            latestCaptionItem = item
            scheduleCaptionClearIfIdle()
        }

        if isBackgroundActivity {
            // The virtual cursor and click pulse belong to the front card's agent.
        } else if let frame = item.elementFrame {
            let targetPoint = CGPoint(x: frame.centerX, y: frame.centerY)
            if virtualAgentPoint == nil, let bounds = item.windowBounds ?? activeTargetApp?.windowBounds {
                virtualAgentPoint = CGPoint(x: bounds.centerX, y: bounds.centerY)
                virtualAgentMoveTask?.cancel()
                virtualAgentMoveTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 24_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.virtualAgentPoint = targetPoint
                }
            } else {
                virtualAgentMoveTask?.cancel()
                virtualAgentPoint = targetPoint
            }
            scheduleVirtualAgentFade()
        } else if item.kind == .actionComplete && virtualAgentPoint != nil {
            scheduleVirtualAgentFade(delaySeconds: 1.15)
        } else if (item.kind == .observe || item.kind == .screenshot || item.kind == .taskComplete) && virtualAgentPoint != nil {
            clearVirtualPointerSmoothly()
        }

        var cardId: String?
        let previousFrontId = hudDeck.first?.id
        if let app = cardAppDescriptor {
            cardId = nativeCardId
            if item.kind != .taskComplete, app.windowId != nil {
                hudDeck.removeAll { card in
                    !card.isWaitingForHuman && !card.isBrowser && card.taskId == item.taskId
                        && card.appDescriptor?.pid == app.pid && card.appDescriptor?.windowId == nil
                }
            }
        }
        // Otherwise the activity names no app (a task_start without one, a vision query, a resume): it must not
        // pick whatever app is in front as the target, or the preview would show the user's own screen.

        // Connected Chromium browsers get live cards through the extension's exact tab identity.
        var suppressNativeChromePreview = false
        if !isChromeBridgeActivity, let app = cardAppDescriptor, Self.isChromium(app),
           !connectedBrowserProfiles.isEmpty, hudStreamMode == .autoWindow,
           item.kind != .taskComplete {
            cardId = nil
            suppressNativeChromePreview = true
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
            let cardTitle: String? = {
                if let wt = item.windowTitle, !wt.isEmpty { return wt }
                return cardAppDescriptor?.name ?? item.appName
            }()
            upsertHUDCard(
                id: cardId,
                isBrowser: false,
                appDescriptor: cardAppDescriptor,
                title: cardTitle,
                isBusy: busyState,
                isCompleted: completedState,
                caption: item,
                taskId: item.taskId,
                agentName: item.agentName
            )
            if hudDeck.first?.id == cardId {
                syncFrontCardToUI()
            }
            deckCardDidRecordActivity(cardId: cardId)
        }

        if item.kind == .taskComplete {
            if hudDeck.contains(where: { $0.browserOperation != nil }) {
                reconcileBrowserPreview()
            }
            syncFrontCardToUI()
            if hudDeck.isEmpty {
                hasCompletedHUDAction = item.success && !engine.isKillSwitchTripped()
            }
            if isAgentBusy {
                scheduleTaskIdleSettle(hasExplicitTask: hudDeck.contains { !$0.isBrowser && $0.taskId != nil && $0.isBusy })
            } else {
                taskIdleSettleTask?.cancel()
                taskIdleSettleTask = nil
                scheduleCaptionClearIfIdle(delaySeconds: Self.activityIndicatorHoldSeconds)
            }
            pulseActivityIndicator()
            if item.success && !engine.isKillSwitchTripped(), hudDeck.contains(where: { !$0.isBrowser }) {
                // Keep the final menu-bar pulse visible even when the preview's check would close sooner.
                scheduleCompletionAutoClose(delaySeconds: isAgentBusy ? 1.85 : Self.activityIndicatorHoldSeconds)
            }
        } else if (item.kind == .actionComplete || item.kind == .observe || item.kind == .screenshot),
                  let taskId = item.taskId,
                  hudDeck.contains(where: { $0.browserOperation != nil && $0.taskId == taskId }) {
            reconcileBrowserPreview()
        }

        let hasStreamTarget = (pairedApp != nil || activeTargetApp != nil || hudStreamMode == .fullDisplay || isBrowserStreamActive || showingFrozenBrowserFrame || !hudDeck.isEmpty)
        if autoShowHUDOnActivity && !isHUDVisible && !isHUDFadingOut && hasStreamTarget && !suppressNativeChromePreview && !engine.isKillSwitchTripped() && status.policy != .paused {
            let recentlyDismissed = lastUserDismissDate.map { Date().timeIntervalSince($0) < 4.0 } ?? false
            switch item.kind {
            case .taskStart:
                showHUD(manual: false)
            case .observe, .actionStart, .screenshot:
                if !recentlyDismissed {
                    showHUD(manual: false)
                }
            case .actionStep, .actionComplete:
                if !dismissedDuringActiveRun && !recentlyDismissed {
                    showHUD(manual: false)
                }
            case .taskComplete:
                // Never pop the preview back open purely because a browser task finished.
                if !isChromeBridgeActivity && hudDeck.contains(where: { !$0.isBrowser }) && !dismissedDuringActiveRun && !recentlyDismissed {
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
        guard !hudDeck[index].isWaitingForHuman, hudDeck[index].browserOperation == nil else { return }
        var card = hudDeck[index]
        card.isBusy = false
        card.isCompleted = item.success && !engine.isKillSwitchTripped()
        card.lastActivityDate = finishedAt
        card.caption = item
        card.agentName = card.agentName ?? item.agentName
        hudDeck[index] = card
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

    private static let activityIndicatorHoldSeconds: TimeInterval = 2.5

    func pulseActivityIndicator() {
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
            for idx in self.hudDeck.indices {
                self.hudDeck[idx].cursorPoint = nil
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
