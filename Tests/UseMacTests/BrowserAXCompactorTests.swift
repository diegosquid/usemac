import Foundation
import XCTest
@testable import UseMacEngine
@testable import UseMacProtocol

final class BrowserAXCompactorTests: XCTestCase {

    // MARK: - 1. Role Normalization & URL Shortening

    func testRoleNormalizationMapsChromeAndMacRoles() {
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("RootWebArea"), "web")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("AXWebArea"), "web")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("navigation"), "nav")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("textbox"), "input")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("textbox", tagName: "textarea"), "textarea")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("combobox"), "combobox")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("button"), "btn")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("AXButton"), "btn")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("link"), "link")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("StaticText"), "text")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("InlineTextBox"), "inlinetextbox")
        XCTAssertEqual(BrowserAXCompactor.normalizedRole("GenericContainer"), "container")
    }

    func testURLShorteningAndUnsafeSchemeDropping() {
        XCTAssertEqual(BrowserAXCompactor.shortenURL("https://www.example.com/app/"), "example.com/app")
        XCTAssertEqual(BrowserAXCompactor.shortenURL("http://docs.example.org/"), "docs.example.org")
        XCTAssertEqual(BrowserAXCompactor.shortenURL("https://sub.domain.test/a?b=1"), "sub.domain.test/a?b=1")
        XCTAssertNil(BrowserAXCompactor.shortenURL("data:image/png;base64,iVBORw0KGgo="))
        XCTAssertNil(BrowserAXCompactor.shortenURL("javascript:void(0)"))
        XCTAssertNil(BrowserAXCompactor.shortenURL("blob:https://example.com/123"))
        XCTAssertNil(BrowserAXCompactor.shortenURL("   "))
    }

    // MARK: - 2. Structural Compaction (Ignored, InlineTextBox, Wrappers, LabelledBy, Empty Tables, Viewport-First)

    func testStructuralCompactionStripsNoiseFoldsLabelsPrunesTablesAndPreservesViewportFirst() {
        let compactor = BrowserAXCompactor()
        let nodes: [BrowserAXWireNode] = [
            // Root web area
            BrowserAXWireNode(nodeId: "1", backendNodeId: 100, role: "RootWebArea", name: "Demo App", childIds: ["2", "3", "8", "14", "15", "20"]),
            // Ignored node whose non-ignored child must be reparented upward
            BrowserAXWireNode(nodeId: "2", backendNodeId: 101, role: "generic", ignored: true, childIds: ["2a"]),
            BrowserAXWireNode(nodeId: "2a", backendNodeId: 102, role: "button", name: "Save", childIds: ["2b"]),
            // Duplicate StaticText matching parent button's name + InlineTextBox leaf
            BrowserAXWireNode(nodeId: "2b", backendNodeId: 103, role: "StaticText", name: "Save", childIds: ["2c"]),
            BrowserAXWireNode(nodeId: "2c", backendNodeId: 104, role: "InlineTextBox", name: "Save"),
            // Single-child generic wrapper chain around a link with https://www. URL + data: URI image
            BrowserAXWireNode(nodeId: "3", backendNodeId: 105, role: "generic", childIds: ["4"]),
            BrowserAXWireNode(nodeId: "4", backendNodeId: 106, role: "GenericContainer", childIds: ["5"]),
            BrowserAXWireNode(nodeId: "5", backendNodeId: 107, role: "link", name: "Home", url: "https://www.example.com/home/"),
            // aria-labelledby duplicate text folding
            BrowserAXWireNode(nodeId: "8", backendNodeId: 108, role: "navigation", name: "Primary Nav", childIds: ["9", "10"], labelledByIds: ["9"]),
            BrowserAXWireNode(nodeId: "9", backendNodeId: 109, role: "StaticText", name: "Primary Nav"),
            BrowserAXWireNode(nodeId: "10", backendNodeId: 110, role: "link", name: "Data Link", url: "data:text/html,hi"),
            // Table with an empty row AND an empty column (col 1 is empty in every row)
            BrowserAXWireNode(nodeId: "14", backendNodeId: 114, role: "table", childIds: ["r1", "r2", "r3"]),
            BrowserAXWireNode(nodeId: "r1", backendNodeId: 115, role: "row", childIds: ["r1c0", "r1c1", "r1c2"]),
            BrowserAXWireNode(nodeId: "r1c0", backendNodeId: 116, role: "cell", name: "Name"),
            BrowserAXWireNode(nodeId: "r1c1", backendNodeId: 117, role: "cell"),
            BrowserAXWireNode(nodeId: "r1c2", backendNodeId: 118, role: "cell", name: "Price"),
            BrowserAXWireNode(nodeId: "r2", backendNodeId: 119, role: "row", childIds: ["r2c0", "r2c1", "r2c2"]),
            BrowserAXWireNode(nodeId: "r2c0", backendNodeId: 120, role: "cell"),
            BrowserAXWireNode(nodeId: "r2c1", backendNodeId: 121, role: "cell"),
            BrowserAXWireNode(nodeId: "r2c2", backendNodeId: 122, role: "cell"),
            BrowserAXWireNode(nodeId: "r3", backendNodeId: 123, role: "row", childIds: ["r3c0", "r3c1", "r3c2"]),
            BrowserAXWireNode(nodeId: "r3c0", backendNodeId: 124, role: "cell", name: "Widget"),
            BrowserAXWireNode(nodeId: "r3c1", backendNodeId: 125, role: "cell"),
            BrowserAXWireNode(nodeId: "r3c2", backendNodeId: 126, role: "cell", name: "$9"),
            // Tab indicator node MUST be stripped
            BrowserAXWireNode(nodeId: "15", backendNodeId: 130, role: "dialog", name: "UseMac is controlling this tab", domId: "usemac-tab-indicator"),
            // Offscreen node MUST be excluded from visible section and counted in offscreenCount
            BrowserAXWireNode(nodeId: "20", backendNodeId: 140, role: "button", name: "Footer Button", offscreen: true)
        ]

        let result = compactor.compact(
            tabKey: "prof:1",
            url: "https://www.example.com/app/",
            title: "Demo App",
            nodes: nodes,
            mode: .auto
        )

        XCTAssertFalse(result.isDiff)
        XCTAssertEqual(result.offscreenCount, 1)
        XCTAssertTrue(result.outline.contains("Page: Demo App | example.com/app"))
        XCTAssertTrue(result.outline.contains("btn Save"))
        XCTAssertTrue(result.outline.contains("link Home -> example.com/home"))
        XCTAssertTrue(result.outline.contains("nav Primary Nav"))
        XCTAssertTrue(result.outline.contains("Offscreen: 1 elements"))

        // Noise removed:
        XCTAssertFalse(result.outline.contains("InlineTextBox"))
        XCTAssertFalse(result.outline.contains("container"))
        XCTAssertFalse(result.outline.contains("data:text/html"))
        XCTAssertFalse(result.outline.contains("usemac-tab-indicator"))
        XCTAssertFalse(result.outline.contains("UseMac is controlling"))
        XCTAssertFalse(result.outline.contains("Footer Button"), "Offscreen node summarized by default")

        // Duplicate StaticText folded (only one occurrence of "Save" and "Primary Nav"):
        XCTAssertEqual(result.outline.components(separatedBy: "Save").count - 1, 1)
        XCTAssertEqual(result.outline.components(separatedBy: "Primary Nav").count - 1, 1)

        // Empty row & empty column pruned (only 2 rows and 4 non-empty cells remain):
        XCTAssertEqual(result.outline.components(separatedBy: " row").count - 1, 2)
        XCTAssertEqual(result.outline.components(separatedBy: " cell ").count - 1, 4)
    }

    // MARK: - 3. Identity Stability, Range-Compressed Removals & No-Op Diff

    func testIdentityStabilityAndRangeCompressedRemovedRefs() {
        XCTAssertEqual(
            BrowserAXCompactor.compressRemovedRefs(["@b12", "@b10", "@b11", "@b14", "@b13", "@b30", "@b11", "@b40", "@b41"]),
            "@b10-@b14, @b30, @b40-@b41"
        )

        let compactor = BrowserAXCompactor()
        let baseNodes: [BrowserAXWireNode] = (1...25).map { i in
            BrowserAXWireNode(
                nodeId: "n\(i)",
                backendNodeId: 1000 + i,
                targetId: "main",
                role: "button",
                name: "Item \(i)",
                depth: 1
            )
        }

        let first = compactor.compact(tabKey: "prof:2", url: "https://example.com", title: "List", nodes: baseNodes, mode: .diff)
        XCTAssertFalse(first.isDiff)
        let id5Before = first.refToBackendNodeId.first(where: { $0.value == 1005 })?.key
        XCTAssertEqual(id5Before, "@b5")

        // Identical second pass -> 1-line "No changes."
        let same = compactor.compact(tabKey: "prof:2", url: "https://example.com", title: "List", nodes: baseNodes, mode: .diff)
        XCTAssertTrue(same.isDiff)
        XCTAssertTrue(same.noChanges)
        XCTAssertEqual(same.outline, "No changes.")

        // Mutate: keep 1..9 (change #5), remove 10..24, keep 25, add brand new backendNodeId 9999
        var updated: [BrowserAXWireNode] = []
        for i in 1...9 {
            updated.append(BrowserAXWireNode(
                nodeId: "n\(i)",
                backendNodeId: 1000 + i,
                targetId: "main",
                role: "button",
                name: i == 5 ? "Item 5 (Updated)" : "Item \(i)",
                depth: 1
            ))
        }
        updated.append(BrowserAXWireNode(nodeId: "n25", backendNodeId: 1025, targetId: "main", role: "button", name: "Item 25", depth: 1))
        updated.append(BrowserAXWireNode(nodeId: "nNew", backendNodeId: 9999, targetId: "main", role: "link", name: "New Link", url: "https://example.com/new", depth: 1))

        let diff = compactor.compact(tabKey: "prof:2", url: "https://example.com", title: "List", nodes: updated, mode: .diff)
        XCTAssertTrue(diff.isDiff)
        XCTAssertFalse(diff.noChanges)
        XCTAssertEqual(diff.changedCount, 1)
        XCTAssertEqual(diff.addedCount, 1)
        XCTAssertEqual(diff.removedCount, 15)
        XCTAssertEqual(diff.refToBackendNodeId["@b5"], 1005, "Unchanged/updated backendNodeId keeps exact same refId")
        XCTAssertEqual(diff.refToBackendNodeId["@b25"], 1025)
        XCTAssertTrue(diff.outline.contains("Removed: @b10-@b24"), diff.outline)
        XCTAssertTrue(diff.outline.contains("~\t\t@b5 btn Item 5 (Updated)"), diff.outline)
        XCTAssertTrue(diff.outline.contains("+\t\t@b26 link New Link -> example.com/new"), diff.outline)
    }

    // MARK: - 4. OpenAI Auto-Diff Gate (>= 1024 B AND >= 30%)

    func testAutoDiffGateEnforcesBothByteThresholdAndSavingsRatio() {
        let compactor = BrowserAXCompactor()

        // Case A: Small page (< 1024 bytes) -> auto mode MUST emit full outline even with 1 tiny change.
        let smallNodes = (1...5).map { (i: Int) in
            BrowserAXWireNode(backendNodeId: i, role: "button", name: "Btn \(i)", depth: 0)
        }
        let smallFirst = compactor.compact(tabKey: "small", url: "https://example.com", title: "Small", nodes: smallNodes, mode: .auto)
        XCTAssertLessThan(smallFirst.fullByteCount, 1024)
        var smallChanged = smallNodes
        smallChanged[0].name = "Btn 1 Edited"
        let smallSecond = compactor.compact(tabKey: "small", url: "https://example.com", title: "Small", nodes: smallChanged, mode: .auto)
        XCTAssertFalse(smallSecond.isDiff, "Must emit full outline when savedBytes < 1024")

        // Case B: Large page (> 3000 bytes) with 2 edits -> savedBytes >= 1024 AND savedRatio >= 0.30 -> emits diff!
        let largeNodes = makeSyntheticTree(count: 150)
        let largeFirst = compactor.compact(tabKey: "large", url: "https://app.example.com/board", title: "Board", nodes: largeNodes, mode: .auto)
        XCTAssertGreaterThan(largeFirst.fullByteCount, 3000)

        var minorChange = largeNodes
        minorChange[10].name = "Updated Control 10"
        let largeDiff = compactor.compact(tabKey: "large", url: "https://app.example.com/board", title: "Board", nodes: minorChange, mode: .auto)
        XCTAssertTrue(largeDiff.isDiff, "Expected diff when savedBytes >= 1024 and savedRatio >= 0.30")
        XCTAssertGreaterThanOrEqual(largeDiff.savedBytes, BrowserAXCompactor.autoDiffMinSavedBytes)
        XCTAssertGreaterThanOrEqual(largeDiff.savedRatio, BrowserAXCompactor.autoDiffMinSavedRatio)

        // Case C: Large page with heavy churn (80% changed) -> savedRatio < 0.30 -> falls back to full outline!
        var heavyChurn = minorChange
        for idx in 1..<Int(Double(heavyChurn.count) * 0.85) {
            heavyChurn[idx].name = "Completely Rewritten Item Number \(idx) With Extra Description"
        }
        let largeFallback = compactor.compact(tabKey: "large", url: "https://app.example.com/board", title: "Board", nodes: heavyChurn, mode: .auto)
        XCTAssertFalse(largeFallback.isDiff, "Heavy churn (< 30% saved) must fall back to full compact outline in auto mode")

        // Case D: Identical large page -> emits 1-line "No changes."
        let largeNoOp = compactor.compact(tabKey: "large", url: "https://app.example.com/board", title: "Board", nodes: heavyChurn, mode: .auto)
        XCTAssertTrue(largeNoOp.isDiff)
        XCTAssertTrue(largeNoOp.noChanges)
        XCTAssertEqual(largeNoOp.outline, "No changes.")
    }

    // MARK: - 5. Fallback compactFromElements

    func testCompactFromElementsProducesViewportFirstOutlineAndDiff() {
        let compactor = BrowserAXCompactor()
        let elements: [ElementNode] = [
            ElementNode(id: "@b1", role: "AXButton", title: "Submit", frame: ScreenRect(x: 10, y: 10, width: 80, height: 30), actions: ["AXPress"]),
            ElementNode(id: "@b2", role: "AXTextField", title: "Email", value: "a@b.com", focused: true, frame: ScreenRect(x: 10, y: 50, width: 200, height: 30)),
            ElementNode(id: "@b3", role: "AXLink", title: "Footer Privacy", frame: ScreenRect(x: 10, y: 1600, width: 100, height: 20), offscreen: true)
        ]

        let res1 = compactor.compactFromElements(tabKey: "el:1", url: "https://www.acme.test/form", title: "Form", elements: elements, mode: .full)
        XCTAssertFalse(res1.isDiff)
        XCTAssertEqual(res1.visibleCount, 2)
        XCTAssertEqual(res1.offscreenCount, 1)
        XCTAssertTrue(res1.outline.contains("@b1 btn Submit"))
        XCTAssertTrue(res1.outline.contains("@b2 input (focused) Email val=\"a@b.com\""))
        XCTAssertTrue(res1.outline.contains("Offscreen: 1 elements"))
        XCTAssertTrue(res1.outline.contains("Focused: @b2 input (focused) Email val=\"a@b.com\""))

        var updated = elements
        updated[1].value = "user@acme.test"
        let res2 = compactor.compactFromElements(tabKey: "el:1", url: "https://www.acme.test/form", title: "Form", elements: updated, mode: .diff)
        XCTAssertTrue(res2.isDiff)
        XCTAssertEqual(res2.changedCount, 1)
        XCTAssertTrue(res2.outline.contains("user@acme.test"))
    }

    // MARK: - 6. Performance Benchmark (< 5 ms on 500 Nodes)

    func testCompactorSpeedUnder5MsOn500Nodes() {
        let compactor = BrowserAXCompactor()
        let nodes = makeSyntheticTree(count: 500)
        var mutated = nodes
        mutated[42].name = "Edited Button 42"
        mutated[120].value = "new value"

        // Warm up
        _ = compactor.compact(tabKey: "perf-warm", url: "https://www.example.com/dashboard", title: "Dashboard", nodes: nodes, mode: .full)

        let iterations = 10
        var fullTotalNs: UInt64 = 0
        var diffTotalNs: UInt64 = 0
        for i in 0..<iterations {
            let key = "perf-\(i)"
            let t0 = DispatchTime.now().uptimeNanoseconds
            let fullRes = compactor.compact(tabKey: key, url: "https://www.example.com/dashboard", title: "Dashboard", nodes: nodes, mode: .auto)
            let t1 = DispatchTime.now().uptimeNanoseconds
            let diffRes = compactor.compact(tabKey: key, url: "https://www.example.com/dashboard", title: "Dashboard", nodes: mutated, mode: .auto)
            let t2 = DispatchTime.now().uptimeNanoseconds

            XCTAssertFalse(fullRes.isDiff)
            XCTAssertTrue(diffRes.isDiff)
            XCTAssertGreaterThanOrEqual(diffRes.savedRatio, 0.90)
            fullTotalNs += (t1 - t0)
            diffTotalNs += (t2 - t1)
        }

        let avgFullMs = Double(fullTotalNs) / Double(iterations) / 1_000_000.0
        let avgDiffMs = Double(diffTotalNs) / Double(iterations) / 1_000_000.0
        print(String(format: "[BrowserAXCompactor 500-node bench] full=%.3f ms, diff=%.3f ms", avgFullMs, avgDiffMs))
        XCTAssertLessThan(avgFullMs, 5.0, "Full 500-node compaction took \(avgFullMs) ms (budget < 5 ms)")
        XCTAssertLessThan(avgDiffMs, 5.0, "Diff 500-node compaction took \(avgDiffMs) ms (budget < 5 ms)")
    }

    // MARK: - Helpers

    private func makeSyntheticTree(count: Int) -> [BrowserAXWireNode] {
        var nodes: [BrowserAXWireNode] = []
        nodes.reserveCapacity(count)
        let childIds = (1..<count).map { "n\($0)" }
        nodes.append(BrowserAXWireNode(
            nodeId: "n0",
            backendNodeId: 10_000,
            role: "RootWebArea",
            name: "Synthetic Benchmark Page",
            childIds: childIds
        ))
        let roles = ["button", "link", "textbox", "StaticText", "checkbox", "heading", "combobox"]
        for i in 1..<count {
            let role = roles[i % roles.count]
            let isOffscreen = i > Int(Double(count) * 0.75)
            nodes.append(BrowserAXWireNode(
                nodeId: "n\(i)",
                backendNodeId: 10_000 + i,
                role: role,
                name: "Interactive Element #\(i) Label",
                value: role == "textbox" ? "value-\(i)" : nil,
                url: role == "link" ? "https://www.example.com/item/\(i)" : nil,
                focused: i == 3,
                offscreen: isOffscreen
            ))
        }
        return nodes
    }
}
