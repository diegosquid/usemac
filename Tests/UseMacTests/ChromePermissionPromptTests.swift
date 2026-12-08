import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacIPC
@testable import UseMacProtocol

/// `browser_permission`: matching Chrome's permission prompt window, choosing its buttons, and the wire format.
final class ChromePermissionPromptTests: XCTestCase {
    private typealias Node = ChromePermissionPrompt.Node

    /// The tree Chrome shows for "Download multiple files", as read with Accessibility on macOS.
    private func downloadsPrompt(origin: String = "flow.google.com") -> Node {
        Node(role: "AXWindow", children: [
            Node(role: "AXGroup", children: [
                Node(role: "AXHeading", text: "\(origin) wants to"),
                Node(role: "AXButton", text: "Close"),
                Node(role: "AXStaticText", text: "Download multiple files"),
                Node(role: "AXButton", text: "Block"),
                Node(role: "AXButton", text: "Allow")
            ])
        ])
    }

    // MARK: - Origin

    func testOriginLabelIsTheHostWithAnExplicitPort() {
        XCTAssertEqual(ChromePermissionPrompt.originLabel(for: "https://flow.google.com/project/abc?x=1"), "flow.google.com")
        XCTAssertEqual(ChromePermissionPrompt.originLabel(for: "http://127.0.0.1:8765/"), "127.0.0.1:8765")
        XCTAssertEqual(ChromePermissionPrompt.originLabel(for: "https://Example.COM:8443/a"), "example.com:8443")
        XCTAssertNil(ChromePermissionPrompt.originLabel(for: "about:blank"))
        XCTAssertNil(ChromePermissionPrompt.originLabel(for: nil))
    }

    // MARK: - Matching

    func testFindsTheDownloadsPromptForTheTabsOrigin() throws {
        let prompt = try XCTUnwrap(ChromePermissionPrompt.prompt(in: downloadsPrompt(), forURL: "https://flow.google.com/project/1"))
        XCTAssertEqual(prompt.heading, "flow.google.com wants to")
        XCTAssertEqual(prompt.requests, ["Download multiple files"])
        XCTAssertEqual(prompt.buttons, ["Close", "Block", "Allow"])
    }

    func testMatchesAnHTTPOriginShownWithItsScheme() throws {
        let window = downloadsPrompt(origin: "http://127.0.0.1:8765")
        XCTAssertNotNil(ChromePermissionPrompt.prompt(in: window, forURL: "http://127.0.0.1:8765/"))
        XCTAssertNil(ChromePermissionPrompt.prompt(in: window, forURL: "http://127.0.0.1:9999/"), "another port is another origin")
    }

    func testIgnoresAPromptForAnotherSite() {
        XCTAssertNil(ChromePermissionPrompt.prompt(in: downloadsPrompt(origin: "evil.example"), forURL: "https://flow.google.com/"))
    }

    func testAWindowWithAWebAreaIsNeverAPrompt() {
        var window = downloadsPrompt()
        window.children.append(Node(role: "AXWebArea", text: "flow.google.com wants to"))
        XCTAssertNil(ChromePermissionPrompt.prompt(in: window, forURL: "https://flow.google.com/"))
    }

    func testAWindowWithOnlyACloseButtonIsNotAPrompt() {
        let window = Node(role: "AXWindow", children: [
            Node(role: "AXStaticText", text: "Saved to flow.google.com"),
            Node(role: "AXButton", text: "Close")
        ])
        XCTAssertNil(ChromePermissionPrompt.prompt(in: window, forURL: "https://flow.google.com/"))
    }

    func testFallsBackToStaticTextWhenThereIsNoHeading() throws {
        let window = Node(role: "AXWindow", children: [
            Node(role: "AXStaticText", text: "flow.google.com quer"),
            Node(role: "AXStaticText", text: "Fazer o download de vários arquivos"),
            Node(role: "AXButton", text: "Bloquear"),
            Node(role: "AXButton", text: "Permitir")
        ])
        let prompt = try XCTUnwrap(ChromePermissionPrompt.prompt(in: window, forURL: "https://flow.google.com/"))
        XCTAssertEqual(prompt.heading, "flow.google.com quer")
        XCTAssertEqual(prompt.requests, ["Fazer o download de vários arquivos"])
    }

    // MARK: - Buttons

    func testButtonKinds() {
        XCTAssertEqual(ChromePermissionPrompt.kind(ofButton: "Allow"), .grant)
        XCTAssertEqual(ChromePermissionPrompt.kind(ofButton: "Allow this time"), .grant)
        XCTAssertEqual(ChromePermissionPrompt.kind(ofButton: "Permitir"), .grant)
        XCTAssertEqual(ChromePermissionPrompt.kind(ofButton: "Block"), .deny)
        XCTAssertEqual(ChromePermissionPrompt.kind(ofButton: "Never allow"), .deny)
        XCTAssertEqual(ChromePermissionPrompt.kind(ofButton: "Bloquear"), .deny)
        XCTAssertEqual(ChromePermissionPrompt.kind(ofButton: "Close"), .close)
        XCTAssertNil(ChromePermissionPrompt.kind(ofButton: "Learn more"))
    }

    func testResolvesAllowBlockAndDismiss() {
        let buttons = ["Close", "Block", "Allow"]
        XCTAssertEqual(try ChromePermissionPrompt.resolve("allow", buttons: buttons).get(), 2)
        XCTAssertEqual(try ChromePermissionPrompt.resolve("block", buttons: buttons).get(), 1)
        XCTAssertEqual(try ChromePermissionPrompt.resolve("dismiss", buttons: buttons).get(), 0)
        XCTAssertEqual(try ChromePermissionPrompt.resolve("  ALLOW ", buttons: buttons).get(), 2)
        XCTAssertEqual(try ChromePermissionPrompt.resolve("Permitir", buttons: ["Bloquear", "Permitir"]).get(), 1)
        XCTAssertEqual(try ChromePermissionPrompt.resolve("allow", buttons: ["Bloquear", "Permitir"]).get(), 1)
    }

    func testAllowIsAmbiguousBetweenTwoGrantingButtons() {
        let buttons = ["Allow while visiting the site", "Allow this time", "Never allow"]
        guard case .failure(let error) = ChromePermissionPrompt.resolve("allow", buttons: buttons) else {
            return XCTFail("allow must not guess between two granting buttons")
        }
        XCTAssertTrue(error.message.contains("\"Allow this time\""), error.message)
        XCTAssertEqual(try ChromePermissionPrompt.resolve("Allow this time", buttons: buttons).get(), 1)
        XCTAssertEqual(try ChromePermissionPrompt.resolve("block", buttons: buttons).get(), 2)
    }

    func testUnknownChoiceListsTheButtons() {
        guard case .failure(let error) = ChromePermissionPrompt.resolve("yes please", buttons: ["Block", "Allow"]) else {
            return XCTFail("an unknown label must fail")
        }
        XCTAssertTrue(error.message.contains("\"Block\", \"Allow\""), error.message)
        guard case .failure = ChromePermissionPrompt.resolve("dismiss", buttons: ["Block", "Allow"]) else {
            return XCTFail("dismiss needs a close button")
        }
    }

    // MARK: - Wire format

    func testRequestDecodesAndKeepsThePendingPressOffTheWire() throws {
        let line = #"{"id":"1","method":"browser_permission","browserPermission":{"tabId":42,"respond":"allow","activate":false,"pendingPress":{"line":"x","origin":"y","grants":false}}}"#
        let request = try JSONDecoder().decode(RPCRequest.self, from: Data(line.utf8))
        XCTAssertEqual(request.method, .browserPermission)
        XCTAssertEqual(request.browserPermission?.tabId, 42)
        XCTAssertEqual(request.browserPermission?.normalizedRespond, "allow")
        XCTAssertEqual(request.browserPermission?.activate, false)
        XCTAssertNil(request.browserPermission?.pendingPress, "a client can't hand the daemon a pre-approved press")

        var params = try XCTUnwrap(request.browserPermission)
        params.pendingPress = .init(line: "Click", origin: "flow.google.com", grants: true)
        let encoded = String(decoding: try JSONEncoder().encode(params), as: UTF8.self)
        XCTAssertFalse(encoded.contains("pendingPress"), encoded)
    }

    func testBlankRespondOnlyLooks() {
        XCTAssertNil(BrowserPermissionParams(respond: "   ").normalizedRespond)
    }

    func testTaskScopeAimsTheRequestAtTheTasksTab() {
        let request = RPCRequest(method: .browserPermission, browserPermission: BrowserPermissionParams(respond: "allow"))
        XCTAssertTrue(request.fallsBackToLastTab)
        XCTAssertTrue(request.actsOnTarget)
        let aimed = request.aimed(atTab: 7, profile: "Work")
        XCTAssertEqual(aimed.namedTabId, 7)
        XCTAssertEqual(aimed.namedProfile, "Work")
        XCTAssertEqual(aimed.browserPermission?.respond, "allow")

        let lookOnly = RPCRequest(method: .browserPermission, browserPermission: BrowserPermissionParams(tabId: 3, activate: false))
        XCTAssertFalse(lookOnly.actsOnTarget, "only looking, without switching tabs, never waits for another task")
    }

    func testAuditFoldingCountsOnlyAPressAsAnAction() {
        XCTAssertEqual(AuditEntryKind(method: "browser_permission", summary: "Pressed “Allow”: x"), .action)
        XCTAssertEqual(AuditEntryKind(method: "browser_permission", summary: "Permission prompt: x"), .observation)
    }

    // MARK: - MCP

    func testMCPActWithPermissionSendsBrowserPermission() async throws {
        final class Box: @unchecked Sendable {
            var last: RPCRequest?
        }
        let box = Box()
        let stub = StubService { request in
            box.last = request
            var response = RPCResponse.success(id: request.id, latencyMs: 0.1)
            response.browserPermission = BrowserPermissionResult(
                tabId: 42, prompt: BrowserPermissionPrompt(heading: "flow.google.com wants to", requests: ["Download multiple files"],
                                                           buttons: ["Close", "Block", "Allow"]),
                pressed: request.browserPermission?.respond == nil ? nil : "Allow", closed: true
            )
            return response
        }
        let mcp = MCPStdioServer(socketPath: "/tmp/usemac-perm-\(UUID().uuidString.prefix(8)).sock", fallbackService: stub)
        defer { mcp.close() }

        let check = try await callTool(mcp, #"{"tabId":42,"permission":"check"}"#)
        XCTAssertEqual(box.last?.method, .browserPermission)
        XCTAssertEqual(box.last?.browserPermission?.tabId, 42)
        XCTAssertNil(box.last?.browserPermission?.respond)
        XCTAssertTrue(check.contains("flow.google.com wants to Download multiple files"), check)
        XCTAssertTrue(check.contains(#"Buttons: "Close", "Block", "Allow""#), check)

        let allow = try await callTool(mcp, #"{"tabId":42,"permission":"allow"}"#)
        XCTAssertEqual(box.last?.browserPermission?.respond, "allow")
        XCTAssertTrue(allow.contains(#"Pressed "Allow"; the prompt closed."#), allow)

        let mixed = await mcp.processLine(toolLine(#"{"tabId":42,"permission":"allow","steps":[]}"#)) ?? ""
        XCTAssertTrue(mixed.contains("replaces steps"), mixed)
        let native = await mcp.processLine(toolLine(#"{"app":"Notes","permission":"allow"}"#)) ?? ""
        XCTAssertTrue(native.contains("replaces steps"), native)
    }

    func testMCPActSchemaOffersPermission() async throws {
        let mcp = MCPStdioServer(socketPath: "/tmp/usemac-perm-\(UUID().uuidString.prefix(8)).sock", fallbackService: StubService { request in
            RPCResponse.success(id: request.id, latencyMs: 0)
        })
        defer { mcp.close() }
        let output = await mcp.processLine(#"{"jsonrpc":"2.0","id":9,"method":"tools/list"}"#)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(output).utf8)) as? [String: Any])
        let tools = try XCTUnwrap((object["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let act = try XCTUnwrap(tools.first { $0["name"] as? String == "usemac_act" })
        let schema = try XCTUnwrap(act["inputSchema"] as? [String: Any])
        XCTAssertNotNil((schema["properties"] as? [String: Any])?["permission"])
        XCTAssertFalse((schema["required"] as? [String] ?? []).contains("steps"), "permission calls carry no steps")
    }

    private func toolLine(_ arguments: String) -> String {
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"usemac_act","arguments":"# + arguments + "}}"
    }

    private func callTool(_ mcp: MCPStdioServer, _ arguments: String) async throws -> String {
        let raw = await mcp.processLine(toolLine(arguments))
        let output = try XCTUnwrap(raw)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        let result = try XCTUnwrap(object["result"] as? [String: Any], output)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return try XCTUnwrap(content.first?["text"] as? String)
    }
}
