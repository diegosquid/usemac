import Foundation

extension UseMacEngineService {
    func scheduleCompletedTaskTabCleanup(
        _ completion: TaskTabRegistry.Completion, keep: Set<Int>, fallbackProfile: String?
    ) {
        let groups = Dictionary(grouping: completion.ownTabIds ?? []) { completion.tabProfiles[$0] }
        var legacy = Set<Int>()
        var queued = false
        let delay = ownedTabCleanupDelayNs
        let readyAt = Date(timeIntervalSinceNow: TimeInterval(delay) / 1_000_000_000)
        for (key, tabIds) in groups {
            // If a modern profile is offline, wait for its stable instance to reconnect. Never use a display-name
            // fallback to close these tabs in a different profile.
            guard let key, chromeBridge.canQueueTaskTabCleanup(profileKey: key) else {
                legacy.formUnion(tabIds)
                continue
            }
            taskTabs.queueTabCleanup(profileKey: key, tabIds: tabIds, keep: keep, readyAt: readyAt)
            queued = true
        }
        if queued {
            Task { [weak self] in
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                await self?.cleanUpPendingTaskTabs()
            }
        }
        if !legacy.subtracting(keep).isEmpty {
            scheduleOwnedTabCleanup(profile: fallbackProfile, keepTabIds: keep.sorted(), closeTabIds: legacy.sorted())
        }
    }

    func cleanUpPendingTaskTabs() async {
        guard !isKillSwitchTripped(), getGovernancePolicy() != .paused, !taskTabs.hasPendingBrowserOpen,
              stateLock.withLock({ () -> Bool in
                  guard !isCleaningUpTaskTabs else { return false }
                  isCleaningUpTaskTabs = true
                  return true
              }) else { return }
        defer { stateLock.withLock { isCleaningUpTaskTabs = false } }
        for (key, pending) in taskTabs.pendingTabCleanupByProfile() {
            guard let session = chromeBridge.scopedTabCleanupSession(profileKey: key),
                  !taskTabs.hasPendingBrowserOpen else { continue }
            let protected = protectedCleanupTabs()
            let release = pending.releaseTabIds.subtracting(protected)
            let close = pending.closeTabIds.subtracting(protected)
            let candidates = close.union(release)
            guard !candidates.isEmpty else { continue }
            let response = await chromeBridge.cleanUpTaskTabs(
                sessionId: session, tabIds: candidates.sorted(), protectedTabIds: [],
                releaseTabIds: release.sorted()
            )
            if response.ok {
                // A successfully inspected tab only needs retrying if the browser reports a transient guard.
                let deferred = (response.keptTabs ?? []).filter {
                    ["a download is still running", "download status unavailable", "the tab is in use",
                     "window focus unavailable", "the tab group changed"].contains($0.reason)
                }.map(\.tabId)
                taskTabs.forgetPendingCleanup(candidates.subtracting(deferred), profileKey: key)
            }
        }
    }

    private func protectedCleanupTabs() -> Set<Int> {
        let handoff = targetReservations.activeReservations.compactMap { reservation -> Int? in
            guard case .browser(_, let tabId) = reservation.primaryKey else { return nil }
            return tabId
        }
        return taskTabs.protectedTabIds().union(handoff)
    }
}
