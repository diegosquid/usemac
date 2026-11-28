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
    // MARK: - Overlay Events

    func updateRestrictedWindowOverlay(
        for item: LiveActivityItem,
        app: AppDescriptor?,
        isChromeBridgeActivity: Bool,
        canAct: Bool
    ) {
        let isChromium = app.map(Self.isChromium)
            ?? NativeBrowserSiteRules.isChromiumApp(bundleId: item.bundleId, name: item.appName)
        switch RestrictedWindowIndicator.decide(
            for: item,
            isChromeBridgeActivity: isChromeBridgeActivity,
            isChromiumApp: isChromium,
            canAct: canAct,
            currentTaskId: restrictedWindowOverlay?.taskId
        ) {
        case .clear:
            clearRestrictedWindowOverlay()
        case .show(let step):
            guard let bounds = item.windowBounds, let pid = app?.pid ?? item.appPid, pid > 0 else { return }
            let windowId = item.windowId ?? app?.windowId ?? WindowResolver.withTaskPinScope(item.taskId) {
                WindowResolver.targetWindowID(pid: pid)
            }
            let frame = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
            guard Self.canDrawRestrictedWindowOverlay(frame: frame, pid: pid, windowId: windowId) else {
                clearRestrictedWindowOverlay()
                return
            }
            restrictedWindowOverlay = RestrictedWindowOverlayState(
                pid: pid, windowId: windowId, frame: bounds, step: step, taskId: item.taskId, isVisibleOnScreen: true
            )
            monitorRestrictedWindowOverlay(frame: frame, pid: pid, windowId: windowId)
        case .ignore:
            break
        }
    }

    private static func canDrawRestrictedWindowOverlay(frame: CGRect, pid: Int32, windowId: CGWindowID?) -> Bool {
        guard WindowResolver.isRectVisible(frame, pid: pid, windowId: windowId) else { return false }
        // A single visible probe is not enough for a panel above other apps. Recheck the frame and
        // reject overlapping windows in front of it, ignoring our own overlay and HUD panels.
        let level = NSWindow.Level.statusBar.rawValue
        let windows = WindowResolver.onScreenWindows(upToLayer: level)
        guard let targetIndex = windows.firstIndex(where: {
            $0.pid == pid && $0.layer == 0 && $0.frame.integral == frame.integral
                && (windowId == nil || $0.windowId == windowId)
        }) else { return false }
        let overlayPID = ProcessInfo.processInfo.processIdentifier
        return !windows[..<targetIndex].contains { window in
            !(window.pid == overlayPID && window.layer > 0) && !window.frame.intersection(frame).isEmpty
        }
    }

    private func monitorRestrictedWindowOverlay(frame: CGRect, pid: Int32, windowId: CGWindowID?) {
        restrictedOverlayClearTask?.cancel()
        restrictedOverlayClearTask = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            let expiresAt = clock.now + .seconds(RestrictedWindowIndicator.lingerSeconds)
            // The browser can move, minimize, or become covered between live activity events.
            while !Task.isCancelled {
                try? await clock.sleep(until: min(expiresAt, clock.now + .milliseconds(100)))
                guard !Task.isCancelled, let self else { return }
                if clock.now >= expiresAt || !Self.canDrawRestrictedWindowOverlay(frame: frame, pid: pid, windowId: windowId) {
                    self.clearRestrictedWindowOverlay()
                    return
                }
            }
        }
    }

    func clearRestrictedWindowOverlay() {
        restrictedOverlayClearTask?.cancel()
        restrictedOverlayClearTask = nil
        if restrictedWindowOverlay != nil {
            restrictedWindowOverlay = nil
        }
    }

    public func handleOverlayEvent(_ event: OverlayVisualEvent) {
        switch event {
        case .highlightElement(let rect, let label, let role, let durationMs, let pid, let windowId):
            highlightClearTask?.cancel()
            let cursorPoint = CGPoint(x: rect.centerX, y: rect.centerY)
            let target = pid.map { pid in
                OverlayTargetWindow(
                    pid: pid,
                    windowId: windowId,
                    isVisibleOnScreen: WindowResolver.isRectVisible(
                        CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
                        pid: pid,
                        windowId: windowId.map { CGWindowID($0) }
                    ),
                    anchor: cursorPoint
                )
            }
            highlightTarget = target
            highlightedRect = rect
            highlightLabel = label
            highlightRole = role
            virtualAgentMoveTask?.cancel()
            virtualAgentEventTarget = target
            virtualAgentPoint = cursorPoint
            virtualAgentLabel = friendlyCursorLabel(from: label) ?? String(localized: "Inspecting")
            scheduleVirtualAgentFade()

            let clampedMs = max(200, durationMs)
            highlightClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(clampedMs) * 1_000_000)
                guard !Task.isCancelled else { return }
                self?.highlightedRect = nil
                self?.highlightLabel = nil
                self?.highlightRole = nil
                self?.highlightTarget = nil
            }

        case .pulsePoint(let x, let y, let label, let pid, let windowId):
            pulseClearTask?.cancel()
            let point = CGPoint(x: x, y: y)
            let target = pid.map { pid in
                OverlayTargetWindow(
                    pid: pid,
                    windowId: windowId,
                    isVisibleOnScreen: WindowResolver.isPointVisible(
                        point,
                        pid: pid,
                        windowId: windowId.map { CGWindowID($0) }
                    ),
                    anchor: point
                )
            }
            let pulse = OverlayPulse(x: x, y: y, label: label, isVisibleOnScreen: target?.isVisibleOnScreen ?? true)
            pulsePoint = pulse
            virtualAgentMoveTask?.cancel()
            virtualAgentEventTarget = target
            virtualAgentPoint = point
            virtualAgentLabel = friendlyCursorLabel(from: label)
            virtualClickPulseId = UUID()
            scheduleVirtualAgentFade()

            pulseClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 950_000_000)
                guard !Task.isCancelled else { return }
                if self?.pulsePoint?.id == pulse.id {
                    self?.pulsePoint = nil
                }
            }

        case .agentBanner:
            break

        case .clear:
            clearOverlay()
        }
    }

    public func clearOverlay() {
        clearRestrictedWindowOverlay()
        highlightClearTask?.cancel()
        pulseClearTask?.cancel()
        virtualAgentFadeTask?.cancel()
        virtualAgentMoveTask?.cancel()
        highlightedRect = nil
        highlightLabel = nil
        highlightRole = nil
        highlightTarget = nil
        pulsePoint = nil
        virtualAgentPoint = nil
        virtualAgentLabel = nil
        virtualAgentEventTarget = nil
        virtualClickPulseId = nil
    }
}
