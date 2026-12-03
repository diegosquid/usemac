import Darwin
import Foundation
import XCTest
@testable import UseMacEngine
import UseMacProtocol

/// The bridge's port (49222 in the app) is in macOS's ephemeral range, so another process can hold it when UseMac
/// starts. These tests hold a port with a plain BSD listener, as such a process would, and check that the bridge
/// reports it and binds as soon as the port is free.
final class ChromeBridgePortConflictTests: XCTestCase {
    private var keyDirectory: URL!

    override func setUp() {
        super.setUp()
        keyDirectory = makeTemporaryBridgeKeyDirectory()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: keyDirectory)
        super.tearDown()
    }

    func testOccupiedPortIsReportedAndTheBridgeListensOnceItIsFree() async throws {
        // Go programs such as cloudflared set SO_REUSEADDR on their listeners; the port is still taken.
        for reuseAddress in [false, true] {
            let blocker = try PortBlocker(reuseAddress: reuseAddress)
            let bridge = makeBridge(port: blocker.port)
            let changes = Counter()
            bridge.onListenerStateChanged = { changes.increment() }
            bridge.start()
            defer { bridge.stop() }

            let failed = await waitForBridgeCondition(timeoutMs: 3000) {
                bridge.listenerStatus().errorCode == ChromeBridgeListenerStatus.portInUseCode
            }
            XCTAssertTrue(failed, "reuseAddress=\(reuseAddress): the bridge should report the port as in use")
            let status = bridge.listenerStatus()
            XCTAssertFalse(status.listening)
            XCTAssertEqual(status.port, blocker.port)
            XCTAssertEqual(status.portHolder, "holder-stub (pid 4242)")
            XCTAssertEqual(status.retryIntervalSeconds, 0.05)
            let summary = try XCTUnwrap(status.problemSummary)
            XCTAssertTrue(summary.contains("127.0.0.1:\(blocker.port) is in use by holder-stub (pid 4242)"), summary)
            XCTAssertEqual(bridge.listeningPort, 0)
            XCTAssertGreaterThanOrEqual(changes.value, 1)

            // It keeps trying while the port stays taken, without reporting the same failure again.
            let retried = await waitForBridgeCondition(timeoutMs: 3000) { bridge.listenerStatus().failedAttempts >= 3 }
            XCTAssertTrue(retried)
            XCTAssertEqual(changes.value, 1)

            // Browser commands say why no extension is connected.
            let response = await bridge.tabs(BrowserTabsParams())
            XCTAssertEqual(response.error?.code, "EXTENSION_NOT_CONNECTED")
            XCTAssertTrue(response.error?.message.contains("is in use by holder-stub") == true, response.error?.message ?? "")

            blocker.close()
            let recovered = await waitForBridgeCondition(timeoutMs: 3000) { bridge.listenerStatus().listening }
            XCTAssertTrue(recovered, "reuseAddress=\(reuseAddress): the bridge should listen once the port is free")
            let healthy = bridge.listenerStatus()
            XCTAssertNil(healthy.errorCode)
            XCTAssertNil(healthy.problemSummary)
            XCTAssertEqual(healthy.failedAttempts, 0)
            XCTAssertEqual(bridge.listeningPort, blocker.port)
            XCTAssertEqual(changes.value, 2)
            XCTAssertTrue(canConnect(to: blocker.port))
        }
    }

    func testStopEndsTheRetries() async throws {
        let blocker = try PortBlocker(reuseAddress: false)
        let bridge = makeBridge(port: blocker.port)
        bridge.start()
        let failed = await waitForBridgeCondition(timeoutMs: 3000) { bridge.listenerStatus().isFailing }
        XCTAssertTrue(failed)

        bridge.stop()
        XCTAssertNil(bridge.listenerStatus().errorCode)
        blocker.close()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(bridge.listenerStatus().listening, "a stopped bridge must not bind again")
        XCTAssertFalse(canConnect(to: blocker.port))
    }

    func testFreePortListensWithoutAFailure() async {
        let bridge = makeBridge(port: 0)
        bridge.start()
        defer { bridge.stop() }
        let port = await waitForListeningPort(of: bridge)
        XCTAssertNotEqual(port, 0)
        let ready = await waitForBridgeCondition { bridge.listenerStatus().listening }
        XCTAssertTrue(ready)
        XCTAssertNil(bridge.listenerStatus().errorCode)
    }

    func testEngineStatusCarriesTheBridgeProblem() async throws {
        let blocker = try PortBlocker(reuseAddress: false)
        defer { blocker.close() }
        let engine = UseMacEngineService(
            socketPath: "/tmp/usemac-port-\(UUID().uuidString.prefix(8)).sock",
            extensionPort: blocker.port,
            bridgeKeyDirectory: keyDirectory,
            skillStore: SkillStore(storageURL: keyDirectory.appendingPathComponent("skills.json")),
            sessionTraces: SessionTraceStore(directory: keyDirectory.appendingPathComponent("traces"))
        )
        engine.chromeBridge.listenerRetryInterval = 0.05
        engine.chromeBridge.portHolderLookup = { _ in nil }
        engine.chromeBridge.start()
        defer { engine.chromeBridge.stop() }

        let failed = await waitForBridgeCondition(timeoutMs: 3000) { engine.chromeBridge.listenerStatus().isFailing }
        XCTAssertTrue(failed)
        let bridgeStatus = try XCTUnwrap(engine.currentStatus().chromeBridge)
        XCTAssertEqual(bridgeStatus.errorCode, ChromeBridgeListenerStatus.portInUseCode)
        XCTAssertTrue(bridgeStatus.problemSummary?.contains("is in use by another process") == true)
    }

    // MARK: - Status encoding

    func testStatusFromAnOlderDaemonHasNoBridgeStatus() throws {
        let bridge = ChromeBridgeListenerStatus(
            port: 49222,
            listening: false,
            errorCode: ChromeBridgeListenerStatus.portInUseCode,
            errorDetail: "Address already in use",
            portHolder: "cloudflared (pid 4242)",
            failedAttempts: 3,
            retryIntervalSeconds: 5
        )
        let status = DaemonStatus(
            pid: 42,
            socketPath: "/tmp/usemac-test.sock",
            policy: .ask,
            killSwitchTripped: false,
            permissions: PermissionStatus(accessibilityGranted: true, screenRecordingGranted: true),
            telemetry: TelemetrySummary(),
            chromeBridge: bridge
        )
        let encoded = try JSONEncoder().encode(status)
        XCTAssertEqual(try JSONDecoder().decode(DaemonStatus.self, from: encoded), status)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "chromeBridge")
        let old = try JSONDecoder().decode(DaemonStatus.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.chromeBridge)

        XCTAssertEqual(
            bridge.problemSummary,
            "The Chrome bridge cannot listen: 127.0.0.1:49222 is in use by cloudflared (pid 4242), so the extension "
                + "cannot connect. Quit that process to free the port. UseMac retries every 5 s."
        )
        XCTAssertNil(ChromeBridgeListenerStatus(port: 49222, listening: true).problemSummary)
        let other = ChromeBridgeListenerStatus(
            port: 49222, listening: false, errorCode: ChromeBridgeListenerStatus.listenFailedCode,
            errorDetail: "Permission denied", failedAttempts: 1, retryIntervalSeconds: 0.5
        )
        XCTAssertEqual(
            other.problemSummary,
            "The Chrome bridge cannot listen on 127.0.0.1:49222 (Permission denied), so the extension cannot connect. "
                + "UseMac retries every 0.5 s."
        )
    }

    // MARK: - Port holder lookup

    func testLsofFieldsNameTheListenerNotItsClients() {
        let running = """
        p9603
        cGoogle Chrome Helper
        f62
        n127.0.0.1:50406->127.0.0.1:49222
        TST=ESTABLISHED
        TQR=0
        p23893
        cUseMac
        f10
        n127.0.0.1:49222->127.0.0.1:50406
        TST=ESTABLISHED
        f9
        n127.0.0.1:49222
        TST=LISTEN
        """
        XCTAssertEqual(PortHolderLookup.holder(fromLsofFields: running, port: 49222), "UseMac (pid 23893)")

        // Only clients of the port (nothing bound to it locally): no holder.
        let clientsOnly = """
        p9603
        cGoogle Chrome Helper
        f62
        n127.0.0.1:50406->127.0.0.1:49222
        TST=SYN_SENT
        """
        XCTAssertNil(PortHolderLookup.holder(fromLsofFields: clientsOnly, port: 49222))

        // A process whose own connection uses the port locally still holds it.
        let outbound = """
        p777
        ccloudflared
        f12
        n127.0.0.1:49222->127.0.0.1:20241
        TST=ESTABLISHED
        """
        XCTAssertEqual(PortHolderLookup.holder(fromLsofFields: outbound, port: 49222), "cloudflared (pid 777)")
        XCTAssertNil(PortHolderLookup.holder(fromLsofFields: "", port: 49222))
        // 149222 ends with 49222 but is another port.
        XCTAssertNil(PortHolderLookup.holder(fromLsofFields: "p1\ncx\nf3\nn127.0.0.1:149222\nTST=LISTEN\n", port: 49222))
    }

    func testLsofNamesTheProcessHoldingAPort() throws {
        let blocker = try PortBlocker(reuseAddress: false)
        defer { blocker.close() }
        let holder = try XCTUnwrap(PortHolderLookup.describe(port: blocker.port), "lsof should find this test's listener")
        XCTAssertTrue(holder.hasSuffix("(pid \(getpid()))"), holder)
    }

    // MARK: - Helpers

    private func makeBridge(port: UInt16) -> ChromeExtensionBridge {
        let bridge = ChromeExtensionBridge(port: port, pairingStore: BridgePairingStore(directory: keyDirectory))
        bridge.listenerRetryInterval = 0.05
        bridge.portHolderLookup = { _ in "holder-stub (pid 4242)" }
        return bridge
    }

    private func canConnect(to port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var address = PortBlocker.loopback(port: port)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}

/// Holds a loopback TCP port with a plain BSD listener, like another app that took it.
private final class PortBlocker {
    let port: UInt16
    private var fd: Int32

    init(reuseAddress: Bool) throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw POSIXError(.EBADF) }
        if reuseAddress {
            var on: Int32 = 1
            setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = Self.loopback(port: 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(socketFD, 8) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EINVAL
            Darwin.close(socketFD)
            throw POSIXError(code)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
        }
        fd = socketFD
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit {
        close()
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
