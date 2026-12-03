import Darwin
import Foundation
import XCTest
@testable import UseMacEngine
import UseMacProtocol

/// Another process can hold one of the bridge's ports when UseMac starts (the legacy 49222 is in macOS's ephemeral
/// range, where the kernel hands ports out to anyone). These tests hold a port with a plain BSD listener, as such a
/// process would, and check that the bridge reports it, binds as soon as the port is free, and keeps the extension's
/// own port (23222) and the legacy port apart.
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

    // MARK: - Two ports

    func testTheAppListensOnTheLegacyPortToo() {
        let directory = keyDirectory!
        func slots(port: UInt16) -> [UInt16] {
            UseMacEngineService(
                socketPath: "/tmp/usemac-port-\(UUID().uuidString.prefix(8)).sock",
                extensionPort: port,
                bridgeKeyDirectory: directory,
                skillStore: SkillStore(storageURL: directory.appendingPathComponent("skills.json")),
                sessionTraces: SessionTraceStore(directory: directory.appendingPathComponent("traces"))
            ).chromeBridge.listenerSlots.map(\.port)
        }
        XCTAssertEqual(UseMacDefaults.defaultExtensionPort, 23222)
        XCTAssertEqual(slots(port: UseMacDefaults.defaultExtensionPort), [23222, 49222])
        XCTAssertEqual(slots(port: 0), [0], "tests that ask for any port get no legacy listener")
        XCTAssertEqual(slots(port: 40123), [40123])

        let bridge = ChromeExtensionBridge(port: 0, legacyPorts: [49222], pairingStore: BridgePairingStore(directory: directory))
        XCTAssertEqual(bridge.listenerSlots.map(\.port), [0])
        let same = ChromeExtensionBridge(port: 23222, legacyPorts: [23222, 0, 49222, 49222],
                                         pairingStore: BridgePairingStore(directory: directory))
        XCTAssertEqual(same.listenerSlots.map(\.port), [23222, 49222])
    }

    func testATakenLegacyPortIsANoteAndTheMainPortStillWorks() async throws {
        let mainPort = try PortBlocker.freePort()
        let blocker = try PortBlocker(reuseAddress: true)
        let bridge = makeBridge(port: mainPort, legacyPorts: [blocker.port])
        bridge.start()
        defer { bridge.stop() }

        let settled = await waitForBridgeCondition(timeoutMs: 3000) {
            let status = bridge.listenerStatus()
            return status.listening && status.legacyPorts.first?.isFailing == true
        }
        XCTAssertTrue(settled)
        let status = bridge.listenerStatus()
        XCTAssertNil(status.errorCode)
        XCTAssertNil(status.problemSummary, "a taken legacy port is not an error")
        XCTAssertEqual(bridge.listeningPort, mainPort)
        let legacy = try XCTUnwrap(status.legacyPorts.first)
        XCTAssertEqual(legacy.port, blocker.port)
        XCTAssertEqual(legacy.errorCode, ChromeBridgeListenerStatus.portInUseCode)
        XCTAssertEqual(status.legacyProblemSummaries, [
            "Older Chrome extensions, which only dial port \(blocker.port), cannot connect: 127.0.0.1:\(blocker.port) "
                + "is in use by holder-stub (pid 4242). Updating the extension fixes it. UseMac retries every 0.05 s."
        ])

        // Commands still say only that no extension is connected, not that the bridge is down.
        let response = await bridge.tabs(BrowserTabsParams())
        XCTAssertEqual(response.error?.code, "EXTENSION_NOT_CONNECTED")
        XCTAssertFalse(response.error?.message.contains("cannot listen") == true, response.error?.message ?? "")

        blocker.close()
        let recovered = await waitForBridgeCondition(timeoutMs: 3000) {
            bridge.listenerStatus().legacyPorts.first?.listening == true
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(bridge.listenerStatus().legacyProblemSummaries, [])
        XCTAssertEqual(bridge.listeningPort, mainPort, "the legacy port never stands in for the main one")
    }

    func testProfilesReportThePortTheyConnectedOn() async throws {
        let mainPort = try PortBlocker.freePort()
        let legacyPort = try PortBlocker.freePort()
        let bridge = makeBridge(port: mainPort, legacyPorts: [legacyPort])
        bridge.start()
        defer { bridge.stop() }
        let listening = await waitForBridgeCondition(timeoutMs: 3000) {
            let status = bridge.listenerStatus()
            return status.listening && status.legacyPorts.allSatisfy(\.listening)
        }
        XCTAssertTrue(listening)

        let key = try BridgePairingStore(directory: keyDirectory).loadOrCreateKey()
        let current = try await connectAuthenticatedMockExtension(port: mainPort, key: key, profileName: "Current")
        defer { current.cancel(with: .goingAway, reason: nil) }
        let older = try await connectAuthenticatedMockExtension(port: legacyPort, key: key, profileName: "Older")
        defer { older.cancel(with: .goingAway, reason: nil) }

        let both = await waitForBridgeCondition(timeoutMs: 3000) { bridge.connectedProfiles().count == 2 }
        XCTAssertTrue(both)
        let ports = Dictionary(uniqueKeysWithValues: bridge.connectedProfiles().map { ($0.profileName, $0.bridgePort) })
        XCTAssertEqual(ports["Current"], mainPort)
        XCTAssertEqual(ports["Older"], legacyPort)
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

        var withLegacy = bridge
        withLegacy.legacyPorts = [ChromeBridgeListenerStatus(port: 49222, listening: true)]
        let legacyEncoded = try JSONEncoder().encode(withLegacy)
        XCTAssertEqual(try JSONDecoder().decode(ChromeBridgeListenerStatus.self, from: legacyEncoded), withLegacy)
        // The first daemons that reported the bridge (fix/bridge-port-in-use) sent no `legacyPorts`.
        var bridgeObject = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyEncoded) as? [String: Any])
        bridgeObject.removeValue(forKey: "legacyPorts")
        let withoutLegacy = try JSONDecoder().decode(
            ChromeBridgeListenerStatus.self, from: JSONSerialization.data(withJSONObject: bridgeObject)
        )
        XCTAssertEqual(withoutLegacy.legacyPorts, [])

        // Profiles from daemons before 1.4.0 have no `bridgePort`.
        let profile = BrowserProfileStatus(id: "a", profileName: "Chrome", extensionVersion: "1.3.0", tabCount: 1,
                                           bridgePort: 49222)
        var profileObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any]
        )
        XCTAssertEqual(profileObject["bridgePort"] as? Int, 49222)
        profileObject.removeValue(forKey: "bridgePort")
        let oldProfile = try JSONDecoder().decode(
            BrowserProfileStatus.self, from: JSONSerialization.data(withJSONObject: profileObject)
        )
        XCTAssertNil(oldProfile.bridgePort)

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

    private func makeBridge(port: UInt16, legacyPorts: [UInt16] = []) -> ChromeExtensionBridge {
        let bridge = ChromeExtensionBridge(
            port: port, legacyPorts: legacyPorts, pairingStore: BridgePairingStore(directory: keyDirectory)
        )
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

    /// A loopback port nothing listens on right now (the kernel picks it; it is released before returning).
    static func freePort() throws -> UInt16 {
        let blocker = try PortBlocker(reuseAddress: false)
        defer { blocker.close() }
        return blocker.port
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
