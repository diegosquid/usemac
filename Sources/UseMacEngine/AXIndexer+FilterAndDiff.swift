import ApplicationServices
import CoreGraphics
import Foundation
import UseMacProtocol

extension AXIndexer {
    /// Applies an optional server-side `ElementFilter` (`role`, `text`, `viewportOnly`) to element nodes.
    public static func applyFilter(_ elements: [ElementNode], filter: ElementFilter?) -> [ElementNode] {
        guard let filter else { return elements }
        let wantRole = filter.role?.trimmingCharacters(in: .whitespacesAndNewlines)
        let wantText = filter.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normText = (wantText?.isEmpty == false) ? ElementMatcher.normalize(wantText!) : nil
        let viewportOnly = filter.viewportOnly == true

        if (wantRole == nil || wantRole?.isEmpty == true) && normText == nil && !viewportOnly {
            return elements
        }

        return elements.filter { node in
            if viewportOnly {
                if node.offscreen == true || node.frame.width < 2 || node.frame.height < 2 {
                    return false
                }
            }
            if let wantRole, !wantRole.isEmpty {
                if !ElementMatcher.matchesFilterRole(wantRole, actual: node.role) {
                    return false
                }
            }
            if let normText {
                let titleMatch = node.title.map { ElementMatcher.normalize($0).contains(normText) } ?? false
                let valueMatch = node.value.map { ElementMatcher.normalize($0).contains(normText) } ?? false
                if !titleMatch && !valueMatch {
                    return false
                }
            }
            return true
        }
    }

    internal static func filteringSnapshot(_ snapshot: WindowSnapshot, with filter: ElementFilter) -> WindowSnapshot {
        var filtered = snapshot
        filtered.elements = applyFilter(snapshot.elements, filter: filter)
        if var diff = snapshot.diff {
            diff.added = applyFilter(diff.added, filter: filter)
            diff.changed = applyFilter(diff.changed, filter: filter)
            if diff.added.isEmpty && diff.removedIds.isEmpty && diff.changed.isEmpty {
                diff.summary = "no changes"
            } else {
                diff.summary = "+\(diff.added.count) added, -\(diff.removedIds.count) removed, ~\(diff.changed.count) changed"
            }
            filtered.diff = diff
        }
        return filtered
    }

    static func looksLikeElectronOrChromium(app: AppDescriptor, elements: [ElementNode]) -> Bool {
        if elements.contains(where: { $0.role == "AXWebArea" }) {
            return true
        }
        let bid = (app.bundleId ?? "").lowercased()
        let name = app.name.lowercased()
        let tokens = [
            "electron", "chromium", "chrome", "brave", "thebrowser", "edgemac", "vivaldi", "opera",
            "vscode", "slack", "discord", "notion", "linear", "figma", "obsidian", "cursor",
            "spotify", "postman", "teams", "todesktop", "whatsapp", "claude"
        ]
        if tokens.contains(where: { bid.contains($0) || name.contains($0) }) {
            return true
        }
        return elements.isEmpty || (elements.count <= 2 && elements.allSatisfy {
            $0.role == "AXWindow" || $0.role == "AXGroup" || $0.role == "AXWebArea"
        })
    }

    static func framesWithinJitter(_ a: ScreenRect, _ b: ScreenRect, tolerance: Double = diffFrameTolerancePx) -> Bool {
        abs(a.x - b.x) < tolerance
            && abs(a.y - b.y) < tolerance
            && abs(a.width - b.width) < tolerance
            && abs(a.height - b.height) < tolerance
    }

    static func nodesSignificantlyDiffer(_ old: ElementNode, _ new: ElementNode, frameTolerance: Double = diffFrameTolerancePx) -> Bool {
        if old.role != new.role { return true }
        if old.title != new.title { return true }
        if old.value != new.value { return true }
        if old.enabled != new.enabled { return true }
        if old.focused != new.focused { return true }
        if old.offscreen != new.offscreen { return true }
        if old.actions != new.actions { return true }
        return !framesWithinJitter(old.frame, new.frame, tolerance: frameTolerance)
    }

    static func computeDiff(previous: WindowSnapshot?, current: [ElementNode]) -> SnapshotDiff? {
        guard let previous else { return nil }

        let oldById = Dictionary(previous.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newById = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var added: [ElementNode] = []
        var changed: [ElementNode] = []
        var removedIds: [String] = []

        for node in current {
            if let old = oldById[node.id] {
                if nodesSignificantlyDiffer(old, node) {
                    changed.append(node)
                }
            } else {
                added.append(node)
            }
        }

        for oldNode in previous.elements where newById[oldNode.id] == nil {
            removedIds.append(oldNode.id)
        }

        let summary: String
        if added.isEmpty && removedIds.isEmpty && changed.isEmpty {
            summary = "no changes"
        } else {
            summary = "+\(added.count) added, -\(removedIds.count) removed, ~\(changed.count) changed"
        }

        return SnapshotDiff(
            added: added,
            removedIds: removedIds,
            changed: changed,
            summary: summary
        )
    }
}
