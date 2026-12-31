import Darwin
import Foundation
import os
import UseMacProtocol

/// Lightweight thread-safe pool of compact `JSONEncoder` and `JSONDecoder` instances for wire frames.
/// Each instance is exclusively owned by a single caller while borrowed.
internal final class JSONCoderPool: @unchecked Sendable {
    // @unchecked: `lock` guards `encoders` and `decoders`; instances are never shared concurrently.
    static let shared = JSONCoderPool()

    private let lock = NSLock()
    private var encoders: [JSONEncoder] = []
    private var decoders: [JSONDecoder] = []
    private let maxPooled = 8

    func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = borrowEncoder()
        defer { returnEncoder(encoder) }
        return try encoder.encode(value)
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = borrowDecoder()
        defer { returnDecoder(decoder) }
        return try decoder.decode(type, from: data)
    }

    private func borrowEncoder() -> JSONEncoder {
        lock.lock()
        let existing = encoders.popLast()
        lock.unlock()
        if let existing {
            return existing
        }
        // Compact wire JSON (no pretty printing or key sorting).
        return JSONEncoder()
    }

    private func returnEncoder(_ encoder: JSONEncoder) {
        lock.lock()
        if encoders.count < maxPooled {
            encoders.append(encoder)
        }
        lock.unlock()
    }

    private func borrowDecoder() -> JSONDecoder {
        lock.lock()
        let existing = decoders.popLast()
        lock.unlock()
        return existing ?? JSONDecoder()
    }

    private func returnDecoder(_ decoder: JSONDecoder) {
        lock.lock()
        if decoders.count < maxPooled {
            decoders.append(decoder)
        }
        lock.unlock()
    }
}

/// Per-key drop-if-busy latest-frame coalescer.
/// While a worker is busy processing a frame for `key`, newer frames overwrite a single pending slot
/// (dropping superseded intermediate frames) so bursts never accumulate memory or decode backlog.
public final class LatestFrameCoalescer<Key: Hashable & Sendable, Frame: Sendable>: @unchecked Sendable {
    // @unchecked: `lock` guards `inFlight` and `pending`.
    private let lock = NSLock()
    private var inFlight: Set<Key> = []
    private var pending: [Key: Frame] = [:]

    public init() {}

    /// Submits `frame` for `key`. Returns `shouldStart == true` when no worker is currently draining `key`,
    /// or `shouldStart == false` when the active worker will pick up this latest frame next.
    @discardableResult
    public func submit(_ frame: Frame, for key: Key) -> (shouldStart: Bool, droppedPending: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let dropped = pending.updateValue(frame, forKey: key) != nil
        if inFlight.contains(key) {
            return (false, dropped)
        }
        inFlight.insert(key)
        return (true, dropped)
    }

    /// Pops the newest pending frame for `key`, or marks `key` idle and returns `nil` when caught up.
    public func takeNext(for key: Key) -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        if let next = pending.removeValue(forKey: key) {
            return next
        }
        inFlight.remove(key)
        return nil
    }

    /// Discards unstarted pending frames for `key` (or all keys when `key == nil`).
    public func clearPending(for key: Key? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let key {
            pending.removeValue(forKey: key)
        } else {
            pending.removeAll()
        }
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    public var inFlightCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlight.count
    }
}

public enum UnixSocketClientError: Error, LocalizedError, Sendable {
    case pathTooLong(String, maxBytes: Int)
    case untrustedSocket(String)
    case socketCreationFailed(Int32)
    case connectionFailed(String, Int32)
    case timeout
    case disconnected
    case encodingFailed(String)
    case decodingFailed(String)
    case sendFailed(Int32)
    case receiveFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case let .pathTooLong(path, maxBytes):
            return "Unix socket path exceeds maximum length (\(maxBytes) bytes): \(path)"
        case let .untrustedSocket(path):
            return "Refusing to connect: socket is not owned by the expected user: \(path)"
        case let .socketCreationFailed(code):
            return "Failed to create Unix socket: \(String(cString: strerror(code))) (errno \(code))"
        case let .connectionFailed(path, code):
            return "Failed to connect to \(path): \(String(cString: strerror(code))) (errno \(code))"
        case .timeout:
            return "Timed out waiting for daemon response"
        case .disconnected:
            return "Daemon closed the socket connection"
        case let .encodingFailed(message):
            return "Failed to encode RPC request: \(message)"
        case let .decodingFailed(message):
            return "Failed to decode RPC response: \(message)"
        case let .sendFailed(code):
            return "Failed to write to Unix socket: \(String(cString: strerror(code))) (errno \(code))"
        case let .receiveFailed(code):
            return "Failed to read from Unix socket: \(String(cString: strerror(code))) (errno \(code))"
        }
    }

    fileprivate var isTransientConnectionDrop: Bool {
        switch self {
        case .disconnected:
            return true
        case let .sendFailed(code), let .receiveFailed(code):
            return code == EPIPE || code == ECONNRESET || code == ENOTCONN || code == EBADF
        default:
            return false
        }
    }
}

public final class UnixSocketClient: @unchecked Sendable {
    // @unchecked: `lock` guards `fd`, `readBuffer`, `readChunk`, and `responseDecoder`;
    // `connectionState` guards non-blocking connection/in-flight flags; every other stored property is a `let`.
    public static let maxResponseBytes = 64 * 1024 * 1024

    private static let ioQueue = DispatchQueue(
        label: "app.usemac.ipc.client.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private struct ConnectionState: Sendable {
        var connected = false
        var inFlight = false
    }

    private let socketPath: String
    private let timeoutMs: Int
    private let keepAlive: Bool
    private let expectedPeerUID: uid_t
    private let responseByteLimit: Int

    private let lock = NSLock()
    private let connectionState = OSAllocatedUnfairLock(initialState: ConnectionState())
    private var fd: Int32 = -1
    private var readBuffer = Data()
    private var readChunk = [UInt8](repeating: 0, count: 65536)
    private let responseDecoder = JSONDecoder()

    public convenience init(
        socketPath: String = UseMacDefaults.defaultSocketPath,
        timeoutMs: Int = 5000,
        keepAlive: Bool = true,
        expectedPeerUID: uid_t = getuid()
    ) {
        self.init(
            socketPath: socketPath,
            timeoutMs: timeoutMs,
            keepAlive: keepAlive,
            expectedPeerUID: expectedPeerUID,
            maxResponseBytes: Self.maxResponseBytes
        )
    }

    internal init(
        socketPath: String = UseMacDefaults.defaultSocketPath,
        timeoutMs: Int = 5000,
        keepAlive: Bool = true,
        expectedPeerUID: uid_t = getuid(),
        maxResponseBytes: Int
    ) {
        self.socketPath = socketPath
        self.timeoutMs = max(1, timeoutMs)
        self.keepAlive = keepAlive
        self.expectedPeerUID = expectedPeerUID
        self.responseByteLimit = max(1, maxResponseBytes)
    }

    deinit {
        close()
    }

    /// Lock-free (non-I/O-blocking) check of whether the client currently believes its socket is open.
    /// Safe to poll from timers/async contexts while a slow RPC holds the I/O lock.
    public var hasOpenConnection: Bool {
        connectionState.withLock { $0.connected }
    }

    /// Lock-free (non-I/O-blocking) check of whether an RPC exchange is currently holding the I/O lock.
    public var isRequestInFlight: Bool {
        connectionState.withLock { $0.inFlight }
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        let alive = isSocketAliveLocked()
        if !alive {
            connectionState.withLock { $0.connected = false }
        }
        return alive
    }

    @discardableResult
    public func ensureConnected() -> Bool {
        guard keepAlive else {
            return isDaemonReachable()
        }

        lock.lock()
        defer { lock.unlock() }

        if isSocketAliveLocked() {
            connectionState.withLock { $0.connected = true }
            return true
        }

        closeLocked()
        do {
            fd = try openAndConnectSocket(connectTimeoutMs: min(timeoutMs, 500))
            readBuffer.removeAll(keepingCapacity: true)
            connectionState.withLock { $0.connected = true }
            return true
        } catch {
            connectionState.withLock { $0.connected = false }
            return false
        }
    }

    /// Reconnects only when disconnected and no RPC is currently in flight, never contending on the I/O lock
    /// while connected or while an exchange is running.
    @discardableResult
    public func ensureConnectedIfDisconnected() -> Bool {
        let snapshot = connectionState.withLock { $0 }
        if snapshot.connected || snapshot.inFlight {
            return true
        }
        return ensureConnected()
    }

    /// Non-blocking async reconnect helper that executes socket connect/probe off Swift Concurrency's cooperative pool.
    /// When `onlyIfDisconnected` is true (or an RPC is currently in flight), returns immediately without touching the I/O lock.
    @discardableResult
    public func ensureConnectedAsync(onlyIfDisconnected: Bool = false) async -> Bool {
        let snapshot = connectionState.withLock { $0 }
        if snapshot.inFlight {
            return true
        }
        if onlyIfDisconnected && snapshot.connected {
            return true
        }
        return await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                let connected = onlyIfDisconnected ? self.ensureConnectedIfDisconnected() : self.ensureConnected()
                continuation.resume(returning: connected)
            }
        }
    }

    /// Executes `send(_:timeoutMs:)` on a dedicated non-cooperative background `DispatchQueue` so blocking
    /// `Darwin.write`/`Darwin.read` syscalls never starve Swift Concurrency's cooperative thread pool.
    public func sendAsync(
        _ request: RPCRequest,
        timeoutMs overrideTimeoutMs: Int? = nil
    ) async throws -> (response: RPCResponse, roundTripMs: Double) {
        try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                do {
                    let result = try self.send(request, timeoutMs: overrideTimeoutMs)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func isDaemonReachable() -> Bool {
        lock.lock()
        if keepAlive && isSocketAliveLocked() {
            lock.unlock()
            return true
        }
        lock.unlock()

        guard let probeFd = try? openAndConnectSocket(connectTimeoutMs: min(timeoutMs, 250)) else {
            return false
        }
        Darwin.close(probeFd)
        return true
    }

    public func send(_ request: RPCRequest) throws -> (response: RPCResponse, roundTripMs: Double) {
        try send(request, timeoutMs: nil)
    }

    public func send(_ request: RPCRequest, timeoutMs overrideTimeoutMs: Int?) throws -> (response: RPCResponse, roundTripMs: Double) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let effectiveTimeoutMs = overrideTimeoutMs.map { max(1, $0) } ?? self.timeoutMs

        var payload: Data
        do {
            payload = try JSONCoderPool.shared.encode(request)
            payload.append(0x0A)
        } catch {
            throw UnixSocketClientError.encodingFailed(error.localizedDescription)
        }

        lock.lock()
        connectionState.withLock { $0.inFlight = true }
        defer {
            connectionState.withLock { $0.inFlight = false }
            lock.unlock()
        }

        if !keepAlive {
            closeLocked()
        }

        let wasReused = keepAlive && (fd >= 0)
        if fd < 0 {
            fd = try openAndConnectSocket(connectTimeoutMs: effectiveTimeoutMs)
            readBuffer.removeAll(keepingCapacity: true)
            connectionState.withLock { $0.connected = true }
        }

        if overrideTimeoutMs != nil {
            applySocketTimeout(fd: fd, timeoutMs: effectiveTimeoutMs)
        }

        defer {
            if !keepAlive {
                closeLocked()
            } else if overrideTimeoutMs != nil, fd >= 0 {
                applySocketTimeout(fd: fd, timeoutMs: self.timeoutMs)
            }
        }

        do {
            let response = try performExchangeLocked(payload: payload)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            return (response, elapsedMs)
        } catch let error as UnixSocketClientError where wasReused && error.isTransientConnectionDrop {
            closeLocked()
            fd = try openAndConnectSocket(connectTimeoutMs: effectiveTimeoutMs)
            readBuffer.removeAll(keepingCapacity: true)
            connectionState.withLock { $0.connected = true }
            if overrideTimeoutMs != nil {
                applySocketTimeout(fd: fd, timeoutMs: effectiveTimeoutMs)
            }

            let response = try performExchangeLocked(payload: payload)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            return (response, elapsedMs)
        } catch {
            closeLocked()
            throw error
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    private func isSocketAliveLocked() -> Bool {
        guard fd >= 0 else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
        let polled = Darwin.poll(&pfd, 1, 0)
        if polled < 0 {
            return errno == EINTR
        }
        if polled == 0 {
            return true
        }
        if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
            return false
        }

        var byte: UInt8 = 0
        let peeked = Darwin.recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if peeked == 0 {
            return false
        }
        if peeked < 0 {
            let err = errno
            return err == EAGAIN || err == EWOULDBLOCK || err == EINTR
        }
        return true
    }

    private func closeLocked() {
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            fd = -1
        }
        connectionState.withLock { $0.connected = false }
        readBuffer.removeAll(keepingCapacity: false)
    }

    private func applySocketTimeout(fd: Int32, timeoutMs: Int) {
        let clamped = max(1, timeoutMs)
        var tv = timeval(
            tv_sec: clamped / 1000,
            tv_usec: __darwin_suseconds_t((clamped % 1000) * 1000)
        )
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &tv,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &tv,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }

    private func openAndConnectSocket(connectTimeoutMs: Int) throws -> Int32 {
        var st = Darwin.stat()
        if Darwin.lstat(socketPath, &st) == 0 {
            guard st.st_uid == expectedPeerUID else {
                throw UnixSocketClientError.untrustedSocket(socketPath)
            }
        }

        // The default socket lives in a private per-user folder; refuse it if that folder was replaced.
        let parentDir = (socketPath as NSString).deletingLastPathComponent
        var parentStat = Darwin.stat()
        if parentDir == UseMacDefaults.defaultSocketDirectory,
           Darwin.lstat(parentDir, &parentStat) == 0,
           !PrivateSocketDirectory.isTrusted(atPath: parentDir, expectedUID: expectedPeerUID) {
            throw UnixSocketClientError.untrustedSocket(socketPath)
        }

        let sockFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sockFd >= 0 else {
            throw UnixSocketClientError.socketCreationFailed(errno)
        }

        var closeOnError = true
        defer {
            if closeOnError {
                Darwin.close(sockFd)
            }
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            sockFd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        applySocketTimeout(fd: sockFd, timeoutMs: connectTimeoutMs)

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)

        let utf8Bytes = Array(socketPath.utf8)
        let maxSunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8Bytes.count < maxSunPathSize else {
            throw UnixSocketClientError.pathTooLong(socketPath, maxBytes: maxSunPathSize - 1)
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8Bytes.enumerated() {
                buffer[index] = byte
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(sockFd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard res == 0 else {
            throw UnixSocketClientError.connectionFailed(socketPath, errno)
        }

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard Darwin.getpeereid(sockFd, &peerUID, &peerGID) == 0, peerUID == expectedPeerUID else {
            throw UnixSocketClientError.untrustedSocket(socketPath)
        }

        applySocketTimeout(fd: sockFd, timeoutMs: self.timeoutMs)

        closeOnError = false
        return sockFd
    }

    private func performExchangeLocked(payload: Data) throws -> RPCResponse {
        try writeAllLocked(payload)
        let lineData = try readLineLocked()
        do {
            return try responseDecoder.decode(RPCResponse.self, from: lineData)
        } catch {
            throw UnixSocketClientError.decodingFailed(error.localizedDescription)
        }
    }

    private func writeAllLocked(_ data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            let totalBytes = rawBuffer.count

            while totalWritten < totalBytes {
                let ptr = basePtr.advanced(by: totalWritten)
                let written = Darwin.write(fd, ptr, totalBytes - totalWritten)
                if written < 0 {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        throw UnixSocketClientError.timeout
                    }
                    throw UnixSocketClientError.sendFailed(err)
                }
                if written == 0 {
                    throw UnixSocketClientError.disconnected
                }
                totalWritten += written
            }
        }
    }

    private func readLineLocked() throws -> Data {
        var searchOffset = 0

        while true {
            let searchStart = readBuffer.index(readBuffer.startIndex, offsetBy: searchOffset)
            if let newlineIndex = readBuffer[searchStart...].firstIndex(of: 0x0A) {
                let lineLength = readBuffer.distance(from: readBuffer.startIndex, to: newlineIndex)
                if lineLength > responseByteLimit {
                    closeLocked()
                    throw UnixSocketClientError.decodingFailed("Response exceeds 64 MiB")
                }
                var lineData = readBuffer.subdata(in: readBuffer.startIndex..<newlineIndex)
                readBuffer.removeSubrange(readBuffer.startIndex...newlineIndex)
                if lineData.last == 0x0D {
                    lineData.removeLast()
                }
                return lineData
            }

            if readBuffer.count > responseByteLimit {
                closeLocked()
                throw UnixSocketClientError.decodingFailed("Response exceeds 64 MiB")
            }

            searchOffset = readBuffer.count

            let chunkCount = readChunk.count
            let bytesRead = readChunk.withUnsafeMutableBufferPointer { buf in
                Darwin.read(fd, buf.baseAddress!, chunkCount)
            }
            if bytesRead < 0 {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw UnixSocketClientError.timeout
                }
                throw UnixSocketClientError.receiveFailed(err)
            }
            if bytesRead == 0 {
                throw UnixSocketClientError.disconnected
            }

            readBuffer.append(contentsOf: readChunk[..<bytesRead])
        }
    }
}
