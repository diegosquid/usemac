import Foundation
import Network
import os
import UseMacProtocol

/// Keeps the bridge's listeners alive when a port is taken. The legacy port 49222 sits in macOS's ephemeral range
/// (49152–65535), so while UseMac is not running any app that asks for a free port can get it (on 2026-12-03 a
/// `cloudflared` tunnel did); the current port 23222 can still be taken by a program that names it. A listener
/// then fails with "Address already in use"; the bridge reports that in `listenerStatus()` (and so in
/// `usemac status`, `browser status` and the app) and binds that port again every `listenerRetryInterval` until
/// it is free.
extension ChromeExtensionBridge {
    /// One port's listener and what went wrong with it. Every field is guarded by the bridge's `lock`.
    final class ListenerSlot: @unchecked Sendable {
        let port: UInt16
        /// A port only older extensions dial: its failures are notes, not errors.
        let isLegacy: Bool
        var listener: NWListener?
        var ready = false
        var retry: DispatchWorkItem?
        var failure: ListenerFailure?

        init(port: UInt16, isLegacy: Bool) {
            self.port = port
            self.isLegacy = isLegacy
        }
    }

    public static let defaultListenerRetryInterval: TimeInterval = 5
    /// While the port stays taken, the process holding it is looked up again every this many attempts.
    static let portHolderRefreshAttempts = 12
    static let log = Logger(subsystem: "app.usemac", category: "chrome-bridge")

    struct ListenerFailure: Equatable, Sendable {
        var code: String
        var detail: String
        var portHolder: String?
        var attempts: Int
    }

    /// Seconds between bind attempts while the listener cannot bind. Tests shorten it.
    public var listenerRetryInterval: TimeInterval {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _listenerRetryInterval
        }
        set {
            lock.lock()
            _listenerRetryInterval = max(0.01, newValue)
            lock.unlock()
        }
    }

    /// Called when the listener starts failing, when what is known about the failure changes, and when it
    /// listens again.
    public var onListenerStateChanged: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onListenerStateChanged
        }
        set {
            lock.lock()
            _onListenerStateChanged = newValue
            lock.unlock()
        }
    }

    /// Names the process listening on a port ("cloudflared (pid 4242)"). Tests replace it.
    var portHolderLookup: @Sendable (UInt16) -> String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _portHolderLookup
        }
        set {
            lock.lock()
            _portHolderLookup = newValue
            lock.unlock()
        }
    }

    public func listenerStatus() -> ChromeBridgeListenerStatus {
        lock.lock()
        defer { lock.unlock() }
        let interval = _listenerRetryInterval
        func status(of slot: ListenerSlot) -> ChromeBridgeListenerStatus {
            ChromeBridgeListenerStatus(
                port: slot.port,
                listening: slot.ready,
                errorCode: slot.failure?.code,
                errorDetail: slot.failure?.detail,
                portHolder: slot.failure?.portHolder,
                failedAttempts: slot.failure?.attempts ?? 0,
                retryIntervalSeconds: slot.failure == nil ? nil : interval
            )
        }
        var primary = status(of: listenerSlots[0])
        primary.legacyPorts = listenerSlots.dropFirst().map(status(of:))
        return primary
    }

    /// The extension's own port cannot be bound, so no up-to-date extension can connect.
    var primaryListenerFailingLocked: Bool {
        listenerSlots[0].failure != nil
    }

    /// `failed` is the listener that failed, or nil when none could be created. A failure of a listener that was
    /// already replaced or stopped is ignored.
    func listenerDidFail(_ slot: ListenerSlot, listener failed: NWListener?, error: Error) {
        lock.lock()
        if let failed {
            guard slot.listener === failed else {
                lock.unlock()
                return
            }
            slot.listener = nil
            slot.ready = false
            if !slot.isLegacy {
                _listeningPort = 0
            }
        }
        lock.unlock()
        // The port-holder lookup runs `lsof`, so it stays off the caller's thread (`start()` runs on the main actor).
        queue.async { [weak self] in
            self?.recordListenerFailure(slot, error: error)
        }
    }

    private func recordListenerFailure(_ slot: ListenerSlot, error: Error) {
        let inUse = Self.isAddressInUse(error)
        let code = inUse ? ChromeBridgeListenerStatus.portInUseCode : ChromeBridgeListenerStatus.listenFailedCode
        let detail = Self.describe(error)

        lock.lock()
        guard wantsListening, slot.listener == nil else {
            lock.unlock()
            return
        }
        let previous = slot.failure
        let attempts = (previous?.attempts ?? 0) + 1
        let lookup = _portHolderLookup
        lock.unlock()

        var holder = previous?.code == code ? previous?.portHolder : nil
        if inUse && slot.port != 0
            && (previous?.code != code || attempts % Self.portHolderRefreshAttempts == 0) {
            holder = lookup(slot.port)
        }
        let failure = ListenerFailure(code: code, detail: detail, portHolder: holder, attempts: attempts)

        lock.lock()
        guard wantsListening, slot.listener == nil else {
            lock.unlock()
            return
        }
        slot.failure = failure
        let interval = _listenerRetryInterval
        let retry = DispatchWorkItem { [weak self] in
            self?.startListener(slot)
        }
        slot.retry?.cancel()
        slot.retry = retry
        let changed = previous?.code != failure.code || previous?.portHolder != failure.portHolder
            || previous?.detail != failure.detail
        let handler = changed ? _onListenerStateChanged : nil
        lock.unlock()

        queue.asyncAfter(deadline: .now() + interval, execute: retry)
        if changed {
            let status = listenerStatus()
            let summary = slot.isLegacy
                ? status.legacyPorts.first { $0.port == slot.port }?.legacyProblemSummary
                : status.problemSummary
            Self.log.error("\(summary ?? detail, privacy: .public)")
        }
        handler?()
    }

    static func isAddressInUse(_ error: Error) -> Bool {
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            return code == .EADDRINUSE
        }
        if let posix = error as? POSIXError {
            return posix.code == .EADDRINUSE
        }
        return false
    }

    static func describe(_ error: Error) -> String {
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            return String(cString: strerror(code.rawValue))
        }
        return error.localizedDescription
    }
}

/// Finds which process holds a local TCP port, with `lsof`.
enum PortHolderLookup {
    static func describe(port: UInt16, timeout: TimeInterval = 2) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        // -F: one field per line (p = pid, c = command, n = address, T = TCP state).
        process.arguments = ["-nP", "-iTCP:\(port)", "-FpcnT"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        // lsof's output for one port is a few lines, well under the pipe's buffer, so it can finish before the read.
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return holder(fromLsofFields: String(decoding: data, as: UTF8.self), port: port)
    }

    /// "cloudflared (pid 4242)" for the process whose socket is bound to `port` locally, preferring a listener.
    /// Clients connected *to* the port (Chrome talking to a running bridge) are not holders.
    static func holder(fromLsofFields text: String, port: UInt16) -> String? {
        struct Candidate {
            let pid: String
            let command: String
            var listening = false
        }
        var candidates: [Candidate] = []
        var pid: String?
        var command = ""
        // The candidate added for the current file (`f` line), which its `TST=` line may mark as listening.
        var currentFileCandidate: Int?

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p":
                pid = value
                command = ""
                currentFileCandidate = nil
            case "c":
                command = value
            case "f":
                currentFileCandidate = nil
            case "n":
                let local = value.components(separatedBy: "->").first ?? value
                if let pid, local.hasSuffix(":\(port)") {
                    candidates.append(Candidate(pid: pid, command: command))
                    currentFileCandidate = candidates.count - 1
                }
            case "T":
                if value == "ST=LISTEN", let index = currentFileCandidate {
                    candidates[index].listening = true
                }
            default:
                break
            }
        }
        guard let chosen = candidates.first(where: \.listening) ?? candidates.first else { return nil }
        let commandName = chosen.command.isEmpty ? "a process" : chosen.command
        return "\(commandName) (pid \(chosen.pid))"
    }
}
