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
    // MARK: - Live Activity HUD Controls

    public func markControlTap() {
        lastControlTapUptime = ProcessInfo.processInfo.systemUptime
    }

    public func showHUD(manual: Bool = true) {
        hudAutoHideTask?.cancel()
        hudAutoHideTask = nil
        dismissedDuringActiveRun = false

        if status.killSwitchTripped {
            isHUDShowingStoppedPill = true
            isHUDCollapsed = true
            isHUDVisible = true
            onShowHUD?()
            syncLiveStream()
            return
        }

        if manual {
            if hudStreamMode == .autoWindow && pairedApp == nil && activeTargetApp == nil && !isBrowserStreamActive && hudDeck.isEmpty {
                activeTargetApp = engine.captureFrontmostExternalApp()
            }
            guard hudStreamMode == .fullDisplay || pairedApp != nil || activeTargetApp != nil || isBrowserStreamActive || !hudDeck.isEmpty else {
                return
            }
            isHUDManuallyPinned = true
        }

        isHUDVisible = true
        onShowHUD?()
        syncLiveStream()
    }

    public func hideHUD(userInitiated: Bool = true) {
        guard !isHandoffPreviewPrivate, userInitiated || !chromeRecorderState.isRecording else { return }
        let hadExplicitTask = hudDeck.contains { $0.taskId != nil && $0.isBusy }
        hudAutoHideTask?.cancel()
        hudAutoHideTask = nil
        isHUDManuallyPinned = false
        isHUDShowingStoppedPill = false
        showingFrozenBrowserFrame = false
        hasCompletedHUDAction = false
        isBrowserStreamActive = false
        if userInitiated {
            dismissedDuringActiveRun = isAgentBusy
            lastUserDismissDate = Date()
        }
        engine.chromeBridge.stopActiveStreams()
        hudDeck.removeAll()
        if !userInitiated || !isAgentBusy {
            clearActivityIndicator()
        }
        if userInitiated && isAgentBusy && taskIdleSettleTask == nil {
            scheduleTaskIdleSettle(hasExplicitTask: hadExplicitTask)
        }
        refreshActiveAgentNames()
        // A hidden panel gets no mouse-exited event: don't leave the next deck paused.
        isHUDHovered = false
        isHUDVisible = false
        isHUDCollapsed = false
        onHideHUD?()
        videoSink.reset()
        syncLiveStream()
    }

    public func dismissFrontHUDCard() {
        guard !isHandoffPreviewPrivate else { return }
        markControlTap()
        guard !hudDeck.isEmpty else {
            hideHUD(userInitiated: true)
            return
        }
        let removed: HUDSessionCard = withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            hudDeck.removeFirst()
        }
        if removed.isBrowser {
            engine.chromeBridge.stopStream(profileQuery: removed.browserProfile, tabId: removed.browserTabId)
        }
        if hudDeck.isEmpty {
            hideHUD(userInitiated: true)
        } else {
            syncFrontCardToUI()
        }
    }

    public func dismissAllHUDCards() {
        markControlTap()
        hideHUD(userInitiated: true)
    }

    public func activateFrontHUDTarget(dismissAfter: Bool = true) {
        guard isHUDVisible else { return }
        if let handoff = activeHumanHandoff {
            focusVerifiedHandoffTarget(handoff.target)
            return
        }
        if let front = hudDeck.first {
            if front.isBrowser {
                let profile = front.browserProfile
                let tabId = front.browserTabId
                let url = front.browserUrl
                let title = front.title
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let browserBundleId = self.engine.chromeBridge.browser(forProfile: profile).bundleId
                    let focusedByExt = await self.engine.chromeBridge.focusTab(profileQuery: profile, tabId: tabId)
                    if focusedByExt {
                        NSRunningApplication.runningApplications(withBundleIdentifier: browserBundleId)
                            .first?
                            .activate(options: [])
                        // Re-focus once Chrome is active so macOS raises the exact window & tab across Spaces.
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        _ = await self.engine.chromeBridge.focusTab(profileQuery: profile, tabId: tabId)
                    } else {
                        // The script names Google Chrome, so it would launch Chrome for a tab in another browser.
                        var focusedByScript = false
                        if browserBundleId == TargetRules.chromeBundleId {
                            focusedByScript = await Task.detached(priority: .userInitiated) {
                                Self.focusChromeTabViaAppleScript(tabId: tabId, url: url, title: title)
                            }.value
                        }
                        if !focusedByScript {
                            NSRunningApplication.runningApplications(withBundleIdentifier: browserBundleId)
                                .first?
                                .activate(options: [])
                        }
                    }
                    if dismissAfter {
                        self.dismissFrontHUDCard()
                    }
                }
                return
            }
            if let pid = front.appDescriptor?.pid ?? activeTargetApp?.pid,
               let app = NSRunningApplication(processIdentifier: pid) {
                app.activate(options: [.activateAllWindows])
                if dismissAfter {
                    dismissFrontHUDCard()
                }
                return
            }
        }
        if let pid = pairedApp?.pid ?? activeTargetApp?.pid,
           let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows])
            if dismissAfter {
                dismissFrontHUDCard()
            }
        }
    }

    func updateHumanHandoff(_ prompt: HumanHandoffPrompt?) {
        if prompt != nil && !engine.hasTrustedHandoffPresenter { return }
        let previous = activeHumanHandoff
        guard previous != prompt else { return }
        if previous?.id == prompt?.id && previous?.generation == prompt?.generation {
            // A takeover or queue update changes the copy, not the privacy state.
            activeHumanHandoff = prompt
            return
        }

        previewPrivacyBoundary = ProcessInfo.processInfo.systemUptime
        videoSink.reset()
        var deck = hudDeck
        for index in deck.indices where deck[index].isWaitingForHuman {
            deck[index].isWaitingForHuman = false
            deck[index].handoffId = nil
        }
        guard let prompt else {
            activeHumanHandoff = nil
            hudDeck = deck
            syncFrontCardToUI()
            scheduleDeckShuffleIfNeeded()
            scheduleTaskIdleSettle(hasExplicitTask: deck.contains { $0.taskId != nil && !$0.isCompleted })
            return
        }

        let target = prompt.target
        let isBrowser = target.kind == .browser
        let profile = target.browserProfile.map(resolvedBrowserProfile)
        let id: String
        if isBrowser, let profile, let tabId = target.browserTabId {
            id = Self.browserCardId(profile: profile, tabId: tabId)
        } else if !isBrowser, let pid = target.pid {
            id = RestrictedWindowIndicator.nativeCardId(pid: pid, windowId: target.windowId, taskId: prompt.taskId)
        } else {
            id = "handoff:\(prompt.id)"
        }
        let existingIndex = deck.firstIndex { card in
            if card.id == id { return true }
            guard isBrowser, card.isBrowser, let tabId = target.browserTabId, let profile else { return false }
            return card.browserTabId == tabId && card.browserProfile?.caseInsensitiveCompare(profile) == .orderedSame
        }
        let app = isBrowser ? nil : target.pid.map { pid in
            AppDescriptor(pid: pid, name: target.appName ?? target.targetDisplayName, bundleId: target.bundleId,
                          windowTitle: target.windowTitle, windowId: target.windowId)
        }
        var card = existingIndex.map { deck.remove(at: $0) }
            ?? HUDSessionCard(id: id, isBrowser: isBrowser, browserProfile: profile, browserTabId: target.browserTabId,
                              browserUrl: target.browserUrl, appDescriptor: app, title: target.targetDisplayName)
        card.taskId = prompt.taskId ?? card.taskId
        card.agentName = prompt.agentName ?? card.agentName
        card.isWaitingForHuman = true
        card.handoffId = prompt.id
        card.isBusy = false
        card.isCompleted = false
        card.previewImage = nil
        card.caption = nil
        card.cursorPoint = nil
        card.cursorLabel = nil
        card.lastActivityDate = Date()
        deck.insert(card, at: 0)

        hudAutoHideTask?.cancel()
        hudAutoHideTask = nil
        completionCleanupTask?.cancel()
        completionCleanupTask = nil
        taskIdleSettleTask?.cancel()
        taskIdleSettleTask = nil
        deckShuffle.dipTask?.cancel()
        deckShuffle.dipTask = nil
        isDeckFrontDipping = false
        clearOverlay()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            hudDeck = deck
            trimDeckToLimit()
            activeHumanHandoff = prompt
            isHUDCollapsed = false
        }
        syncFrontCardToUI()
        showHUD(manual: false)
    }

    func focusVerifiedHandoffTarget(_ target: HumanHandoffTargetIdentity) {
        guard let handoff = activeHumanHandoff, handoff.target == target else { return }
        switch target.kind {
        case .browser:
            guard let tabId = target.browserTabId, let instanceId = target.extensionInstanceId else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let bridge = self.engine.chromeBridge
                @MainActor func stillMatches() -> Bool {
                    self.activeHumanHandoff?.id == handoff.id
                        && self.activeHumanHandoff?.generation == handoff.generation
                        && bridge.sessionInstanceId(forProfileQuery: target.browserProfile, tabId: tabId) == instanceId
                }
                guard stillMatches(), await bridge.focusTab(profileQuery: target.browserProfile, tabId: tabId),
                      stillMatches(), let bundleId = target.bundleId ?? bridge.browserBundleId(forProfileQuery: target.browserProfile) else { return }
                let matchingApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                    .filter { !$0.isTerminated && (target.pid == nil || $0.processIdentifier == target.pid) }
                guard matchingApps.count == 1, matchingApps[0].activate() else { return }
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled, stillMatches() else { return }
                _ = await bridge.focusTab(profileQuery: target.browserProfile, tabId: tabId)
            }
        case .native:
            guard let pid = target.pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
                  target.bundleId == nil || app.bundleIdentifier == target.bundleId else { return }
            WindowResolver.focusExactWindow(pid: pid, windowId: target.windowId, windowTitle: target.windowTitle)
        }
    }

    private nonisolated static func focusChromeTabViaAppleScript(tabId: Int?, url: String?, title: String?) -> Bool {
        let script = """
        on run argv
            set targetTabId to item 1 of argv
            set targetUrl to item 2 of argv
            set targetTitle to item 3 of argv
            tell application "Google Chrome"
                if targetTabId is not "" then
                    set targetIdNum to targetTabId as integer
                    repeat with w in windows
                        set tabIndex to 0
                        repeat with t in tabs of w
                            set tabIndex to tabIndex + 1
                            if (id of t as integer) is targetIdNum then
                                set active tab index of w to tabIndex
                                if minimized of w then set minimized of w to false
                                set index of w to 1
                                activate
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end if
                if targetUrl is not "" then
                    repeat with w in windows
                        set tabIndex to 0
                        repeat with t in tabs of w
                            set tabIndex to tabIndex + 1
                            if (URL of t as text) is targetUrl or ((URL of t as text) starts with targetUrl) then
                                set active tab index of w to tabIndex
                                if minimized of w then set minimized of w to false
                                set index of w to 1
                                activate
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end if
                if targetTitle is not "" then
                    repeat with w in windows
                        set tabIndex to 0
                        repeat with t in tabs of w
                            set tabIndex to tabIndex + 1
                            if (title of t as text) contains targetTitle then
                                set active tab index of w to tabIndex
                                if minimized of w then set minimized of w to false
                                set index of w to 1
                                activate
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end if
            end tell
            return "not_found"
        end run
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = [
            "-e", script,
            tabId.map(String.init) ?? "",
            url ?? "",
            title ?? ""
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return false }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return output == "ok"
        } catch {
            return false
        }
    }

    func upsertHUDCard(
        id: String,
        isBrowser: Bool,
        browserProfile: String? = nil,
        browserTabId: Int? = nil,
        browserUrl: String? = nil,
        appDescriptor: AppDescriptor? = nil,
        title: String? = nil,
        previewImage: CGImage? = nil,
        sourceBounds: ScreenRect? = nil,
        aspectRatio: CGFloat? = nil,
        isBusy: Bool? = nil,
        isCompleted: Bool? = nil,
        caption: LiveActivityItem? = nil,
        cursorPoint: CGPoint? = nil,
        cursorLabel: String? = nil,
        taskId: String? = nil,
        agentName: String? = nil,
        isStep: Bool = false,
        refreshAgentActivity: Bool = true,
        replacingPlaceholderAt pendingIdx: Int? = nil,
        promote: Bool
    ) {
        let trimmedAgent = agentName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = trimmedAgent.flatMap { $0.isEmpty ? nil : $0 }
        let activityDate = refreshAgentActivity ? Date() : nil
        // Agent activity never takes the front from a card that is still working: the deck's shuffle brings the
        // other cards forward in turn (PreviewDeckFocus.shuffleTarget).
        let frontYields = PreviewDeckFocus.frontYieldsToActivity(deckFront)
        let canPromote = promote && frontYields
        if let existingIdx = hudDeck.firstIndex(where: { $0.id == id }) {
            var card = hudDeck[existingIdx]
            guard !card.isWaitingForHuman else { return }
            if let browserProfile { card.browserProfile = browserProfile }
            if let browserTabId { card.browserTabId = browserTabId }
            if let browserUrl, !browserUrl.isEmpty { card.browserUrl = browserUrl }
            if let appDescriptor { card.appDescriptor = appDescriptor }
            if let title, !title.isEmpty { card.title = title }
            if let previewImage { card.previewImage = previewImage }
            if let sourceBounds { card.sourceBounds = sourceBounds }
            if let aspectRatio { card.aspectRatio = aspectRatio }
            if let isBusy { card.isBusy = isBusy }
            if let isCompleted { card.isCompleted = isCompleted }
            if let caption { card.caption = caption }
            if let cursorPoint { card.cursorPoint = cursorPoint }
            if let cursorLabel { card.cursorLabel = cursorLabel }
            if let agent { card.agentName = agent }
            if let activityDate { card.lastActivityDate = activityDate }
            card.recordDeckActivity(taskId: taskId, isStep: isStep, isFront: existingIdx == 0)

            if canPromote && existingIdx > 0 {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    hudDeck.remove(at: existingIdx)
                    hudDeck.insert(card, at: 0)
                }
                syncFrontCardToUI()
            } else {
                hudDeck[existingIdx] = card
            }
        } else if let pendingIdx {
            let existing = hudDeck[pendingIdx]
            guard !existing.isWaitingForHuman else { return }
            var upgraded = HUDSessionCard(
                id: id,
                isBrowser: true,
                browserProfile: browserProfile ?? existing.browserProfile,
                browserTabId: browserTabId,
                browserUrl: (browserUrl?.isEmpty == false) ? browserUrl : existing.browserUrl,
                appDescriptor: appDescriptor ?? existing.appDescriptor,
                title: (title?.isEmpty == false) ? title! : existing.title,
                previewImage: previewImage ?? existing.previewImage,
                sourceBounds: sourceBounds ?? existing.sourceBounds,
                aspectRatio: aspectRatio ?? existing.aspectRatio,
                isBusy: isBusy ?? existing.isBusy,
                isCompleted: isCompleted ?? existing.isCompleted,
                caption: caption ?? existing.caption,
                cursorPoint: cursorPoint ?? existing.cursorPoint,
                cursorLabel: cursorLabel ?? existing.cursorLabel,
                lastActivityDate: activityDate ?? existing.lastActivityDate,
                agentName: agent
            ).carryingDeckState(of: existing)
            upgraded.recordDeckActivity(taskId: taskId, isStep: isStep, isFront: pendingIdx == 0)
            if canPromote && pendingIdx > 0 {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    hudDeck.remove(at: pendingIdx)
                    hudDeck.insert(upgraded, at: 0)
                }
                syncFrontCardToUI()
            } else {
                hudDeck[pendingIdx] = upgraded
                if pendingIdx == 0 {
                    syncFrontCardToUI()
                }
            }
        } else {
            var newCard = HUDSessionCard(
                id: id,
                isBrowser: isBrowser,
                browserProfile: browserProfile,
                browserTabId: browserTabId,
                browserUrl: browserUrl,
                appDescriptor: appDescriptor,
                title: (title?.isEmpty == false) ? title! : (browserProfile.map { "Chrome (\($0))" } ?? appDescriptor?.name ?? String(localized: "Agent")),
                previewImage: previewImage,
                sourceBounds: sourceBounds,
                aspectRatio: aspectRatio ?? (268.0 / 172.0),
                isBusy: isBusy ?? false,
                isCompleted: isCompleted ?? false,
                caption: caption,
                cursorPoint: cursorPoint,
                cursorLabel: cursorLabel,
                lastActivityDate: activityDate
                    ?? caption.map { Date(timeIntervalSince1970: Double($0.timestampMs) / 1000) }
                    ?? .distantPast,
                agentName: agent
            )
            newCard.recordDeckActivity(taskId: taskId, isStep: isStep, isFront: frontYields)
            // A new card only takes the front when the front card yields; otherwise it joins the stack behind it.
            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                if frontYields {
                    hudDeck.insert(newCard, at: 0)
                } else {
                    hudDeck.append(newCard)
                }
                trimDeckToLimit()
            }
            if frontYields {
                syncFrontCardToUI()
            }
        }
    }

    /// The front card as `PreviewDeckFocus` sees it.
    var deckFront: PreviewDeckFocus.Front? {
        guard let front = hudDeck.first else { return nil }
        return PreviewDeckFocus.Front(
            isBrowser: front.isBrowser,
            browserTabId: front.browserTabId,
            appPid: front.appDescriptor?.pid,
            hasPreview: front.previewImage != nil,
            isBusy: front.isBusy,
            isCompleted: front.isCompleted,
            isWaitingForHuman: front.isWaitingForHuman
        )
    }

    /// Keeps the deck at `maxDeckCards` by dropping the cards that have been quiet longest, never the front one.
    private func trimDeckToLimit() {
        while hudDeck.count > Self.maxDeckCards,
              let stalest = hudDeck.indices.dropFirst().min(by: { hudDeck[$0].lastActivityDate < hudDeck[$1].lastActivityDate }) {
            hudDeck.remove(at: stalest)
        }
    }

    func syncFrontCardToUI() {
        if isHandoffPreviewPrivate {
            hasCompletedHUDAction = false
            isBrowserStreamActive = false
            showingFrozenBrowserFrame = false
            isAgentBusy = hudDeck.contains(where: \.isBusy)
            latestCaptionItem = nil
            syncLiveStream()
            return
        }
        guard let front = hudDeck.first else {
            showingFrozenBrowserFrame = false
            isBrowserStreamActive = false
            isAgentBusy = false
            hasCompletedHUDAction = false
            return
        }

        isAgentBusy = hudDeck.contains(where: \.isBusy)
        hasCompletedHUDAction = front.isCompleted && !status.killSwitchTripped
        latestCaptionItem = front.caption
        virtualAgentPoint = front.cursorPoint
        virtualAgentLabel = front.cursorLabel

        if front.isBrowser {
            showingFrozenBrowserFrame = true
            isBrowserStreamActive = front.isBusy || isBrowserStreamActive
            syncLiveStream()
            if let cgImage = front.previewImage {
                let w = Int(front.sourceBounds?.width ?? 1280)
                let h = Int(front.sourceBounds?.height ?? 800)
                videoSink.pushCGImage(
                    cgImage,
                    width: max(1, w),
                    height: max(1, h),
                    sourceBounds: front.sourceBounds,
                    sourceName: front.title
                )
            }
        } else {
            showingFrozenBrowserFrame = false
            isBrowserStreamActive = false
            if let app = front.appDescriptor {
                activeTargetApp = app
            }
            // The cached thumbnail is only a placeholder for switching to this card. Re-pushing it on every
            // activity item rewound the live preview by up to half a second and swapped the stream's window
            // bounds for the AX ones, which made the picture and the highlight jump.
            let previewShowsCardApp = videoSink.hasReceivedFrame
                && !videoSink.isBrowserStream
                && videoSink.sourcePid != nil
                && videoSink.sourcePid == front.appDescriptor?.pid
                && (front.appDescriptor?.windowId == nil || videoSink.sourceWindowId == front.appDescriptor?.windowId)
            if hudStreamMode == .autoWindow, front.appDescriptor?.windowId != nil, !previewShowsCardApp {
                videoSink.reset()
            }
            if let cgImage = front.previewImage, !previewShowsCardApp {
                let w = cgImage.width
                let h = cgImage.height
                videoSink.pushCGImage(
                    cgImage,
                    width: max(1, w),
                    height: max(1, h),
                    sourceBounds: front.appDescriptor?.windowBounds ?? front.sourceBounds,
                    sourceName: front.title,
                    isBrowser: false,
                    pid: front.appDescriptor?.pid
                )
            }
            syncLiveStream()
        }
    }

    public func toggleHUD() {
        if isHUDVisible {
            hideHUD(userInitiated: true)
        } else {
            showHUD(manual: true)
        }
    }

    public func setHUDCorner(_ corner: HUDCorner, snapWindow: Bool = true) {
        hudCorner = corner
        UserDefaults.standard.set(corner.rawValue, forKey: DefaultsKeys.hudCorner)
        if snapWindow {
            onSnapHUDCorner?(corner)
        }
    }

    public func setHUDCollapsed(_ collapsed: Bool) {
        isHUDCollapsed = collapsed
        UserDefaults.standard.set(collapsed, forKey: DefaultsKeys.hudCollapsed)
        syncLiveStream()
    }

    public func toggleHUDCollapsed() {
        setHUDCollapsed(!isHUDCollapsed)
    }

    public func setHUDStreamMode(_ mode: HUDStreamMode) {
        hudStreamMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKeys.hudStreamMode)
        syncLiveStream()
    }

    public func toggleHUDStreamMode() {
        setHUDStreamMode(hudStreamMode == .autoWindow ? .fullDisplay : .autoWindow)
    }

    public func setHUDLarge(_ large: Bool) {
        isHUDLarge = large
        UserDefaults.standard.set(large, forKey: DefaultsKeys.hudIsLarge)
    }

    public func toggleHUDLarge() {
        setHUDLarge(!isHUDLarge)
    }

    public func setAutoShowHUDOnActivity(_ enabled: Bool) {
        autoShowHUDOnActivity = enabled
        UserDefaults.standard.set(enabled, forKey: DefaultsKeys.autoShowHUDOnActivity)
        if !enabled && isHUDVisible && !isHUDManuallyPinned && !status.killSwitchTripped {
            hideHUD(userInitiated: false)
        }
    }

    func scheduleCompletionAutoClose(delaySeconds: Double = 1.85) {
        guard !isHandoffPreviewPrivate else { return }
        completionCleanupTask?.cancel()
        completionCleanupTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.2, delaySeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            guard !self.isHUDManuallyPinned else { return }

            // A finished card leaves once its check has shown, even while other agents keep working; the preview
            // closes only when no card is left working.
            let isFinished: (HUDSessionCard) -> Bool = { $0.isCompleted && !$0.isBusy }
            let remaining = self.hudDeck.filter { !isFinished($0) }
            if !remaining.contains(where: { $0.isBusy }) {
                if !self.isAgentBusy && self.isHUDVisible && !self.status.killSwitchTripped {
                    self.hideHUD(userInitiated: false)
                }
            } else {
                for card in self.hudDeck where isFinished(card) && card.isBrowser {
                    self.engine.chromeBridge.stopStream(profileQuery: card.browserProfile, tabId: card.browserTabId)
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    self.hudDeck = remaining
                }
                self.syncFrontCardToUI()
            }
        }
    }

    func scheduleTaskIdleSettle(hasExplicitTask: Bool) {
        guard !isHandoffPreviewPrivate else { return }
        taskIdleSettleTask?.cancel()
        let timeout = PreviewCardLifecycle.idleTimeoutSeconds(hasExplicitTask: hasExplicitTask)
        taskIdleSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self else { return }
            self.settleIdleActivity()
        }
    }

    public func settleIdleActivity() {
        guard !isHandoffPreviewPrivate else { return }
        taskIdleSettleTask?.cancel()
        taskIdleSettleTask = nil
        captionClearTask?.cancel()
        captionClearTask = nil
        isAgentBusy = false
        hasCompletedHUDAction = false
        latestCaptionItem = nil
        clearActivityIndicator()
        clearOverlay()
        if !isHUDManuallyPinned && !status.killSwitchTripped {
            hideHUD(userInitiated: false)
        } else {
            for idx in hudDeck.indices {
                hudDeck[idx].isBusy = false
                hudDeck[idx].caption = nil
                hudDeck[idx].cursorPoint = nil
                hudDeck[idx].cursorLabel = nil
            }
            isBrowserStreamActive = false
            engine.chromeBridge.stopActiveStreams()
        }
        refreshActiveAgentNames()
    }

    public func clearLiveActivities() {
        captionClearTask?.cancel()
        captionClearTask = nil
        liveActivities.removeAll()
        latestCaptionItem = nil
        clearOverlay()
    }

    public func openControlCenter() {
        onOpenControlCenter?()
    }

    var liveStreamTargetApp: AppDescriptor? {
        // A pinned activity card names the exact window, even when the HUD has a paired app.
        if let app = hudDeck.first?.appDescriptor, hudDeck.first?.isBrowser == false, app.windowId != nil {
            return app
        }
        return pairedApp ?? activeTargetApp
    }

    public func syncLiveStream() {
        if isHandoffPreviewPrivate {
            if isStreamActive {
                isStreamActive = false
                engine.liveStreamer.stop()
            }
            videoSink.reset()
            return
        }
        if isBrowserStreamActive || showingFrozenBrowserFrame {
            if isStreamActive {
                isStreamActive = false
                engine.liveStreamer.stop()
            }
            return
        }

        let shouldStream = isServerRunning && isHUDVisible && !isHUDCollapsed
        let target = liveStreamTargetApp
        if shouldStream, hudStreamMode == .autoWindow, let target, Self.isChromium(target), !connectedBrowserProfiles.isEmpty {
            // Chrome windows only stream when their active tab is UseMac's; never show the user's own tabs.
            if chromeWindowShowsUsemacTab(target) != true {
                if isStreamActive {
                    isStreamActive = false
                    engine.liveStreamer.stop()
                }
                videoSink.reset()
                chromePreviewHidden = true
                // Drop any Chrome window thumbnail captured before the check answered.
                for index in hudDeck.indices where !hudDeck[index].isBrowser {
                    if let app = hudDeck[index].appDescriptor, Self.isChromium(app),
                       app.pid == target.pid,
                       target.windowId == nil || app.windowId == nil || app.windowId == target.windowId {
                        hudDeck[index].previewImage = nil
                    }
                }
                return
            }
        }
        chromePreviewHidden = false
        if shouldStream {
            if isStreamActive {
                engine.liveStreamer.updateTarget(mode: hudStreamMode, targetApp: target)
            } else {
                isStreamActive = true
                engine.liveStreamer.start(mode: hudStreamMode, targetApp: target)
            }
        } else if isStreamActive {
            isStreamActive = false
            engine.liveStreamer.stop()
            videoSink.reset()
        }
    }

    static func isChromium(_ app: AppDescriptor) -> Bool {
        NativeBrowserSiteRules.isChromiumApp(bundleId: app.bundleId, name: app.name)
    }

    /// Whether the targeted Chrome window is showing a UseMac tab. Returns the cached answer (nil while the
    /// first check runs) and refreshes it in the background; the stream is re-synced when the answer arrives.
    func chromeWindowShowsUsemacTab(_ target: AppDescriptor) -> Bool? {
        let title = (target.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = "\(target.pid):\(target.windowId.map(String.init) ?? "-"):\(title)"
        let cached = (chromeWindowCheck?.key == key) ? chromeWindowCheck : nil
        if cached == nil || Date().timeIntervalSince(cached!.checkedAt) > 2, chromeWindowCheckTask == nil {
            // Ask the profile that runs in this window's browser when UseMac can tell which one it is.
            let profile = NativeBrowserSiteRules.profileName(forAppBundleId: target.bundleId, in: connectedBrowserProfiles)
            chromeWindowCheckTask = Task { [weak self] in
                guard let self else { return }
                let response = await self.engine.chromeBridge.tabs(BrowserTabsParams(profile: profile))
                let allowed = UsemacTabPrivacy.windowShowsUsemacTab(windowTitle: title, tabs: response.tabs ?? [])
                await MainActor.run {
                    self.chromeWindowCheckTask = nil
                    let changed = self.chromeWindowCheck?.key != key || self.chromeWindowCheck?.allowed != allowed
                    self.chromeWindowCheck = ChromeWindowCheck(key: key, allowed: allowed, checkedAt: Date())
                    if changed {
                        self.syncLiveStream()
                    }
                }
            }
        }
        return cached?.allowed
    }
}
