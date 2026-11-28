import Foundation
import XCTest
@testable import UseMacProtocol
@testable import UseMacEngine
@testable import UseMacIPC

/// The protocol version, the capability list and the legacy MCP tool names that docs/COMPATIBILITY.md promises.
final class ProtocolCompatibilityTests: XCTestCase {
    /// The legacy MCP tool names that `tools/call` still accepts. docs/COMPATIBILITY.md promises them throughout
    /// 1.x. Adding or removing one is a deliberate change: update this list, that document and the changelog.
    static let legacyMCPToolAliases = [
        "usemac_status",
        "usemac_list_apps",
        "usemac_browser_tabs",
        "usemac_browser_observe",
        "usemac_browser_act",
        "usemac_browser_screenshot",
        "usemac_vision_status",
        "usemac_vision_query",
        "usemac_task_start",
        "usemac_task_complete",
        "usemac_highlight",
        "usemac_report_prepare"
    ]

    private func makeStatus() -> DaemonStatus {
        UseMacEngineService(socketPath: "/tmp/usemac-protocol-\(UUID().uuidString.prefix(8)).sock", extensionPort: 0).currentStatus()
    }

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tests/UseMacTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repository root

    // MARK: - Status

    func testStatusCarriesTheProtocolVersionAndEveryMethodSorted() {
        let status = makeStatus()

        XCTAssertEqual(UseMacDefaults.protocolVersion, 1, "Bump protocolVersion only for a breaking change (docs/COMPATIBILITY.md)")
        XCTAssertEqual(status.protocolVersion, UseMacDefaults.protocolVersion)

        let allMethods = RPCMethod.allCases.map(\.rawValue).sorted()
        XCTAssertEqual(status.capabilities, allMethods)
        XCTAssertEqual(UseMacDefaults.protocolCapabilities, allMethods)
        XCTAssertEqual(Set(allMethods).count, RPCMethod.allCases.count)
        XCTAssertNil(status.protocolMismatchNote())
    }

    func testStatusJSONCarriesBothFieldsAndRoundTrips() throws {
        let status = makeStatus()
        let data = try JSONEncoder().encode(status)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["protocolVersion"] as? Int, UseMacDefaults.protocolVersion)
        XCTAssertEqual(object["capabilities"] as? [String], UseMacDefaults.protocolCapabilities)
        XCTAssertEqual(try JSONDecoder().decode(DaemonStatus.self, from: data), status)
    }

    /// Status JSON from a daemon released before protocol versions (0.11.0) has neither field and still decodes.
    func testStatusFromAnOlderDaemonStillDecodes() throws {
        let old = #"""
        {"version":"0.11.0","pid":4242,"socketPath":"/tmp/usemac-501/usemac.sock","policy":"autonomous","killSwitchTripped":false,"permissions":{"accessibilityGranted":true,"screenRecordingGranted":false},"telemetry":{"uptimeSeconds":12.5,"totalRequests":3,"totalActions":1,"lastObserveLatencyMs":4,"avgObserveLatencyMs":4,"hotCacheHits":0,"activeClients":1},"browserProfiles":[]}
        """#
        let status = try JSONDecoder().decode(DaemonStatus.self, from: Data(old.utf8))
        XCTAssertEqual(status.version, "0.11.0")
        XCTAssertEqual(status.pid, 4242)
        XCTAssertNil(status.protocolVersion)
        XCTAssertNil(status.capabilities)
        XCTAssertEqual(status.protocolSummaryLine, "Protocol: unknown (older daemon)")

        let response = try JSONDecoder().decode(
            RPCResponse.self,
            from: Data((#"{"id":"1","ok":true,"serverLatencyMs":0.2,"status":"# + old + "}").utf8)
        )
        XCTAssertEqual(response.status?.version, "0.11.0")
        XCTAssertNil(response.status?.protocolVersion)

        // Unknown fields from a newer daemon are ignored.
        let newer = old.replacingOccurrences(of: #""version":"0.11.0","#, with: #""version":"9.0.0","protocolVersion":2,"capabilities":["ping"],"someFutureField":true,"#)
        let future = try JSONDecoder().decode(DaemonStatus.self, from: Data(newer.utf8))
        XCTAssertEqual(future.protocolVersion, 2)
        XCTAssertEqual(future.capabilities, ["ping"])
    }

    /// The text line carries the version and the number of methods only; the names stay in `capabilities`.
    func testSummaryLineCountsTheCapabilitiesWithoutListingThem() {
        var status = makeStatus()
        XCTAssertEqual(status.protocolSummaryLine, "Protocol: \(UseMacDefaults.protocolVersion) | \(RPCMethod.allCases.count) socket methods")
        status.capabilities = ["act", "ping"]
        status.protocolVersion = 1
        XCTAssertEqual(status.protocolSummaryLine, "Protocol: 1 | 2 socket methods")
    }

    // MARK: - CLI mismatch line

    func testMismatchNoteSaysWhichSideIsOlder() throws {
        var status = makeStatus()

        status.protocolVersion = 1
        XCTAssertNil(status.protocolMismatchNote(clientProtocolVersion: 1))

        status.protocolVersion = nil
        let olderDaemon = try XCTUnwrap(status.protocolMismatchNote(clientProtocolVersion: 1))
        XCTAssertTrue(olderDaemon.contains("the daemon is older"), olderDaemon)
        XCTAssertTrue(olderDaemon.contains("reports no protocol version"), olderDaemon)
        XCTAssertFalse(olderDaemon.contains("\n"))

        status.protocolVersion = 1
        let olderDaemonNumbered = try XCTUnwrap(status.protocolMismatchNote(clientProtocolVersion: 2))
        XCTAssertTrue(olderDaemonNumbered.contains("the daemon is older"), olderDaemonNumbered)
        XCTAssertTrue(olderDaemonNumbered.contains("speaks protocol 1"), olderDaemonNumbered)

        status.protocolVersion = 3
        let olderCLI = try XCTUnwrap(status.protocolMismatchNote(clientProtocolVersion: 2))
        XCTAssertTrue(olderCLI.contains("this CLI is older"), olderCLI)
        XCTAssertTrue(olderCLI.contains("the daemon speaks protocol 3"), olderCLI)
    }

    // MARK: - Legacy MCP tool names

    /// Reads the `case "…":` labels under "Backwards-compatible legacy tool aliases" in `tools/call`.
    func testTheLegacyMCPToolAliasesArePinned() throws {
        let source = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("Sources/UseMacIPC/MCPStdioServer.swift"),
            encoding: .utf8
        )
        let marker = try XCTUnwrap(
            source.range(of: "// MARK: Backwards-compatible legacy tool aliases"),
            "The legacy alias marker moved. Update this test to read the aliases from tools/call."
        )
        let rest = source[marker.upperBound...]
        let end = try XCTUnwrap(rest.range(of: "\n            default:"), "No default: after the legacy aliases")
        let block = String(rest[..<end.lowerBound])

        let regex = try NSRegularExpression(pattern: #"^ {12}case "([a-z_]+)":"#, options: [.anchorsMatchLines])
        let ns = block as NSString
        let accepted = regex.matches(in: block, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range(at: 1))
        }

        XCTAssertEqual(
            accepted.sorted(),
            Self.legacyMCPToolAliases.sorted(),
            "The legacy MCP tool aliases changed. That breaks the promise in docs/COMPATIBILITY.md; if it is deliberate, update legacyMCPToolAliases, that document and the changelog."
        )
    }

    func testTheLegacyAliasesAreNotListed() async throws {
        let server = MCPStdioServer(
            socketPath: "/tmp/usemac-protocol-\(UUID().uuidString.prefix(8)).sock",
            fallbackService: StubService()
        )
        defer { server.close() }
        let line = await server.processLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let output = try XCTUnwrap(line)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let listed = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertFalse(listed.isEmpty)
        XCTAssertTrue(listed.isDisjoint(with: Self.legacyMCPToolAliases), "A legacy alias is listed in tools/list")
    }
}
