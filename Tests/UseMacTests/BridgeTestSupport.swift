import Foundation
import XCTest
@testable import UseMacEngine

let testExtensionOrigin = "chrome-extension://abcdefghijklmnopabcdefghijklmnop"

/// Hands a value that is not Sendable (the test case, a JSON dictionary, a reply closure) to the one `Task` that uses
/// it. @unchecked: only that task reads the value, and the test awaits or cancels the task.
final class TaskHandoff<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

enum BridgeTestError: Error, LocalizedError {
    case invalidURL
    case unexpectedMessageType(expected: String, actual: String?)
    case invalidChallenge
    case serverProofMismatch
    case unexpectedFrameFormat
    case receiveTimedOut(seconds: Double)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid bridge WebSocket URL"
        case .unexpectedMessageType(let expected, let actual):
            return "Expected WebSocket message type '\(expected)', got '\(actual ?? "<nil>")'"
        case .invalidChallenge:
            return "Challenge payload missing valid serverNonce or serverProof"
        case .serverProofMismatch:
            return "Bridge serverProof failed verification"
        case .unexpectedFrameFormat:
            return "Expected JSON object text frame on WebSocket"
        case .receiveTimedOut(let seconds):
            return "No WebSocket frame arrived within \(seconds) s"
        }
    }
}

func makeTemporaryBridgeKeyDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("usemac-bridge-key-\(UUID().uuidString)", isDirectory: true)
}

func waitForListeningPort(of bridge: ChromeExtensionBridge, timeoutMs: Int = 2000) async -> UInt16 {
    let iterations = max(1, timeoutMs / 15)
    for _ in 0..<iterations {
        let port = bridge.listeningPort
        if port != 0 {
            return port
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return bridge.listeningPort
}

func waitForBridgeCondition(
    timeoutMs: Int = 2000,
    intervalMs: Int = 15,
    _ condition: () -> Bool
) async -> Bool {
    let iterations = max(1, timeoutMs / max(1, intervalMs))
    for _ in 0..<iterations {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000)
    }
    return condition()
}

func openMockExtensionSocket(
    port: UInt16,
    origin: String? = testExtensionOrigin,
    session: URLSession? = nil
) throws -> URLSessionWebSocketTask {
    guard let url = URL(string: "ws://127.0.0.1:\(port)/usemac-bridge") else {
        throw BridgeTestError.invalidURL
    }
    var request = URLRequest(url: url)
    if let origin {
        request.setValue(origin, forHTTPHeaderField: "Origin")
    }
    let resolvedSession: URLSession
    let ownsSession: Bool
    if let session {
        resolvedSession = session
        ownsSession = false
    } else {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        resolvedSession = URLSession(configuration: config)
        ownsSession = true
    }
    let wsTask = resolvedSession.webSocketTask(with: request)
    wsTask.resume()
    if ownsSession {
        resolvedSession.finishTasksAndInvalidate()
    }
    return wsTask
}

func sendBridgeJSON(_ object: [String: Any], on wsTask: URLSessionWebSocketTask) async throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    guard let text = String(data: data, encoding: .utf8) else {
        throw BridgeTestError.unexpectedFrameFormat
    }
    try await wsTask.send(.string(text))
}

/// Answers the `tabs` lookup the bridge sends before a tab command (the site rules check, TargetRules) with an
/// empty tab list, so a mock that only knows its own commands does not wait for the lookup to time out.
/// Returns true when `request` was that lookup.
func answerTabsLookup(_ request: [String: Any], on wsTask: URLSessionWebSocketTask, profileName: String = "Diego") async -> Bool {
    guard (request["type"] as? String) == "request", (request["command"] as? String) == "tabs",
          let id = request["id"] as? String else { return false }
    try? await sendBridgeJSON(["type": "response", "id": id, "ok": true, "profileName": profileName, "tabs": [Any]()], on: wsTask)
    return true
}

func receiveBridgeJSON(from wsTask: URLSessionWebSocketTask) async throws -> [String: Any] {
    let message = try await wsTask.receiveWithin()
    guard case .string(let text) = message,
          let data = text.data(using: .utf8),
          let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw BridgeTestError.unexpectedFrameFormat
    }
    return obj
}

/// Set once by the watchdog of `receiveWithin`, read by the receiver.
private final class ReceiveWatchdogFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.lock()
        fired = true
        lock.unlock()
    }

    var hasFired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}

extension URLSessionWebSocketTask {
    /// The next frame, but not forever. `receive()` has no timeout of its own, so a connection that went quiet held a
    /// whole CI job until its time limit (38 minutes in `testBadHelloIsRejected`). When the time is up the socket is
    /// cancelled, which ends the wait, and the call throws `BridgeTestError.receiveTimedOut`.
    func receiveWithin(seconds: Double = 30) async throws -> URLSessionWebSocketTask.Message {
        let flag = ReceiveWatchdogFlag()
        let watchdog = Task { [self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            flag.fire()
            cancel(with: .goingAway, reason: nil)
        }
        defer { watchdog.cancel() }
        do {
            return try await receive()
        } catch {
            if flag.hasFired { throw BridgeTestError.receiveTimedOut(seconds: seconds) }
            throw error
        }
    }
}

/// Waits for the bridge to close `wsTask`. A frame is a failure, and so is a socket that stays open: the bridge
/// cancels the connection within 2 s of a rejected hello.
func assertBridgeSocketCloses(
    _ wsTask: URLSessionWebSocketTask,
    _ message: @autoclosure () -> String,
    seconds: Double = 20,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await wsTask.receiveWithin(seconds: seconds)
        XCTFail(message(), file: file, line: line)
    } catch BridgeTestError.receiveTimedOut {
        XCTFail("The socket was still open after \(seconds) s. \(message())", file: file, line: line)
    } catch {
        // Closed, as expected.
    }
}

func connectAuthenticatedMockExtension(
    port: UInt16,
    key: BridgeKey,
    profileName: String = "Chrome",
    tabCount: Int = 1,
    extensionVersion: String = "0.5.0",
    browser: String? = nil,
    instanceId: String? = nil,
    capabilities: [String]? = nil
) async throws -> URLSessionWebSocketTask {
    let wsTask = try openMockExtensionSocket(port: port, origin: testExtensionOrigin)
    do {
        let clientNonce = BridgeAuth.randomNonceHex()
        var hello: [String: Any] = [
            "type": "hello",
            "protocol": 2,
            "extensionVersion": extensionVersion,
            "profileName": profileName,
            "clientNonce": clientNonce,
            "hasKey": true
        ]
        // The browser family the extension reports (hello `browser`); older extensions send none.
        if let browser { hello["browser"] = browser }
        if let instanceId { hello["extensionInstanceId"] = instanceId }
        if let capabilities { hello["capabilities"] = capabilities }
        try await sendBridgeJSON(hello, on: wsTask)

        let challenge = try await receiveBridgeJSON(from: wsTask)
        guard (challenge["type"] as? String) == "challenge" else {
            throw BridgeTestError.unexpectedMessageType(expected: "challenge", actual: challenge["type"] as? String)
        }
        guard let serverNonce = challenge["serverNonce"] as? String,
              BridgeAuth.isNonceHex(serverNonce),
              let serverProof = challenge["serverProof"] as? String else {
            throw BridgeTestError.invalidChallenge
        }

        let expectedServerProof = BridgeAuth.serverProof(
            key: key,
            clientNonce: clientNonce,
            serverNonce: serverNonce
        )
        guard BridgeAuth.constantTimeEquals(serverProof, expectedServerProof) else {
            throw BridgeTestError.serverProofMismatch
        }

        let clientProof = BridgeAuth.clientProof(
            key: key,
            clientNonce: clientNonce,
            serverNonce: serverNonce
        )
        try await sendBridgeJSON([
            "type": "auth",
            "clientProof": clientProof
        ], on: wsTask)

        let ready = try await receiveBridgeJSON(from: wsTask)
        guard (ready["type"] as? String) == "ready" else {
            throw BridgeTestError.unexpectedMessageType(expected: "ready", actual: ready["type"] as? String)
        }

        try await sendBridgeJSON([
            "type": "profile_info",
            "profileName": profileName,
            "tabCount": tabCount
        ], on: wsTask)

        return wsTask
    } catch {
        wsTask.cancel(with: .goingAway, reason: nil)
        throw error
    }
}
