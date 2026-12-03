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

        // A card leaves when its operation ends, but a quick action would make the preview flash: fade in, fade out.
        // So a card whose operation ended normally is held for a moment (PreviewCardLifecycle). Anything else (stop,
        // pause, a tab that turned private or reserved, a lost session) takes its card down at once.
        var leaveNowIds: Set<String> = []
        var expiredIds: Set<String> = []
        var shortestHold: TimeInterval?
        var wentIdle = false
        for index in hudDeck.indices {
            guard let operation = hudDeck[index].browserOperation else { continue }
            guard privacyAllowed else { leaveNowIds.insert(hudDeck[index].id); continue }
            if active[operation] != nil { continue }
            guard engine.chromeBridge.browserPreviewMayLinger(after: operation) else {
                leaveNowIds.insert(hudDeck[index].id)
                continue
            }
            let endedAt = hudDeck[index].browserOperationEndedAt ?? now
            let remaining = PreviewCardLifecycle.browserCardLingerRemaining(
                shownAt: hudDeck[index].firstShownAt, endedAt: endedAt, now: now
            )
            guard remaining > 0 else { expiredIds.insert(hudDeck[index].id); continue }
            if hudDeck[index].browserOperationEndedAt == nil {
                hudDeck[index].browserOperationEndedAt = now
                hudDeck[index].isBusy = false
                wentIdle = true
            }
            shortestHold = min(shortestHold ?? remaining, remaining)
        }
        browserLingerTask?.cancel()
        browserLingerTask = nil
        if let shortestHold {
            browserLingerTask = Task { @MainActor [weak self] in
                // A hair past the due time, so the card is due when this runs.
                try? await Task.sleep(for: .seconds(shortestHold + 0.02))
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
        if !leavingIds.isEmpty || wentIdle {
            isAgentBusy = hudDeck.contains(where: \.isBusy)
        }
        for index in hudDeck.indices {
            guard let operation = hudDeck[index].browserOperation, let activity = active[operation] else { continue }
            guard hudDeck[index].isBrowserInputBlocked != activity.isBlockedByUser else { continue }
            hudDeck[index].isBrowserInputBlocked = activity.isBlockedByUser
            if activity.isBlockedByUser {
                hudDeck[index].cursorPoint = nil
                if index == 0 { clearOverlay() }
            }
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
        upsertHUDCard(
            id: id, isBrowser: true, browserProfile: frame.profileName, browserTabId: operation.tabId,
            browserUrl: frame.url, browserOperation: operation, title: title, previewImage: image,
            sourceBounds: bounds, isBusy: true, isBrowserInputBlocked: activity.isBlockedByUser,
            taskId: activity.taskId, agentName: activity.agentName,
            refreshAgentActivity: firstFrame
        )
        if firstFrame {
            isAgentBusy = true
            pulseActivityIndicator()
            deckCardDidRecordActivity(cardId: id)
        }
        if hudDeck.first?.browserOperation == operation {
            showingFrozenBrowserFrame = true
            isBrowserStreamActive = true
            syncLiveStream()
            videoSink.pushCGImage(image, sourceBounds: bounds, sourceName: title)
        }
        let recentlyDismissed = lastUserDismissDate.map { Date().timeIntervalSince($0) < 4 } ?? false
        if autoShowHUDOnActivity && !isHUDVisible && !recentlyDismissed {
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
