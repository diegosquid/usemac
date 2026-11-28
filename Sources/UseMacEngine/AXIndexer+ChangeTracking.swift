import ApplicationServices
import CoreGraphics
import Foundation
import UseMacProtocol

private func axObserverNotificationCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let indexer = Unmanaged<AXIndexer>.fromOpaque(refcon).takeUnretainedValue()
    var pid: pid_t = 0
    if AXUIElementGetPid(element, &pid) == .success, pid > 0 {
        indexer.recordChange(pid: pid)
    } else {
        indexer.markDirtyAll()
    }
}

extension AXIndexer {
    /// Monotonic count of AX notifications received for `pid`. Used to tell whether an action changed anything.
    public func changeCount(pid: Int32) -> UInt64 {
        currentGeneration(pid: pid)
    }

    /// Current AX change generation for `pid`, ensuring an observer is installed when possible.
    public func currentGeneration(pid: pid_t) -> UInt64 {
        if pid > 0 {
            ensureObserver(for: pid)
        }
        lock.lock()
        defer { lock.unlock() }
        return changeCounters[pid] ?? 0
    }

    /// Whether an `AXObserver` is currently attached for `pid`.
    internal func hasObserver(for pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return observers[pid] != nil
    }

    /// Suspends until an AX notification advances `pid`'s generation beyond `sinceGeneration`, or `timeoutMs`
    /// elapses. Woken directly by `recordChange(pid:)` via `CheckedContinuation` (2–5 ms wake latency).
    public func waitForChange(pid: pid_t, sinceGeneration: UInt64, timeoutMs: Int) async -> Bool {
        if pid > 0 {
            ensureObserver(for: pid)
        }
        if hasGenerationAdvanced(pid: pid, since: sinceGeneration) {
            return true
        }

        let clampedMs = max(0, timeoutMs)
        if clampedMs == 0 {
            return false
        }

        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                registerChangeWaiter(
                    pid: pid,
                    id: waiterId,
                    sinceGeneration: sinceGeneration,
                    timeoutMs: clampedMs,
                    cancelled: Task.isCancelled,
                    continuation: continuation
                )
            }
        } onCancel: { [weak self] in
            self?.timeoutWaiter(pid: pid, id: waiterId)
        }
    }

    private func hasGenerationAdvanced(pid: Int32, since: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (changeCounters[pid] ?? 0) != since
    }

    private func registerChangeWaiter(
        pid: Int32,
        id: UUID,
        sinceGeneration: UInt64,
        timeoutMs: Int,
        cancelled: Bool,
        continuation: CheckedContinuation<Bool, Never>
    ) {
        var immediateResult: Bool?
        lock.lock()
        if (changeCounters[pid] ?? 0) != sinceGeneration {
            immediateResult = true
        } else if cancelled {
            immediateResult = false
        } else {
            let timer = DispatchWorkItem { [weak self] in
                self?.timeoutWaiter(pid: pid, id: id)
            }
            changeWaiters[pid, default: []].append(
                ChangeWaiter(
                    id: id,
                    sinceGeneration: sinceGeneration,
                    continuation: continuation,
                    timer: timer
                )
            )
            DispatchQueue.global(qos: .userInteractive).asyncAfter(
                deadline: .now() + .milliseconds(timeoutMs),
                execute: timer
            )
        }
        lock.unlock()

        if let immediateResult {
            continuation.resume(returning: immediateResult)
        }
    }

    private func timeoutWaiter(pid: Int32, id: UUID) {
        var cont: CheckedContinuation<Bool, Never>?
        var changed = false
        lock.lock()
        if var list = changeWaiters[pid], let idx = list.firstIndex(where: { $0.id == id }) {
            let waiter = list.remove(at: idx)
            if list.isEmpty {
                changeWaiters.removeValue(forKey: pid)
            } else {
                changeWaiters[pid] = list
            }
            waiter.timer?.cancel()
            cont = waiter.continuation
            changed = (changeCounters[pid] ?? 0) != waiter.sinceGeneration
        }
        lock.unlock()
        cont?.resume(returning: changed)
    }

    public func invalidate(pid: Int32? = nil) {
        lock.lock()
        markDirtyLocked(pid: pid)
        lock.unlock()
    }

    private func markDirtyLocked(pid: Int32?) {
        for key in cache.keys where pid == nil || key.pid == pid {
            cache[key]?.dirty = true
        }
    }

    internal func recordChange(pid: Int32) {
        var woken: [ChangeWaiter] = []
        lock.lock()
        markDirtyLocked(pid: pid)
        let nextGen = (changeCounters[pid] ?? 0) &+ 1
        changeCounters[pid] = nextGen
        if let list = changeWaiters[pid] {
            var remaining: [ChangeWaiter] = []
            for waiter in list {
                if nextGen != waiter.sinceGeneration {
                    woken.append(waiter)
                } else {
                    remaining.append(waiter)
                }
            }
            if remaining.isEmpty {
                changeWaiters.removeValue(forKey: pid)
            } else {
                changeWaiters[pid] = remaining
            }
        }
        lock.unlock()

        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    internal func markDirtyAll() {
        var woken: [ChangeWaiter] = []
        lock.lock()
        markDirtyLocked(pid: nil)
        let changedPids = Set(cache.keys.map(\.pid)).union(changeWaiters.keys)
        for pid in changedPids {
            changeCounters[pid, default: 0] &+= 1
            if let list = changeWaiters.removeValue(forKey: pid) {
                woken.append(contentsOf: list)
            }
        }
        lock.unlock()

        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    private func ensureObserverRunLoop() -> CFRunLoop? {
        observerRunLoopLock.lock()
        if let rl = observerRunLoop {
            observerRunLoopLock.unlock()
            return rl
        }
        if observerThreadStarted {
            observerRunLoopLock.unlock()
            return nil
        }
        observerThreadStarted = true
        observerRunLoopLock.unlock()

        let ready = DispatchSemaphore(value: 0)
        // The observer thread hands its run loop to this one; `lock` guards `runLoop`.
        final class RunLoopHandoff: @unchecked Sendable {
            let lock = NSLock()
            var runLoop: CFRunLoop?
        }
        let createdRunLoop = RunLoopHandoff()
        let thread = Thread {
            let rl = CFRunLoopGetCurrent()
            var ctx = CFRunLoopSourceContext()
            let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx)
            if let keepAlive {
                CFRunLoopAddSource(rl, keepAlive, .defaultMode)
            }
            createdRunLoop.lock.withLock { createdRunLoop.runLoop = rl }
            ready.signal()
            CFRunLoopRun()
            if let keepAlive {
                CFRunLoopRemoveSource(rl, keepAlive, .defaultMode)
            }
        }
        thread.name = "app.usemac.ax-observer"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = ready.wait(timeout: .now() + .seconds(2))

        observerRunLoopLock.lock()
        observerRunLoop = createdRunLoop.lock.withLock { createdRunLoop.runLoop }
        let result = observerRunLoop
        observerRunLoopLock.unlock()
        return result
    }

    func ensureObserver(for pid: Int32) {
        lock.lock()
        let alreadyRegistered = observers[pid] != nil
        lock.unlock()
        if alreadyRegistered { return }

        var observerRef: AXObserver?
        let createErr = AXObserverCreate(pid, axObserverNotificationCallback, &observerRef)
        guard createErr == .success, let observer = observerRef else {
            return
        }

        let axApp = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        for notification in Self.observedNotifications {
            _ = AXObserverAddNotification(observer, axApp, notification as CFString, refcon)
        }

        guard let targetRunLoop = ensureObserverRunLoop() else {
            return
        }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(targetRunLoop, source, .defaultMode)
        CFRunLoopWakeUp(targetRunLoop)

        lock.lock()
        if observers[pid] == nil {
            observers[pid] = observer
        } else {
            CFRunLoopRemoveSource(targetRunLoop, source, .defaultMode)
        }
        lock.unlock()
    }
}
