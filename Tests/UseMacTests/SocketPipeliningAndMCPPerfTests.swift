import Darwin
import Foundation
import os
import XCTest
@testable import UseMacProtocol
@testable import UseMacIPC

final class SocketPipeliningAndMCPPerfTests: XCTestCase {
    private func makeTempSocketPath(prefix: String) -> String {
        "/tmp/\(prefix)-\(UUID().uuidString.prefix(8)).sock"
    }

    private func makeSockAddrUn(path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8Bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8Bytes.enumerated() {
                buffer[index] = byte
            }
        }
        return addr
    }

    private func connectRawSocket(to path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = makeSockAddrUn(path: path)
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connectRes, 0, "Failed to connect to \(path) (errno \(errno))")
        return fd
    }

    private func sendPipelinedRequests(_ requests: [RPCRequest], to socketPath: String) throws -> [RPCResponse] {
        let fd = try connectRawSocket(to: socketPath)
        defer { Darwin.close(fd) }

        let encoder = JSONEncoder()
        var payload = Data()
        for req in requests {
            payload.append(try encoder.encode(req))
            payload.append(0x0A)
        }
        let written = payload.withUnsafeBytes { rawBuf in
            Darwin.write(fd, rawBuf.baseAddress!, rawBuf.count)
        }
        XCTAssertEqual(written, payload.count)
        Darwin.shutdown(fd, SHUT_WR)

        var received = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            received.append(contentsOf: buf[..<n])
        }

        let lines = String(decoding: received, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        let decoder = JSONDecoder()
        return try lines.map { try decoder.decode(RPCResponse.self, from: Data($0.utf8)) }
    }

    // MARK: - 1. Per-Target Socket Pipelining

    func testOrderingKeyPerTargetRouting() {
        let clickStep = [ActionStep(action: .click, elementId: "@b1")]

        let tab1Act = RPCRequest(
            id: "1",
            method: .browserAct,
            browserAct: BrowserActParams(profile: "Work", tabId: 42, steps: clickStep)
        )
        XCTAssertEqual(UnixSocketServer.orderingKey(for: tab1Act), "browser-tab:Work:42")

        let tab2Act = RPCRequest(
            id: "2",
            method: .browserAct,
            browserAct: BrowserActParams(profile: nil, tabId: 99, steps: clickStep)
        )
        XCTAssertEqual(UnixSocketServer.orderingKey(for: tab2Act), "browser-tab::99")

        let nativeNotes = RPCRequest(
            id: "3",
            method: .act,
            act: BatchActionRequest(app: "Notes", steps: [ActionStep(action: .click, elementId: "@e1")])
        )
        XCTAssertEqual(UnixSocketServer.orderingKey(for: nativeNotes), "native-app:Notes")

        let untargetedTask = RPCRequest(
            id: "4",
            method: .taskComplete,
            taskComplete: TaskCompleteParams(summary: "Done", taskId: "task-abc"),
            taskId: "task-abc"
        )
        XCTAssertEqual(UnixSocketServer.orderingKey(for: untargetedTask), "task:task-abc")

        let untargetedMutation = RPCRequest(
            id: "5",
            method: .act,
            act: BatchActionRequest(steps: [ActionStep(action: .type, text: "hi")])
        )
        XCTAssertEqual(UnixSocketServer.orderingKey(for: untargetedMutation), "global")

        // New-tab browser_open calls can run concurrently across tabs without blocking each other.
        let newTabOpen = RPCRequest(
            id: "6",
            method: .browserOpen,
            browserOpen: BrowserOpenParams(url: "https://example.com", newTab: true)
        )
        XCTAssertNil(UnixSocketServer.orderingKey(for: newTabOpen))

        // Navigating an explicit existing tab serializes on that tab.
        let sameTabOpen = RPCRequest(
            id: "7",
            method: .browserOpen,
            browserOpen: BrowserOpenParams(url: "https://example.com", tabId: 7, newTab: false)
        )
        XCTAssertEqual(UnixSocketServer.orderingKey(for: sameTabOpen), "browser-tab::7")

        // Read-only calls run concurrently.
        let observe = RPCRequest(
            id: "8",
            method: .browserObserve,
            browserObserve: BrowserObserveParams(tabId: 42)
        )
        XCTAssertNil(UnixSocketServer.orderingKey(for: observe))
    }

    func testConcurrentMultiTabPipeliningOnSingleSocketPreservesSameTabFIFO() throws {
        final class TimelineService: UseMacServiceProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var events: [String] = []

            func record(_ event: String) {
                lock.lock()
                events.append(event)
                lock.unlock()
            }

            func snapshotEvents() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }

            func handle(_ request: RPCRequest) async -> RPCResponse {
                record("start:\(request.id)")
                if request.id == "tab1-slow" {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                } else {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                record("end:\(request.id)")
                return RPCResponse.success(id: request.id, latencyMs: 1.0, pong: request.id)
            }
        }

        let socketPath = makeTempSocketPath(prefix: "usemac-perf-pipe")
        let service = TimelineService()
        let server = UnixSocketServer(socketPath: socketPath, service: service)
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        let click = [ActionStep(action: .click, elementId: "@b1")]
        let requests = [
            RPCRequest(id: "tab1-slow", method: .browserAct, browserAct: BrowserActParams(profile: "Work", tabId: 10, steps: click)),
            RPCRequest(id: "tab2-fast", method: .browserAct, browserAct: BrowserActParams(profile: "Work", tabId: 20, steps: click)),
            RPCRequest(id: "tab1-second", method: .browserAct, browserAct: BrowserActParams(profile: "Work", tabId: 10, steps: click))
        ]

        let responses = try sendPipelinedRequests(requests, to: socketPath)
        XCTAssertEqual(responses.count, 3)

        // Tab 2 finishes before slow Tab 1 (proving concurrent multi-tab pipelining on one socket).
        let responseIds = responses.map(\.id)
        let idxTab2 = try XCTUnwrap(responseIds.firstIndex(of: "tab2-fast"))
        let idxTab1Slow = try XCTUnwrap(responseIds.firstIndex(of: "tab1-slow"))
        let idxTab1Second = try XCTUnwrap(responseIds.firstIndex(of: "tab1-second"))
        XCTAssertLessThan(idxTab2, idxTab1Slow, "Tab 2 should not wait behind Tab 1; order was \(responseIds)")
        XCTAssertLessThan(idxTab1Slow, idxTab1Second, "Same-tab mutations must preserve FIFO order; order was \(responseIds)")

        let events = service.snapshotEvents()
        let endTab1Slow = try XCTUnwrap(events.firstIndex(of: "end:tab1-slow"))
        let startTab1Second = try XCTUnwrap(events.firstIndex(of: "start:tab1-second"))
        XCTAssertLessThan(endTab1Slow, startTab1Second, "Second action on tab 10 must start only after first ended: \(events)")
    }

    func testConcurrentNewTabOpensAndNativeAppsPipelineOnSingleSocket() throws {
        final class DelayedService: UseMacServiceProtocol, @unchecked Sendable {
            func handle(_ request: RPCRequest) async -> RPCResponse {
                if request.id.hasSuffix("-slow") {
                    try? await Task.sleep(nanoseconds: 220_000_000)
                } else {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return RPCResponse.success(id: request.id, latencyMs: 0.5, pong: request.id)
            }
        }

        let socketPath = makeTempSocketPath(prefix: "usemac-perf-open")
        let server = UnixSocketServer(socketPath: socketPath, service: DelayedService())
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        let requests = [
            RPCRequest(id: "open-slow", method: .browserOpen, browserOpen: BrowserOpenParams(url: "https://slow.example", newTab: true)),
            RPCRequest(id: "open-fast", method: .browserOpen, browserOpen: BrowserOpenParams(url: "https://fast.example", newTab: true)),
            RPCRequest(id: "notes-slow", method: .act, act: BatchActionRequest(app: "Notes", steps: [ActionStep(action: .click, elementId: "@e1")])),
            RPCRequest(id: "finder-fast", method: .act, act: BatchActionRequest(app: "Finder", steps: [ActionStep(action: .click, elementId: "@e1")]))
        ]

        let responses = try sendPipelinedRequests(requests, to: socketPath)
        let ids = responses.map(\.id)
        XCTAssertEqual(ids.count, 4)
        XCTAssertLessThan(
            try XCTUnwrap(ids.firstIndex(of: "open-fast")),
            try XCTUnwrap(ids.firstIndex(of: "open-slow")),
            "New-tab browser_open calls should run concurrently: \(ids)"
        )
        XCTAssertLessThan(
            try XCTUnwrap(ids.firstIndex(of: "finder-fast")),
            try XCTUnwrap(ids.firstIndex(of: "notes-slow")),
            "Distinct native apps should pipeline concurrently: \(ids)"
        )
    }

    // MARK: - 2. Non-Blocking MCPStdioServer & Zero Lock Contention

    func testMCPReconnectCheckAndConcurrentCallDoNotBlockDuringSlowRPC() async throws {
        final class SlowObserveService: UseMacServiceProtocol, @unchecked Sendable {
            func handle(_ request: RPCRequest) async -> RPCResponse {
                if request.method == .observe {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    return RPCResponse.success(
                        id: request.id,
                        latencyMs: 500.0,
                        snapshot: WindowSnapshot(app: AppDescriptor(pid: 7, name: "Notes"), timestampMs: 1, latencyMs: 500.0)
                    )
                }
                return RPCResponse.success(
                    id: request.id,
                    latencyMs: 0.2,
                    apps: [AppDescriptor(pid: 7, name: "Notes")]
                )
            }
        }

        let socketPath = makeTempSocketPath(prefix: "usemac-perf-mcp")
        let server = UnixSocketServer(socketPath: socketPath, service: SlowObserveService())
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        let mcp = MCPStdioServer(socketPath: socketPath, requestTimeoutMs: 5000)
        defer { mcp.close() }

        let initOut = await mcp.processLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        XCTAssertNotNil(initOut)
        XCTAssertTrue(mcp.hasOpenClientConnection)

        // Start a slow 500 ms observe call on the primary keep-alive socket.
        let slowTask = Task {
            await mcp.processLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"usemac_observe","arguments":{"app":"Notes"}}}"#)
        }

        // Wait until the slow RPC is actively holding the primary client I/O lock.
        var sawInFlight = false
        for _ in 0..<50 {
            if mcp.isClientRequestInFlight {
                sawInFlight = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(sawInFlight, "Expected slow RPC to be in flight on primary UnixSocketClient")

        // 1. Periodic reconnect check must return immediately without contending on client.lock!
        let reconnectStart = DispatchTime.now().uptimeNanoseconds
        let connected = await mcp.performReconnectCheckIfDisconnected()
        let reconnectMs = Double(DispatchTime.now().uptimeNanoseconds - reconnectStart) / 1_000_000.0
        XCTAssertTrue(connected)
        XCTAssertLessThan(reconnectMs, 100.0, "Reconnect check blocked on client.lock (\(reconnectMs) ms)")

        // 2. Concurrent MCP ping must also return immediately without blocking behind the 500 ms RPC.
        let pingStart = DispatchTime.now().uptimeNanoseconds
        let pingOut = await mcp.processLine(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
        let pingMs = Double(DispatchTime.now().uptimeNanoseconds - pingStart) / 1_000_000.0
        XCTAssertNotNil(pingOut)
        XCTAssertLessThan(pingMs, 100.0, "MCP ping blocked behind slow RPC (\(pingMs) ms)")

        // 3. Concurrent fast tools/call runs via overflow connection and completes well before the 500 ms RPC!
        let fastStart = DispatchTime.now().uptimeNanoseconds
        let fastOut = await mcp.processLine(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"usemac_discover","arguments":{"kind":"apps"}}}"#)
        let fastMs = Double(DispatchTime.now().uptimeNanoseconds - fastStart) / 1_000_000.0
        XCTAssertTrue(fastOut?.contains("Notes") == true)
        XCTAssertLessThan(fastMs, 250.0, "Concurrent tools/call serialized behind slow RPC (\(fastMs) ms)")

        let slowOut = await slowTask.value
        XCTAssertTrue(slowOut?.contains("Notes") == true)
        XCTAssertFalse(mcp.isClientRequestInFlight)
    }

    // MARK: - 3. Additive backendNodeId & axOutline + Token-Lean Formatting

    func testBackendNodeIdAndAxOutlineRoundTripAndLegacyDecode() throws {
        let node = ElementNode(
            id: "@b1",
            role: "AXButton",
            title: "Continue",
            frame: ScreenRect(x: 10, y: 20, width: 100, height: 32),
            actions: ["AXPress"],
            backendNodeId: 8421
        )
        let snap = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Google Chrome (Work)", windowTitle: "Checkout"),
            timestampMs: 1_700_000_000_000,
            latencyMs: 3.1,
            elements: [node],
            axOutline: "web \"Checkout\"\n  @b1 btn \"Continue\""
        )

        let data = try JSONEncoder().encode(snap)
        let decoded = try JSONDecoder().decode(WindowSnapshot.self, from: data)
        XCTAssertEqual(decoded.axOutline, snap.axOutline)
        XCTAssertEqual(decoded.elements.first?.backendNodeId, 8421)

        // Legacy JSON without backendNodeId or axOutline still decodes cleanly with nil defaults.
        let legacyJSON = #"""
        {"app":{"pid":1,"name":"Notes","isActive":true,"isHidden":false},"timestampMs":1,"latencyMs":1.0,"fromHotCache":false,"elements":[{"id":"@e1","role":"AXButton","title":"OK","enabled":true,"focused":false,"frame":{"x":0,"y":0,"width":40,"height":20},"actions":["AXPress"]}]}
        """#
        let legacySnap = try JSONDecoder().decode(WindowSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacySnap.axOutline)
        XCTAssertNil(legacySnap.elements.first?.backendNodeId)
    }

    func testAxOutlineEmitsDirectlyInCompactSummaryWithSignificantTokenReduction() {
        let frame = ScreenRect(x: 10, y: 20, width: 120, height: 30)
        let verboseElements = (1...60).map { i in
            ElementNode(
                id: "@b\(i)",
                role: "AXButton",
                title: "Verbose Toolbar Action Button Number \(i)",
                value: "state-\(i)",
                frame: frame,
                actions: ["AXPress", "AXShowMenu"],
                backendNodeId: 1000 + i
            )
        }
        let compactOutline = """
        web "Dashboard"
          nav
            @b1 btn "Home"
            @b2 btn "Reports"
          main
            @b3 btn "Export"
        """

        let withoutOutline = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Google Chrome", windowTitle: "Dashboard"),
            timestampMs: 1,
            latencyMs: 2.0,
            elements: verboseElements
        )
        let withOutline = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Google Chrome", windowTitle: "Dashboard"),
            timestampMs: 1,
            latencyMs: 2.0,
            elements: verboseElements,
            axOutline: compactOutline
        )

        let verboseSummary = withoutOutline.formattedCompactSummary()
        let outlineSummary = withOutline.formattedCompactSummary()

        XCTAssertTrue(outlineSummary.contains("@b1 btn \"Home\""))
        XCTAssertTrue(outlineSummary.contains("@b3 btn \"Export\""))
        XCTAssertFalse(outlineSummary.contains("Verbose Toolbar Action Button Number 1"), "axOutline should replace verbose element-by-element listing")
        XCTAssertLessThan(outlineSummary.utf8.count * 4, verboseSummary.utf8.count, "Expected >75% size reduction when axOutline is present")

        // Diff-style axOutline works with returnDiffOnly: true even when SnapshotDiff is nil.
        let deltaSnap = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Google Chrome", windowTitle: "Dashboard"),
            timestampMs: 2,
            latencyMs: 1.5,
            elements: verboseElements,
            pageState: PageState(readableText: "Long unchanged article body"),
            axOutline: "No changes."
        )
        let deltaSummary = deltaSnap.formattedCompactSummary(returnDiffOnly: true)
        XCTAssertTrue(deltaSummary.contains("No changes."))
        XCTAssertFalse(deltaSummary.contains("Long unchanged article body"))
    }

    func testMCPFormattingAvoidsDuplicateSnapshotsAndCapsActTextWhileKeepingFullObserve() async throws {
        let longText = String(repeating: "Article sentence with lots of details. ", count: 80) // > 3000 chars
        let longTable = String(repeating: "| ColA | ColB | ColC |\n", count: 140) // > 3000 chars
        let feedback = AgentFeedback(
            severity: "warning",
            trigger: "scroll_blocked",
            diagnosis: "Cookie modal covers page",
            suggestedAction: "Click Dismiss",
            source: "apple-vision-ocr",
            latencyMs: 40
        )
        let snapshot = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Google Chrome (Work)", windowTitle: "Pricing"),
            timestampMs: 100,
            latencyMs: 4.0,
            elements: [ElementNode(id: "@b1", role: "AXButton", title: "Buy", frame: ScreenRect(x: 0, y: 0, width: 80, height: 30))],
            screenshotPath: "/tmp/usemac-shot.jpg",
            pageState: PageState(
                viewportWidth: 1280,
                viewportHeight: 800,
                readableText: longText,
                tablesMarkdown: longTable,
                lastDialog: BrowserDialogInfo(type: "alert", message: "Saved!", accepted: true)
            ),
            agentFeedback: feedback,
            axOutline: "web \"Pricing\"\n  @b1 btn \"Buy\""
        )
        let shot = ScreenshotResult(path: "/tmp/usemac-shot.jpg", width: 1280, height: 800, byteCount: 12345, latencyMs: 8.0)

        let stub = StubService { req in
            switch req.method {
            case .browserAct:
                return RPCResponse.success(
                    id: req.id,
                    latencyMs: 12.0,
                    snapshot: snapshot, // Intentionally populated alongside actionResult.observation!
                    actionResult: BatchActionResult(
                        success: true,
                        totalLatencyMs: 12.0,
                        stepResults: [ActionStepResult(index: 0, action: .click, success: true, mechanism: "cdp", latencyMs: 5.0)],
                        observation: snapshot,
                        agentFeedback: feedback,
                        screenshot: shot,
                        dialogs: [BrowserDialogInfo(type: "alert", message: "Saved!", accepted: true)]
                    ),
                    screenshot: shot,
                    browserTabId: 42,
                    browserUrl: "https://example.com/pricing",
                    browserTitle: "Pricing"
                )
            case .browserObserve:
                return RPCResponse.success(
                    id: req.id,
                    latencyMs: 5.0,
                    snapshot: snapshot,
                    browserTabId: 42,
                    browserUrl: "https://example.com/pricing",
                    browserTitle: "Pricing"
                )
            default:
                return RPCResponse.success(id: req.id, latencyMs: 0.5)
            }
        }

        let mcp = MCPStdioServer(socketPath: makeTempSocketPath(prefix: "usemac-fmt-none"), fallbackService: stub)
        defer { mcp.close() }

        func extractText(_ raw: String?) throws -> String {
            let data = try XCTUnwrap(raw?.data(using: .utf8))
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let result = try XCTUnwrap(obj["result"] as? [String: Any])
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            return try XCTUnwrap(content.first?["text"] as? String)
        }

        // 1. Default browser_act: no duplicate snapshot, no duplicate header/screenshot/feedback/dialog, capped text/tables.
        let actRaw = await mcp.processLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"usemac_act","arguments":{"tabId":42,"steps":[{"action":"click","elementId":"@b1"}]}}}"#)
        let actText = try extractText(actRaw)
        XCTAssertEqual(actText.components(separatedBy: "web \"Pricing\"").count - 1, 1, "Snapshot must not be duplicated: \(actText)")
        XCTAssertEqual(actText.components(separatedBy: "Screenshot:").count - 1, 1, "Screenshot line must not be duplicated: \(actText)")
        XCTAssertEqual(actText.components(separatedBy: "UseMac Feedback").count - 1, 1, "AgentFeedback banner must not be duplicated: \(actText)")
        XCTAssertFalse(actText.contains("App: Google Chrome (Work)"), "Redundant App header should be omitted when Browser tab header is shown")
        XCTAssertFalse(actText.contains("Dialog: [alert]"), "Redundant snapshot Dialog line should be omitted when BatchActionResult.dialogs already printed it")
        XCTAssertTrue(actText.contains("use browser_extract(mode: \"text\") for full text"))
        XCTAssertTrue(actText.contains("use browser_extract(mode: \"tables\") for full tables"))

        // 2. Explicit includeText/includeTables on browser_act preserves full output.
        let fullActRaw = await mcp.processLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"usemac_act","arguments":{"tabId":42,"includeText":true,"includeTables":true,"steps":[{"action":"click","elementId":"@b1"}]}}}"#)
        let fullActText = try extractText(fullActRaw)
        XCTAssertTrue(fullActText.contains(longText))
        XCTAssertTrue(fullActText.contains(longTable))
        XCTAssertFalse(fullActText.contains("chars omitted"))

        // 3. Explicit browser_observe keeps full readableText & tablesMarkdown while omitting redundant App header.
        let obsRaw = await mcp.processLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"usemac_observe","arguments":{"tabId":42,"includeText":true}}}"#)
        let obsText = try extractText(obsRaw)
        XCTAssertTrue(obsText.contains(longText))
        XCTAssertTrue(obsText.contains(longTable))
        XCTAssertFalse(obsText.contains("App: Google Chrome (Work)"))
    }

    // MARK: - 4. Per-Tab Drop-If-Busy Latest-Frame Coalescing

    func testLatestFrameCoalescerDropsIntermediateFramesPerTabIndependently() {
        let coalescer = LatestFrameCoalescer<String, Int>()

        // Frame 1 starts decoding on tab-1.
        let first = coalescer.submit(1, for: "tab-1")
        XCTAssertTrue(first.shouldStart)
        XCTAssertFalse(first.droppedPending)

        // Worker picks up frame 1; tab-1 remains in-flight while decoding it.
        XCTAssertEqual(coalescer.takeNext(for: "tab-1"), 1)
        XCTAssertEqual(coalescer.inFlightCount, 1)
        XCTAssertEqual(coalescer.pendingCount, 0)

        // Burst of frames 2..20 arrives on tab-1 while frame 1 is decoding.
        var droppedCount = 0
        for frameNumber in 2...20 {
            let outcome = coalescer.submit(frameNumber, for: "tab-1")
            XCTAssertFalse(outcome.shouldStart, "Tab 1 is already decoding; must not spawn duplicate worker")
            if outcome.droppedPending {
                droppedCount += 1
            }
        }
        XCTAssertEqual(droppedCount, 18, "Frames 2..19 should be dropped as superseded")
        XCTAssertEqual(coalescer.pendingCount, 1, "Only the single latest frame should be retained")

        // Meanwhile tab-2 starts independently without waiting on tab-1!
        let tab2First = coalescer.submit(100, for: "tab-2")
        XCTAssertTrue(tab2First.shouldStart)
        XCTAssertEqual(coalescer.inFlightCount, 2)
        XCTAssertEqual(coalescer.takeNext(for: "tab-2"), 100)
        XCTAssertNil(coalescer.takeNext(for: "tab-2"))
        XCTAssertEqual(coalescer.inFlightCount, 1)

        // When tab-1 finishes frame 1, it jumps straight to frame 20 and then goes idle.
        XCTAssertEqual(coalescer.takeNext(for: "tab-1"), 20)
        XCTAssertNil(coalescer.takeNext(for: "tab-1"))
        XCTAssertEqual(coalescer.inFlightCount, 0)
        XCTAssertEqual(coalescer.pendingCount, 0)

        // Privacy clear discards pending unstarted frames cleanly.
        _ = coalescer.submit(21, for: "tab-1")
        _ = coalescer.takeNext(for: "tab-1")
        _ = coalescer.submit(22, for: "tab-1")
        XCTAssertEqual(coalescer.pendingCount, 1)
        coalescer.clearPending(for: "tab-1")
        XCTAssertEqual(coalescer.pendingCount, 0)
        XCTAssertNil(coalescer.takeNext(for: "tab-1"))
        XCTAssertEqual(coalescer.inFlightCount, 0)
    }

    func testLatestFrameCoalescerConcurrentBurstDeliversFinalFrameWithoutBacklog() {
        let coalescer = LatestFrameCoalescer<String, Int>()
        let processed = OSAllocatedUnfairLock(initialState: [Int]())
        let decodeGate = DispatchSemaphore(value: 0)
        let workerDone = DispatchSemaphore(value: 0)

        let (shouldStart, _) = coalescer.submit(0, for: "tab-burst")
        XCTAssertTrue(shouldStart)

        DispatchQueue.global(qos: .userInitiated).async {
            while let frame = coalescer.takeNext(for: "tab-burst") {
                if frame == 0 {
                    // Hold decode of frame 0 while a burst of 100 frames arrives.
                    decodeGate.wait()
                }
                processed.withLock { $0.append(frame) }
            }
            workerDone.signal()
        }

        // Wait briefly for frame 0 to be popped, then hammer 1...100 concurrently.
        Thread.sleep(forTimeInterval: 0.02)
        for n in 1...100 {
            let outcome = coalescer.submit(n, for: "tab-burst")
            XCTAssertFalse(outcome.shouldStart)
        }
        decodeGate.signal()

        XCTAssertEqual(workerDone.wait(timeout: .now() + 2.0), .success)
        let finalProcessed = processed.withLock { $0 }

        XCTAssertEqual(finalProcessed, [0, 100], "Burst of 100 frames during decode should coalesce to [0, 100]")
    }

    // MARK: - 5. Bug #7 Regression: Tab-Indented AX Diff & axOutlineIsDiff Recognition

    func testWindowSnapshotRecognizesTabIndentedAXDiffsAndAxOutlineIsDiff() throws {
        let existingDiff = SnapshotDiff(
            added: [ElementNode(id: "@b1", role: "AXButton", title: "Save", frame: ScreenRect(x: 0, y: 0, width: 60, height: 24))],
            removedIds: [],
            changed: [],
            summary: "1 added"
        )

        // 1. Tab-indented diff (`+\t` / `~\t`) without explicit axOutlineIsDiff is recognized as a diff!
        let tabDiffSnap = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Google Chrome"),
            timestampMs: 1,
            latencyMs: 1.0,
            diff: existingDiff,
            pageState: PageState(readableText: "Huge unchanged article body"),
            axOutline: "~\t@b1 btn Save (Updated)\n+\t\t@b2 btn Publish"
        )
        let tabSummary = tabDiffSnap.formattedCompactSummary(returnDiffOnly: true)
        XCTAssertTrue(tabSummary.contains("~\t@b1 btn Save (Updated)"), "Tab-indented diff outline must not be discarded: \(tabSummary)")
        XCTAssertFalse(tabSummary.contains("Huge unchanged article body"), "Diff-only mode must omit full readableText")

        // 2. Diff starting with `Page:` (URL/title change) with `axOutlineIsDiff: true` is recognized as a diff and round-trips via Codable!
        let pageHeaderDiff = WindowSnapshot(
            app: AppDescriptor(pid: 0, name: "Google Chrome"),
            timestampMs: 2,
            latencyMs: 1.0,
            diff: existingDiff,
            pageState: PageState(readableText: "Unchanged body text"),
            axOutline: "Page: Updated Title | example.com\n~\t@b1 btn Save",
            axOutlineIsDiff: true
        )
        let encoded = try JSONEncoder().encode(pageHeaderDiff)
        let decoded = try JSONDecoder().decode(WindowSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.axOutlineIsDiff, true)
        let headerSummary = decoded.formattedCompactSummary(returnDiffOnly: true)
        XCTAssertTrue(headerSummary.contains("Page: Updated Title | example.com"), headerSummary)
        XCTAssertFalse(headerSummary.contains("Unchanged body text"))
    }

    // MARK: - 6. Bugs #8 & #10 Regressions: MCP Extract Routing, Formatting, Tool Schemas & includeOffscreen

    func testMCPExtractStepRoutesToBrowserFormatsConsoleBannerAndPublishesSchema() async throws {
        let captured = OSAllocatedUnfairLock(initialState: [RPCRequest]())
        let consolePayload = #"{"entries":[{"level":"warn","text":"Hello console","frameOrigin":"https://example.com"}],"droppedCount":0,"repeatedCount":0}"#
        let stub = StubService { req in
            captured.withLock { $0.append(req) }
            switch req.method {
            case .browserAct:
                let ext = BrowserExtractResult(
                    mode: "console",
                    tabId: 12,
                    url: "https://example.com",
                    latencyMs: 2.0,
                    rowCount: 1,
                    jsonResult: consolePayload
                )
                return RPCResponse.success(
                    id: req.id,
                    latencyMs: 3.0,
                    actionResult: BatchActionResult(
                        success: true,
                        totalLatencyMs: 3.0,
                        stepResults: [
                            ActionStepResult(
                                index: 0,
                                action: .extract,
                                success: true,
                                mechanism: "cdp-extract (console)",
                                latencyMs: 2.0,
                                message: "RAW_MULTILINE_LINE1\nRAW_MULTILINE_LINE2",
                                extractResult: ext
                            )
                        ]
                    ),
                    browserTabId: 12,
                    browserUrl: "https://example.com"
                )
            case .browserObserve:
                return RPCResponse.success(
                    id: req.id,
                    latencyMs: 1.0,
                    snapshot: WindowSnapshot(app: AppDescriptor(pid: 0, name: "Chrome"), timestampMs: 1, latencyMs: 1.0),
                    browserTabId: 12
                )
            default:
                return RPCResponse.success(id: req.id, latencyMs: 0.5)
            }
        }

        let mcp = MCPStdioServer(socketPath: makeTempSocketPath(prefix: "usemac-mcp-ext"), fallbackService: stub)
        defer { mcp.close() }

        // 1. Untargeted `usemac_act` with `{ action: "extract" }` routes to `.browserAct` (NOT native `.act`)!
        let actRaw = await mcp.processLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"usemac_act","arguments":{"steps":[{"action":"extract","mode":"console"}]}}}"#)
        let actObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(actRaw).utf8)) as? [String: Any])
        let actResult = try XCTUnwrap(actObj["result"] as? [String: Any])
        XCTAssertEqual(actResult["isError"] as? Bool, false)
        let actText = try XCTUnwrap((actResult["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertEqual(captured.withLock { $0.first?.method }, .browserAct, "action: extract must route to browserAct even without tabId/profile")
        XCTAssertTrue(actText.contains("--- CONSOLE LOGS (untrusted page data) ---"), "Console extract step must render untrusted banner: \(actText)")
        XCTAssertTrue(actText.contains("Hello console"), actText)
        XCTAssertFalse(actText.contains("RAW_MULTILINE_LINE1"), "Raw step.message must not be dumped onto summary line when extractResult is present: \(actText)")

        // 2. `usemac_observe` forwards `includeOffscreen` and `includeDiff` to BrowserObserveParams!
        _ = await mcp.processLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"usemac_observe","arguments":{"tabId":12,"includeOffscreen":true,"includeDiff":true}}}"#)
        let obsReq = try XCTUnwrap(captured.withLock { $0.last })
        XCTAssertEqual(obsReq.method, .browserObserve)
        XCTAssertEqual(obsReq.browserObserve?.includeOffscreen, true)
        XCTAssertEqual(obsReq.browserObserve?.includeDiff, true)

        // 3. `tools/list` schema includes `"extract"` and its optional parameters!
        let listRaw = await mcp.processLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        let listObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(listRaw).utf8)) as? [String: Any])
        let tools = try XCTUnwrap((listObj["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let actTool = try XCTUnwrap(tools.first { ($0["name"] as? String) == "usemac_act" })
        let actSchemaProps = try XCTUnwrap((actTool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        let stepsItems = try XCTUnwrap((actSchemaProps["steps"] as? [String: Any])?["items"] as? [String: Any])
        let stepProps = try XCTUnwrap(stepsItems["properties"] as? [String: Any])
        let actionEnum = try XCTUnwrap((stepProps["action"] as? [String: Any])?["enum"] as? [String])
        XCTAssertTrue(actionEnum.contains("extract"), "ToolSchema must advertise extract step action")
        XCTAssertNotNil(stepProps["mode"])
        XCTAssertNotNil(stepProps["urlFilter"])
        XCTAssertNotNil(stepProps["level"])
        XCTAssertNotNil(stepProps["maxChars"])
        XCTAssertNotNil(stepProps["scanHorizontal"])
        XCTAssertNotNil(stepProps["scanVertical"])
    }

    // MARK: - 7. Bug #11 Regression: Global & task_complete Barriers in UnixSocketServer & MCPStdioServer

    func testGlobalPolicyAndTaskCompleteActAsTrueBarriersOnUnixSocket() throws {
        final class BarrierTimelineService: UseMacServiceProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var events: [String] = []

            func record(_ event: String) {
                lock.lock()
                events.append(event)
                lock.unlock()
            }

            func snapshotEvents() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }

            func handle(_ request: RPCRequest) async -> RPCResponse {
                record("start:\(request.id)")
                switch request.id {
                case "policy-barrier":
                    try? await Task.sleep(nanoseconds: 140_000_000)
                case "tab-act", "new-tab-open":
                    try? await Task.sleep(nanoseconds: 100_000_000)
                default:
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
                record("end:\(request.id)")
                return RPCResponse.success(id: request.id, latencyMs: 1.0, pong: request.id)
            }
        }

        let socketPath = makeTempSocketPath(prefix: "usemac-barrier")
        let service = BarrierTimelineService()
        let server = UnixSocketServer(socketPath: socketPath, service: service)
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        // Pipeline:
        // 1. set_policy ("global" barrier) MUST finish before tab-act, notes-act, and new-tab-open start!
        // 2. task_complete (barrier) MUST start only AFTER tab-act, notes-act, and new-tab-open ALL end!
        let requests = [
            RPCRequest(id: "policy-barrier", method: .setPolicy, policy: .readOnly),
            RPCRequest(id: "tab-act", method: .browserAct, browserAct: BrowserActParams(tabId: 42, steps: [ActionStep(action: .click, elementId: "@b1")]), taskId: "t1"),
            RPCRequest(id: "notes-act", method: .act, act: BatchActionRequest(app: "Notes", steps: [ActionStep(action: .click, elementId: "@e1")]), taskId: "t1"),
            RPCRequest(id: "new-tab-open", method: .browserOpen, browserOpen: BrowserOpenParams(url: "https://example.com", newTab: true), taskId: "t1"),
            RPCRequest(id: "task-done", method: .taskComplete, taskComplete: TaskCompleteParams(summary: "Done", taskId: "t1"), taskId: "t1")
        ]

        let responses = try sendPipelinedRequests(requests, to: socketPath)
        XCTAssertEqual(responses.count, 5)

        let events = service.snapshotEvents()
        let endPolicy = try XCTUnwrap(events.firstIndex(of: "end:policy-barrier"))
        let startTabAct = try XCTUnwrap(events.firstIndex(of: "start:tab-act"))
        let startNotesAct = try XCTUnwrap(events.firstIndex(of: "start:notes-act"))
        let startNewTab = try XCTUnwrap(events.firstIndex(of: "start:new-tab-open"))
        let endTabAct = try XCTUnwrap(events.firstIndex(of: "end:tab-act"))
        let endNotesAct = try XCTUnwrap(events.firstIndex(of: "end:notes-act"))
        let endNewTab = try XCTUnwrap(events.firstIndex(of: "end:new-tab-open"))
        let startTaskDone = try XCTUnwrap(events.firstIndex(of: "start:task-done"))

        XCTAssertLessThan(endPolicy, startTabAct, "browser_act must wait behind set_policy barrier: \(events)")
        XCTAssertLessThan(endPolicy, startNotesAct, "native act must wait behind set_policy barrier: \(events)")
        XCTAssertLessThan(endPolicy, startNewTab, "new-tab browser_open must wait behind set_policy barrier: \(events)")
        XCTAssertLessThan(endTabAct, startTaskDone, "task_complete must wait for in-flight browser_act: \(events)")
        XCTAssertLessThan(endNotesAct, startTaskDone, "task_complete must wait for in-flight native act: \(events)")
        XCTAssertLessThan(endNewTab, startTaskDone, "task_complete must wait for in-flight new-tab browser_open: \(events)")
    }

    func testMCPTargetOrderingGateEnforcesGlobalAndTaskCompleteBarriers() async throws {
        final class AsyncBarrierService: UseMacServiceProtocol, @unchecked Sendable {
            private let events = OSAllocatedUnfairLock(initialState: [String]())

            func snapshotEvents() -> [String] {
                events.withLock { $0 }
            }

            func handle(_ req: RPCRequest) async -> RPCResponse {
                let label = req.method.rawValue
                events.withLock { $0.append("start:\(label)") }
                if req.method == .skillSave {
                    try? await Task.sleep(nanoseconds: 140_000_000)
                } else if req.method == .browserAct {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                } else {
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
                events.withLock { $0.append("end:\(label)") }
                return RPCResponse.success(id: req.id, latencyMs: 1.0)
            }
        }

        let service = AsyncBarrierService()
        let mcp = MCPStdioServer(socketPath: makeTempSocketPath(prefix: "usemac-mcp-bar"), fallbackService: service)
        defer { mcp.close() }

        let saveTask = Task {
            await mcp.processLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"usemac_skill","arguments":{"action":"save","name":"demo","steps":[{"action":"click","elementId":"@b1"}]}}}"#)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        let actTask = Task {
            await mcp.processLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"usemac_act","arguments":{"tabId":42,"steps":[{"action":"click","elementId":"@b1"}]}}}"#)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        let completeTask = Task {
            await mcp.processLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"usemac_session","arguments":{"action":"task_complete","summary":"Done"}}}"#)
        }

        _ = await saveTask.value
        _ = await actTask.value
        _ = await completeTask.value
        let timeline = service.snapshotEvents()
        let endSave = try XCTUnwrap(timeline.firstIndex(of: "end:skill_save"))
        let startAct = try XCTUnwrap(timeline.firstIndex(of: "start:browser_act"))
        let endAct = try XCTUnwrap(timeline.firstIndex(of: "end:browser_act"))
        let startDone = try XCTUnwrap(timeline.firstIndex(of: "start:task_complete"))

        XCTAssertLessThan(endSave, startAct, "MCP browser_act must wait behind skill_save global barrier: \(timeline)")
        XCTAssertLessThan(endAct, startDone, "MCP task_complete must wait for in-flight browser_act: \(timeline)")
    }
}
