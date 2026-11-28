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

        engine.chromeBridge.onBrowserFrame = { [weak self] tabId, jpegData, viewportWidth, viewportHeight, profileName, title in
            self?.decodeBrowserFrame(
                tabId: tabId, jpegData: jpegData, width: viewportWidth, height: viewportHeight,
                profileName: profileName, title: title
            )
        }

        engine.chromeBridge.onBrowserCursor = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isAgentBusy,
                      let card = self.hudDeck.first(where: {
                          $0.isBrowser && $0.isBusy && $0.browserTabId == event.tabId
                      }) else { return }
                let profile = event.profileName ?? card.browserProfile ?? self.connectedBrowserProfiles.first?.profileName ?? "Chrome"
                let label: String?
                switch event.phase {
                case "click":
                    label = event.label ?? String(localized: "Clicking")
                case "type":
                    label = String(localized: "Typing…")
                case "scroll":
                    label = String(localized: "Scrolling")
                default:
                    label = event.label
                }
                let pt = CGPoint(x: event.x, y: event.y)
                self.upsertHUDCard(
                    id: card.id,
                    isBrowser: true,
                    browserProfile: profile,
                    browserTabId: event.tabId,
                    cursorPoint: pt,
                    cursorLabel: label,
                    refreshAgentActivity: false,
                    promote: true
                )
                // Another agent's cursor in a background tab only updates that tab's thumbnail.
                guard self.hudDeck.first?.id == card.id else { return }
                if event.phase == "click" {
                    self.virtualClickPulseId = UUID()
                }
                self.virtualAgentMoveTask?.cancel()
                self.virtualAgentPoint = pt
                self.virtualAgentLabel = label
                self.scheduleVirtualAgentFade()
            }
        }

        // A tab whose live stream paused (idle, or another tab took its streaming slot) is still part of the
        // task: keep its card with the last frame instead of dropping it from the deck.
        engine.chromeBridge.onBrowserStreamPaused = { [weak self] _, tabId in
            Task { @MainActor [weak self] in
                guard let self, self.hudDeck.first?.browserTabId == tabId else { return }
                self.isBrowserStreamActive = false
            }
        }

        engine.chromeBridge.onBrowserStreamStopped = { [weak self] profileName, tabId in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let tabId {
                    let resolvedProfile = profileName.isEmpty
                        ? (self.hudDeck.first(where: { $0.isBrowser && $0.browserTabId == tabId })?.browserProfile ?? self.connectedBrowserProfiles.first?.profileName ?? "Chrome")
                        : profileName
                    let cardId = Self.browserCardId(profile: resolvedProfile, tabId: tabId)
                    // Keep the front card while its completion check is visible, even if another agent is busy.
                    let preservingCompletion = self.hasCompletedHUDAction
                        && (self.hudDeck.first?.id == cardId || self.hudDeck.first?.browserTabId == tabId)
                    if !preservingCompletion {
                        let beforeCount = self.hudDeck.count
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            self.hudDeck.removeAll { card in
                                let matches = card.id == cardId || (card.isBrowser && card.browserTabId == tabId)
                                // A stop acknowledgement must not discard a pinned, settled card's last frame.
                                return matches && !card.isWaitingForHuman && !(self.isHUDManuallyPinned && !card.isBusy)
                            }
                        }
                        if self.hudDeck.count != beforeCount {
                            if self.hudDeck.isEmpty {
                                self.isBrowserStreamActive = false
                                self.showingFrozenBrowserFrame = false
                                if !self.isHUDManuallyPinned && self.isHUDVisible && !self.hasCompletedHUDAction && !self.status.killSwitchTripped {
                                    self.hideHUD(userInitiated: false)
                                }
                            } else {
                                self.syncFrontCardToUI()
                            }
                            return
                        }
                    }
                }
                if tabId == nil || self.hudDeck.first?.browserTabId == tabId {
                    self.isBrowserStreamActive = false
                }
                if !self.showingFrozenBrowserFrame {
                    self.syncLiveStream()
                }
            }
        }
    }

    /// Cards kept in the preview deck. The stack draws the front card and two behind it; the rest wait their turn.
    static let maxDeckCards = 12

    /// The browser card of the UseMac tab a Chrome window is showing (matched by title, as Chrome titles the
    /// window after its active tab), or the front browser card when the title does not settle it.
    func browserCard(shownIn app: AppDescriptor) -> HUDSessionCard? {
        let browserCards = hudDeck.filter { $0.isBrowser && $0.browserTabId != nil }
        let windowTitle = (app.windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !windowTitle.isEmpty, let match = browserCards.first(where: { !$0.title.isEmpty && windowTitle.hasPrefix($0.title) }) {
            return match
        }
        return browserCards.first
    }

    /// One card per Chrome tab: tab ids are unique within the browser, so an existing card for the tab is
    /// reused even when an activity names the profile differently (agents that omit `profile` get the
    /// placeholder "Browser"), instead of showing the same tab twice in the deck.
    func browserCardIdForTab(_ tabId: Int?) -> String? {
        guard let tabId else { return nil }
        return hudDeck.first(where: { $0.isBrowser && $0.browserTabId == tabId })?.id
    }

    /// Maps the placeholder profile names used before the extension answers ("Browser", "Chrome") to the
    /// connected profile when there is exactly one.
    func resolvedBrowserProfile(_ name: String) -> String {
        let placeholder = name.isEmpty || name.caseInsensitiveCompare("Browser") == .orderedSame
            || name.caseInsensitiveCompare("Chrome") == .orderedSame
        if placeholder, connectedBrowserProfiles.count == 1 {
            return connectedBrowserProfiles[0].profileName
        }
        return name
    }

    static func browserCardId(profile: String, tabId: Int?) -> String {
        if let tabId {
            return "browser:\(profile):\(tabId)"
        }
        return "browser:\(profile)"
    }

    nonisolated func decodeBrowserFrame(
        tabId: Int?, jpegData: Data, width: Int, height: Int, profileName: String, title: String
    ) {
        let receivedAt = ProcessInfo.processInfo.systemUptime
        Self.browserFrameDecodeQueue.async { [weak self] in
            let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(jpegData as CFData, options as CFDictionary),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            Task { @MainActor [weak self] in
                self?.handleDecodedBrowserFrame(
                    tabId: tabId, cgImage: cgImage, width: width, height: height,
                    profileName: profileName, title: title, receivedAt: receivedAt
                )
            }
        }
    }

    private func handleDecodedBrowserFrame(
        tabId: Int?,
        cgImage: CGImage,
        width: Int,
        height: Int,
        profileName: String,
        title: String,
        receivedAt: TimeInterval
    ) {
        guard !isHandoffPreviewPrivate, receivedAt >= previewPrivacyBoundary,
              isAgentBusy, !engine.isKillSwitchTripped(), status.policy != .paused else { return }
        let shownCardId = browserCardIdForTab(tabId)
        let cardId = shownCardId ?? Self.browserCardId(profile: profileName, tabId: tabId)
        let displayTitle = title.isEmpty ? "Chrome (\(profileName))" : title
        let bounds = ScreenRect(x: 0, y: 0, width: Double(width), height: Double(height))
        let aspect = width > 0 && height > 0 ? min(max(CGFloat(width) / CGFloat(height), 0.62), 2.15) : (268.0 / 172.0)
        let existing = hudDeck.first { $0.id == cardId }
        let tabActivity = existing == nil ? tabId.flatMap(latestActivityForBrowserFrame) : nil

        // Only the first frame may replace a pending card, without changing that card's activity or identity.
        let pendingIndex = tabId != nil && existing == nil
            ? pendingBrowserFramePlaceholder(profile: profileName, activity: tabActivity)
            : nil
        let initialActivity = pendingIndex == nil ? tabActivity : nil
        if let existing {
            guard existing.isBusy else { return }
        } else if pendingIndex == nil {
            // A first observation or step may precede its frame. Use the real action's identity and clock.
            guard let activity = initialActivity, !PreviewCardLifecycle.isIdleTimedOut(
                lastAgentActivity: Date(timeIntervalSince1970: Double(activity.timestampMs) / 1000),
                hasExplicitTask: activity.taskId != nil,
                now: Date()
            ) else { return }
        }
        upsertHUDCard(
            id: cardId,
            isBrowser: true,
            browserProfile: profileName,
            browserTabId: tabId,
            title: displayTitle,
            previewImage: cgImage,
            sourceBounds: bounds,
            aspectRatio: aspect,
            isBusy: initialActivity.map { _ in true },
            caption: initialActivity,
            taskId: initialActivity?.taskId,
            agentName: initialActivity?.agentName,
            refreshAgentActivity: false,
            replacingPlaceholderAt: pendingIndex,
            promote: initialActivity != nil
        )
        if initialActivity != nil { scheduleDeckSweepIfNeeded() }

        if hudDeck.first?.id == cardId {
            showingFrozenBrowserFrame = true
            if !isBrowserStreamActive {
                isBrowserStreamActive = true
                syncLiveStream()
            }
            videoSink.pushCGImage(
                cgImage,
                width: width,
                height: height,
                sourceBounds: bounds,
                sourceName: displayTitle
            )
        }

        let recentlyDismissed = lastUserDismissDate.map { Date().timeIntervalSince($0) < 4 } ?? false
        if autoShowHUDOnActivity && !isHUDVisible && !dismissedDuringActiveRun && !recentlyDismissed {
            showHUD(manual: false)
        }
    }

    private func latestActivityForBrowserFrame(tabId: Int) -> LiveActivityItem? {
        guard let index = liveActivities.lastIndex(where: {
            $0.browserTabId == tabId && $0.targetGuessed != true && Self.renewsIdleTimeout($0.kind)
        }) else { return nil }
        let activity = liveActivities[index]
        let finished = liveActivities.dropFirst(index + 1).contains { item in
            guard item.kind == .taskComplete else { return false }
            return item.browserTabId == tabId || item.taskTabIds?.contains(tabId) == true
                || (activity.taskId != nil && activity.taskId == item.taskId)
        }
        return finished ? nil : activity
    }

    func pendingBrowserFramePlaceholder(profile: String, activity: LiveActivityItem?) -> Int? {
        let now = Date()
        let candidates = hudDeck.indices.filter {
            let card = hudDeck[$0]
            guard card.isBrowser, card.isBusy, card.browserTabId == nil, let cardProfile = card.browserProfile else {
                return false
            }
            return resolvedBrowserProfile(cardProfile).caseInsensitiveCompare(profile) == .orderedSame
                && !PreviewCardLifecycle.isIdleTimedOut(
                    lastAgentActivity: card.lastActivityDate, hasExplicitTask: card.taskId != nil, now: now
                )
        }
        if let activity {
            return candidates.first { hudDeck[$0].taskId == activity.taskId }
        }
        return candidates.count == 1 ? candidates.first : nil
    }
}
