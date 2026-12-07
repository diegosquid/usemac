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
        // Showing the preview while it fades out cancels the pending clear of its deck.
        isHUDFadingOut = false
        hudShowGeneration &+= 1
        hudFadeOutTask?.cancel()
        hudFadeOutTask = nil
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
        if !userInitiated {
            // Already fading out: let it finish.
            if isHUDFadingOut { return }
            // An automatic hide fades the preview with its picture still on it and clears the deck afterwards.
            // Clearing it first would leave a blank card, at another size, to fade out. A stop or a pause hides at once.
            if isHUDVisible, !hudDeck.isEmpty, !status.killSwitchTripped, status.policy != .paused, onHideHUD != nil {
                isHUDFadingOut = true
                hudShowGeneration &+= 1
                let generation = hudShowGeneration
                hudAutoHideTask?.cancel()
                hudAutoHideTask = nil
                onHideHUD?()
                hudFadeOutTask?.cancel()
                hudFadeOutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(hudFadeDuration(hudFadeOutSeconds) + 0.05))
                    guard !Task.isCancelled, let self, self.isHUDFadingOut, self.hudShowGeneration == generation else { return }
                    self.performHideHUD(userInitiated: false)
                }
                return
            }
        }
        performHideHUD(userInitiated: userInitiated)
    }

    private func performHideHUD(userInitiated: Bool) {
        isHUDFadingOut = false
        hudShowGeneration &+= 1
        hudFadeOutTask = nil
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
        if userInitiated {
            dismissedBrowserOperations.formUnion(engine.chromeBridge.browserPreviewActivities().keys)
        }
        discardFrontFrame()
        hudDeck.removeAll()
        if !userInitiated || !isAgentBusy {
            clearActivityIndicator()
        }
        if userInitiated && isAgentBusy && taskIdleSettleTask == nil {
            scheduleTaskIdleSettle(hasExplicitTask: hadExplicitTask)
        }
        refreshActiveAgentNames()
        isHUDVisible = false
        isHUDCollapsed = false
        onHideHUD?()
        videoSink.reset()
        syncLiveStream()
    }

    public func dismissFrontHUDCard() {
        guard !isHandoffPreviewPrivate else { return }
        markControlTap()
        discardFrontFrame()
        guard !hudDeck.isEmpty else {
            hideHUD(userInitiated: true)
            return
        }
        let removed = hudDeck.removeFirst()
        if let operation = removed.browserOperation {
            dismissedBrowserOperations.insert(operation)
        }
        if hudDeck.isEmpty {
            hideHUD(userInitiated: true)
        } else {
            syncFrontCardToUI()
        }
    }

    /// Whether the preview's "go to" button has somewhere to go: the tab or app it shows, or the one that needs the user.
    public var canActivateFrontHUDTarget: Bool {
        if activeHumanHandoff != nil { return true }
        if let front = hudDeck.first {
            if front.isBrowser { return front.browserOperation != nil }
            if front.appDescriptor != nil { return true }
        }
        return pairedApp != nil || activeTargetApp != nil
    }

    public var frontHUDTargetHelp: String {
        let isBrowser = activeHumanHandoff.map { $0.target.kind == .browser } ?? (hudDeck.first?.isBrowser ?? false)
        return isBrowser ? String(localized: "Go to Tab") : String(localized: "Go to App")
    }

    public func activateFrontHUDTarget(dismissAfter: Bool = true) {
        guard isHUDVisible else { return }
        if let handoff = activeHumanHandoff {
            focusVerifiedHandoffTarget(handoff.target)
            return
        }
        if let front = hudDeck.first {
            if front.isBrowser {
                guard let operation = front.browserOperation else { return }
                Task { @MainActor [weak self] in
                    guard let self, let bundleId = await self.engine.chromeBridge.focusPreviewTab(operation) else { return }
                    let browsers = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                        .filter { !$0.isTerminated }
                    if browsers.count == 1, browsers[0].activate() {
                        // Raise the selected window across Spaces.
                        try? await Task.sleep(for: .milliseconds(60))
                        _ = await self.engine.chromeBridge.focusPreviewTab(operation)
                    }
                    if dismissAfter, self.hudDeck.first?.browserOperation == operation {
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
        // Frames from before the boundary never come back: not in the preview, not in a card moved behind the handoff.
        discardFrontFrame()
        videoSink.reset()
        var deck = hudDeck
        deck.removeAll(where: \.isWaitingForHuman)
        guard let prompt else {
            activeHumanHandoff = nil
            hudDeck = deck
            syncFrontCardToUI()
            if deck.isEmpty && isHUDVisible && !isHUDManuallyPinned && !status.killSwitchTripped {
                hideHUD(userInitiated: false)
            } else {
                scheduleTaskIdleSettle(hasExplicitTask: deck.contains { $0.taskId != nil && !$0.isCompleted })
            }
            return
        }

        let target = prompt.target
        let isBrowser = target.kind == .browser
        let profile = target.browserProfile.map(resolvedBrowserProfile)
        let id: String
        if !isBrowser, let pid = target.pid {
            id = RestrictedWindowIndicator.nativeCardId(pid: pid, windowId: target.windowId, taskId: prompt.taskId)
        } else {
            id = "handoff:\(prompt.id)"
        }
        if isBrowser, let instanceId = target.extensionInstanceId, let tabId = target.browserTabId {
            deck.removeAll { $0.browserOperation?.extensionInstanceId == instanceId && $0.browserOperation?.tabId == tabId }
        }
        let existingIndex = deck.firstIndex { $0.id == id }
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
        card.isBrowserInputBlocked = false
        card.isCompleted = false
        card.previewImage = nil
        card.caption = nil
        card.cursorPoint = nil
        card.lastActivityDate = Date()
        deck.insert(card, at: 0)

        hudAutoHideTask?.cancel()
        hudAutoHideTask = nil
        completionCleanupTask?.cancel()
        completionCleanupTask = nil
        taskIdleSettleTask?.cancel()
        taskIdleSettleTask = nil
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

    func upsertHUDCard(
        id: String,
        isBrowser: Bool,
        browserProfile: String? = nil,
        browserTabId: Int? = nil,
        browserUrl: String? = nil,
        browserOperation: BrowserPreviewOperation? = nil,
        appDescriptor: AppDescriptor? = nil,
        title: String? = nil,
        previewImage: CGImage? = nil,
        sourceBounds: ScreenRect? = nil,
        isBusy: Bool? = nil,
        isBrowserInputBlocked: Bool? = nil,
        isCompleted: Bool? = nil,
        caption: LiveActivityItem? = nil,
        cursorPoint: CGPoint? = nil,
        taskId: String? = nil,
        agentName: String? = nil,
        refreshAgentActivity: Bool = true
    ) {
        let trimmedAgent = agentName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = trimmedAgent.flatMap { $0.isEmpty ? nil : $0 }
        let activityDate = refreshAgentActivity ? Date() : nil
        if let existingIdx = hudDeck.firstIndex(where: { $0.id == id }) {
            var card = hudDeck[existingIdx]
            guard !card.isWaitingForHuman else { return }
            if let browserProfile { card.browserProfile = browserProfile }
            if let browserTabId { card.browserTabId = browserTabId }
            if let browserOperation {
                // A brand-new work session replacing an old/completed one on this tab resets its display start.
                if card.browserOperation != browserOperation {
                    card.browserOperationEndedAt = nil
                    card.firstShownAt = Date()
                }
                card.browserOperation = browserOperation
            }
            if let browserUrl, !browserUrl.isEmpty { card.browserUrl = browserUrl }
            if let appDescriptor { card.appDescriptor = appDescriptor }
            if let title, !title.isEmpty { card.title = title }
            if let previewImage { card.previewImage = previewImage }
            if let sourceBounds { card.sourceBounds = sourceBounds }
            if let isBusy { card.isBusy = isBusy }
            if let isBrowserInputBlocked { card.isBrowserInputBlocked = isBrowserInputBlocked }
            if let isCompleted { card.isCompleted = isCompleted }
            if let caption { card.caption = caption }
            if let cursorPoint { card.cursorPoint = cursorPoint }
            if let agent { card.agentName = agent }
            if let activityDate { card.lastActivityDate = activityDate }
            if let taskId, !taskId.isEmpty { card.taskId = taskId }

            hudDeck[existingIdx] = card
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
                isBusy: isBusy ?? false,
                isCompleted: isCompleted ?? false,
                caption: caption,
                cursorPoint: cursorPoint,
                lastActivityDate: activityDate
                    ?? caption.map { Date(timeIntervalSince1970: Double($0.timestampMs) / 1000) }
                    ?? .distantPast,
                agentName: agent
            )
            newCard.browserOperation = browserOperation
            newCard.isBrowserInputBlocked = isBrowserInputBlocked ?? false
            newCard.taskId = taskId.flatMap { $0.isEmpty ? nil : $0 }
            let firstCard = PreviewDeckFocus.frontYieldsToActivity(deckFront)
            hudDeck.append(newCard)
            trimDeckToLimit()
            if firstCard {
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

        if front.isBrowser {
            showingFrozenBrowserFrame = true
            isBrowserStreamActive = front.browserOperation != nil
            syncLiveStream()
            // The newest frame may be kept aside from the deck (AppState.frontFrame); never rewind to the card's older one.
            if let picture = frontCardPicture {
                videoSink.pushCGImage(
                    picture.image,
                    sourceBounds: picture.sourceBounds,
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
                videoSink.pushCGImage(
                    cgImage,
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

    /// Places the preview `offset` inward from `corner`. Picking a corner in Settings puts it right in that corner.
    public func setHUDCorner(_ corner: HUDCorner, offset: CGSize = .zero, snapWindow: Bool = true) {
        hudCorner = corner
        hudOffset = offset
        UserDefaults.standard.set(corner.rawValue, forKey: DefaultsKeys.hudCorner)
        UserDefaults.standard.set([Double(offset.width), Double(offset.height)], forKey: DefaultsKeys.hudOffset)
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

            // A finished native card leaves once its check has shown, even while other agents keep working; the preview
            // closes only when no card is left working (browser cards manage their own calm exit in reconcileBrowserPreview).
            let isFinished: (HUDSessionCard) -> Bool = { !$0.isBrowser && $0.isCompleted && !$0.isBusy }
            let remaining = self.hudDeck.filter { !isFinished($0) }
            if remaining.isEmpty {
                if !self.isAgentBusy && self.isHUDVisible && !self.status.killSwitchTripped {
                    self.hideHUD(userInitiated: false)
                }
            } else if remaining.count != self.hudDeck.count {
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
        if hudDeck.contains(where: { $0.browserOperation != nil }) { return }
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
            }
            isBrowserStreamActive = false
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
