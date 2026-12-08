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
    func hookEngineCallbacks() {
        // `report_prepare` opens its review window (ProblemReportWindow.swift).
        ProblemReportReviewController.shared.attach(to: engine)
        // `debug_capture` asks which window is the live preview, Settings, … (DebugCaptureWindows.swift).
        engine.setDebugCaptureWindowProvider {
            await MainActor.run {
                DebugCaptureWindows.current().filter {
                    let panel = NSApp.window(withWindowNumber: Int($0.windowId)) as? ApprovalPromptPanel
                    return panel?.isPrivateHandoff != true
                }
            }
        }
        engine.onOverlayEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleOverlayEvent(event)
            }
        }
        engine.onStateChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleRefreshState()
            }
        }
        engine.onLiveActivity = { [weak self] item in
            Task { @MainActor [weak self] in
                self?.handleLiveActivity(item)
            }
        }
        engine.liveStreamer.onFrame = { [weak self] surface, width, height, sourceBounds, sourceName, isWindow, windowId, pid in
            // nonisolated(unsafe): an IOSurface may be used from any thread, and the streamer keeps no reference to it.
            nonisolated(unsafe) let frameSurface = surface
            let receivedAt = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self, self.isStreamActive, !self.isBrowserStreamActive,
                      !self.showingFrozenBrowserFrame, !self.chromePreviewHidden, !self.isHandoffPreviewPrivate,
                      receivedAt >= self.previewPrivacyBoundary else { return }
                if self.hudStreamMode == .autoWindow, let target = self.liveStreamTargetApp,
                   let targetWindowId = target.windowId {
                    guard isWindow, pid == target.pid, windowId == targetWindowId else { return }
                }
                self.videoSink.pushFrame(
                    surface: frameSurface,
                    width: width,
                    height: height,
                    sourceBounds: sourceBounds,
                    sourceName: sourceName,
                    isWindow: isWindow,
                    windowId: windowId,
                    pid: pid
                )
                // Use the frame's window identity, not the PID-only thumbnail callback.
                guard isWindow, let surface = frameSurface as? IOSurface,
                      let front = self.hudDeck.first, !front.isBrowser, let app = front.appDescriptor,
                      pid == app.pid, app.windowId == nil || windowId == app.windowId else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let last = self.lastNativeThumbnail, last.cardId == front.id,
                   front.previewImage != nil, now - last.time < 0.5 { return }
                let scale = min(1, 320 / CGFloat(max(1, max(width, height))))
                let thumbnail = CIImage(ioSurface: surface).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                if let image = self.nativeThumbnailContext.createCGImage(thumbnail, from: thumbnail.extent.integral) {
                    self.hudDeck[0].previewImage = image
                    self.lastNativeThumbnail = (front.id, now)
                }
            }
        }
        engine.liveStreamer.onStatusChange = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.streamStatus = status
                if case .idle = status, !self.isBrowserStreamActive && !self.showingFrozenBrowserFrame {
                    self.videoSink.reset()
                    self.showFrontCardStillIfStreamIdle()
                    if self.hudStreamMode == .autoWindow && !self.isHUDManuallyPinned && !self.isAgentBusy && self.isHUDVisible && !self.hasCompletedHUDAction && self.hudDeck.isEmpty && !self.status.killSwitchTripped {
                        self.hideHUD(userInitiated: false)
                    }
                }
                if case .streaming = status, !self.status.permissions.screenRecordingGranted {
                    self.scheduleRefreshState()
                }
            }
        }

        // The bridge's port was taken (or freed): `status.chromeBridge` drives the warning in Settings.
        engine.chromeBridge.onListenerStateChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleRefreshState()
            }
        }

        engine.chromeBridge.onProfilesChanged = { [weak self] profiles in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectedBrowserProfiles = profiles
                self.scheduleRefreshState()
            }
        }

        // Stop in the pill on a Chrome tab UseMac controls does what the emergency stop does (toggleKillSwitch, ⌘⇧⎋), but
        // only ever stops: when the agent is already stopped or paused it changes nothing.
        engine.chromeBridge.onUserStopRequested = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isAutomationPaused else { return }
                self.setKillSwitch(true)
            }
        }

        engine.localVision.onStatusChanged = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.visionStatus = status
            }
        }

        engine.chromeBridge.onBrowserPreviewChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.reconcileBrowserPreview()
            }
        }
        engine.chromeBridge.onBrowserPreviewFrame = { [weak self] operation, frame in
            self?.decodeBrowserFrame(operation, frame: frame)
        }
        engine.chromeBridge.onBrowserPreviewCursor = { [weak self] operation, event in
            Task { @MainActor [weak self] in
                self?.handleBrowserPreviewCursor(operation, event: event)
            }
        }
    }

    /// The stack draws the front card and two behind it; the rest wait their turn.
    static let maxDeckCards = 12

    func resolvedBrowserProfile(_ name: String) -> String {
        let placeholder = name.isEmpty || name.caseInsensitiveCompare("Browser") == .orderedSame
            || name.caseInsensitiveCompare("Chrome") == .orderedSame
        if placeholder, connectedBrowserProfiles.count == 1 {
            return connectedBrowserProfiles[0].profileName
        }
        return name
    }

    func reconcileBrowserPreview(now: Date = Date()) {
        let active = engine.chromeBridge.browserPreviewActivities()
        dismissedBrowserOperations.formIntersection(active.keys)
        let front = hudDeck.first?.browserOperation
        let privacyAllowed = !engine.isKillSwitchTripped() && engine.getGovernancePolicy() != .paused

        // A browser card stays on for the entire agent work session on that tab (executing commands AND thinking
        // between tool calls) until:
        // - explicit `task_complete` (brief calm exit hold, then fade out with the page still on it),
        // - idle timeout with no commands or in-flight task work (retire session + remove Chrome pill, then fade out),
        // - or an immediate stop/pause/handoff/close/disconnect (card leaves at once, zero linger).
        var leaveNowIds: Set<String> = []
        var expiringCards: [(cardId: String, operation: BrowserPreviewOperation, endTabControlIfIdle: Bool)] = []
        var shortestWake: TimeInterval?
        var deckOperations: Set<BrowserPreviewOperation> = []

        for index in hudDeck.indices {
            guard let operation = hudDeck[index].browserOperation else { continue }
            deckOperations.insert(operation)
            guard privacyAllowed else { leaveNowIds.insert(hudDeck[index].id); continue }
            guard let activity = active[operation] else {
                if isHUDFadingOut && active.isEmpty && engine.chromeBridge.browserPreviewMayLinger(after: operation) {
                    // Already fading out cleanly after session retirement; let performHideHUD clear the deck at fade end.
                    continue
                }
                // Removed from bridge: tab closed, debugger detached, human handoff, blocked site, or disconnected.
                leaveNowIds.insert(hudDeck[index].id)
                continue
            }

            if let taskId = activity.taskId, !taskId.isEmpty {
                hudDeck[index].taskId = taskId
            }
            if let agent = activity.agentName, !agent.isEmpty {
                hudDeck[index].agentName = agent
            }
            if hudDeck[index].isBrowserInputBlocked != activity.isBlockedByUser {
                hudDeck[index].isBrowserInputBlocked = activity.isBlockedByUser
                if activity.isBlockedByUser {
                    hudDeck[index].cursorPoint = nil
                    if index == 0 { clearOverlay() }
                }
            }

            let heartbeat = engine.taskHeartbeat(for: activity.taskId, now: now)
            let hasExplicitTask = activity.taskId != nil && heartbeat?.isRunning == true
            let hasInFlightTask = heartbeat?.hasInFlightRequests == true
            let effectiveLastActivity = max(
                activity.lastEndedAt ?? activity.lastActivityAt,
                heartbeat?.lastActivityAt ?? .distantPast
            )
            if effectiveLastActivity > hudDeck[index].lastActivityDate {
                hudDeck[index].lastActivityDate = effectiveLastActivity
            }

            let verdict = PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: activity.isExecuting,
                isCompleted: activity.isCompleted,
                hasExplicitTask: hasExplicitTask,
                hasInFlightTaskRequest: hasInFlightTask,
                shownAt: hudDeck[index].firstShownAt,
                lastActivityAt: effectiveLastActivity,
                completedAt: activity.completedAt,
                now: now
            )

            switch verdict {
            case .executing:
                hudDeck[index].isBusy = true
                hudDeck[index].isCompleted = false
                hudDeck[index].browserOperationEndedAt = nil
                if !activity.isExecuting && hasInFlightTask {
                    // Kept alive by an in-flight request elsewhere in the same task: re-check soon in case it finishes.
                    shortestWake = min(shortestWake ?? 2.0, 2.0)
                }
            case .hold(let remaining, let isBusy):
                hudDeck[index].isBusy = isBusy
                hudDeck[index].isCompleted = activity.isCompleted
                hudDeck[index].browserOperationEndedAt = activity.completedAt ?? activity.lastEndedAt
                shortestWake = min(shortestWake ?? remaining, remaining)
            case .expireIdle:
                if isHUDManuallyPinned {
                    if hudDeck[index].isBusy {
                        hudDeck[index].isBusy = false
                        engine.chromeBridge.endIdleTabControlIfNotExecuting(operation)
                    }
                } else {
                    expiringCards.append((hudDeck[index].id, operation, true))
                }
            case .expireCompleted:
                expiringCards.append((hudDeck[index].id, operation, false))
            }
        }

        // Also track active bridge sessions not currently in the HUD deck (e.g. user dismissed the preview or a fast
        // command ended before producing a frame) so their idle timeout still retires them and clears the Chrome pill.
        for (operation, activity) in active where !deckOperations.contains(operation) {
            let heartbeat = engine.taskHeartbeat(for: activity.taskId, now: now)
            let hasExplicitTask = activity.taskId != nil && heartbeat?.isRunning == true
            let hasInFlightTask = heartbeat?.hasInFlightRequests == true
            let effectiveLastActivity = max(
                activity.lastEndedAt ?? activity.lastActivityAt,
                heartbeat?.lastActivityAt ?? .distantPast
            )
            let verdict = PreviewCardLifecycle.evaluateBrowserSession(
                isExecuting: activity.isExecuting,
                isCompleted: activity.isCompleted,
                hasExplicitTask: hasExplicitTask,
                hasInFlightTaskRequest: hasInFlightTask,
                shownAt: activity.startedAt,
                lastActivityAt: effectiveLastActivity,
                completedAt: activity.completedAt,
                now: now
            )
            switch verdict {
            case .executing:
                if !activity.isExecuting && hasInFlightTask {
                    shortestWake = min(shortestWake ?? 2.0, 2.0)
                }
            case .hold(let remaining, _):
                shortestWake = min(shortestWake ?? remaining, remaining)
            case .expireIdle:
                engine.chromeBridge.retirePreviewSession(operation, endTabControlIfIdle: true, notify: false)
            case .expireCompleted:
                engine.chromeBridge.retirePreviewSession(operation, endTabControlIfIdle: false, notify: false)
            }
        }

        var expiredIds: Set<String> = []
        for entry in expiringCards {
            // Race guard: if a new command resumed executing on this tab just before retirement, keep the card.
            if engine.chromeBridge.retirePreviewSession(
                entry.operation,
                endTabControlIfIdle: entry.endTabControlIfIdle,
                notify: false
            ) {
                expiredIds.insert(entry.cardId)
            }
        }

        browserLingerTask?.cancel()
        browserLingerTask = nil
        if let shortestWake {
            browserLingerTask = Task { @MainActor [weak self] in
                // A hair past the due time, so the session is due when this runs.
                try? await Task.sleep(for: .seconds(shortestWake + 0.05))
                guard !Task.isCancelled else { return }
                self?.reconcileBrowserPreview()
            }
        }

        let leavingIds = leaveNowIds.union(expiredIds)
        if !leavingIds.isEmpty {
            // The last card leaves in the normal course (nothing private, stopped or paused): fade the preview out with
            // its picture still on it, and let hideHUD clear the deck once it is gone. Removing it first would leave a
            // blank card, at another size, to fade out.
            if leaveNowIds.isEmpty, !hudDeck.contains(where: { !leavingIds.contains($0.id) }),
               isHUDVisible, !isHUDManuallyPinned, !status.killSwitchTripped, status.policy != .paused {
                isAgentBusy = false
                clearActivityIndicator()
                clearOverlay()
                hideHUD(userInitiated: false)
                return
            }
            let removeLeaving = { self.hudDeck.removeAll { leavingIds.contains($0.id) } }
            if hudDeck.contains(where: { !leavingIds.contains($0.id) }) {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { removeLeaving() }
            } else {
                removeLeaving()
            }
        }

        let nowBusy = hudDeck.contains(where: \.isBusy)
        isAgentBusy = nowBusy
        if nowBusy {
            pulseActivityIndicator()
        } else if !leavingIds.isEmpty {
            clearActivityIndicator()
        }

        guard let front, front != hudDeck.first?.browserOperation else { return }
        clearOverlay()
        videoSink.reset()
        syncFrontCardToUI()
        if hudDeck.isEmpty && isHUDVisible && !isHUDManuallyPinned && !status.killSwitchTripped {
            hideHUD(userInitiated: false)
        } else {
            syncLiveStream()
        }
    }

    nonisolated private func decodeBrowserFrame(
        _ operation: BrowserPreviewOperation,
        frame: ChromeExtensionBridge.CachedBrowserFrame
    ) {
        let receivedAt = ProcessInfo.processInfo.systemUptime
        Self.browserFrameDecodeQueue.async { [weak self] in
            let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(frame.jpegData as CFData, options as CFDictionary),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            Task { @MainActor [weak self] in
                self?.handleDecodedBrowserFrame(operation, frame: frame, image: image, receivedAt: receivedAt)
            }
        }
    }

    private func handleDecodedBrowserFrame(
        _ operation: BrowserPreviewOperation,
        frame: ChromeExtensionBridge.CachedBrowserFrame,
        image: CGImage,
        receivedAt: TimeInterval
    ) {
        guard !isHandoffPreviewPrivate, receivedAt >= previewPrivacyBoundary,
              !engine.isKillSwitchTripped(), engine.getGovernancePolicy() != .paused,
              !dismissedBrowserOperations.contains(operation) else { return }

        let firstFrame = !hudDeck.contains { $0.browserOperation == operation }
        if firstFrame { reconcileBrowserPreview() }
        guard let activity = engine.chromeBridge.browserPreviewActivity(for: operation) else { return }

        let id = "browser:\(operation.connectionId):\(operation.tabId)"
        let title = frame.title.isEmpty ? "Chrome (\(frame.profileName))" : frame.title
        let width = frame.viewportWidth
        let height = frame.viewportHeight
        let bounds = ScreenRect(x: 0, y: 0, width: Double(width), height: Double(height))
        if !firstFrame, let front = hudDeck.first, BrowserFrontFrame.canBypassDeck(
            isFrontOperation: front.id == id && front.browserOperation == operation,
            cardHasPreview: front.previewImage != nil,
            card: front.frontFrameMetadata,
            frame: BrowserFrontFrame.Metadata(
                title: title, url: frame.url, profile: frame.profileName, tabId: operation.tabId,
                isBusy: !activity.isCompleted, isInputBlocked: activity.isBlockedByUser,
                isCompleted: activity.isCompleted, taskId: activity.taskId, agentName: activity.agentName,
                aspect: HUDSessionCard.stabilizedAspect(front.stablePreviewAspect, for: image).map(Double.init)
            )
        ) {
            // Nothing the deck shows changed: only the live preview needs this frame (BrowserFrontFrame).
            frontFrame = FrontBrowserFrame(cardId: id, image: image, sourceBounds: bounds)
        } else {
            // The deck takes this frame, which is newer than any kept aside for the card.
            if frontFrame?.cardId == id { discardFrontFrame() }
            upsertHUDCard(
                id: id, isBrowser: true, browserProfile: frame.profileName, browserTabId: operation.tabId,
                browserUrl: frame.url, browserOperation: operation, title: title, previewImage: image,
                sourceBounds: bounds, isBusy: !activity.isCompleted, isBrowserInputBlocked: activity.isBlockedByUser,
                isCompleted: activity.isCompleted, taskId: activity.taskId, agentName: activity.agentName,
                refreshAgentActivity: firstFrame
            )
        }
        if firstFrame {
            isAgentBusy = hudDeck.contains(where: \.isBusy)
            if !activity.isCompleted {
                pulseActivityIndicator()
            }
            deckCardDidRecordActivity(cardId: id)
            // Arm the session timer immediately if the operation already transitioned to `.waiting` or `.completed`
            // before its first frame finished decoding.
            reconcileBrowserPreview()
        }
        if hudDeck.first?.browserOperation == operation {
            showingFrozenBrowserFrame = true
            // A published property announces every assignment, even of the value it holds, and rebuilds the preview.
            if !isBrowserStreamActive { isBrowserStreamActive = true }
            syncLiveStream()
            videoSink.pushCGImage(image, sourceBounds: bounds, sourceName: title)
        }
        let recentlyDismissed = lastUserDismissDate.map { Date().timeIntervalSince($0) < 4 } ?? false
        if autoShowHUDOnActivity && (!isHUDVisible || isHUDFadingOut) && !recentlyDismissed {
            showHUD(manual: false)
        }
    }

    private func handleBrowserPreviewCursor(_ operation: BrowserPreviewOperation, event: BrowserCursorEvent) {
        guard !isHandoffPreviewPrivate, !engine.isKillSwitchTripped(), engine.getGovernancePolicy() != .paused,
              engine.chromeBridge.browserPreviewActivity(for: operation)?.isBlockedByUser == false,
              let card = hudDeck.first(where: { $0.browserOperation == operation }) else { return }
        let point = CGPoint(x: event.x, y: event.y)
        upsertHUDCard(id: card.id, isBrowser: true, cursorPoint: point, refreshAgentActivity: false)
        guard hudDeck.first?.browserOperation == operation else { return }
        virtualAgentMoveTask?.cancel()
        virtualAgentEventTarget = nil
        virtualAgentPoint = point
        if event.phase == "click" { virtualClickPulseId = UUID() }
        scheduleVirtualAgentFade()
    }
}
