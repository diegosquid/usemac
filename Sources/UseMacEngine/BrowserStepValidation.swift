import Foundation
import UseMacProtocol

/// Shape checks on browser commands that the daemon makes before anything is sent to Chrome.
public enum BrowserStepValidation {
    public static func invalidStepMessage(in steps: [ActionStep]) -> String? {
        if let message = targetlessSetValueMessage(in: steps) {
            return message
        }
        for (index, step) in steps.enumerated() {
            if step.action == .saveFile {
                return "saveFile at step index \(index) is only for native macOS Save panels (act). In Chrome, click the download control and inspect stepResults[].downloadPath or browser_extract mode=\"downloads\"."
            }
            if step.action == .extract {
                let mode = (step.mode ?? "text").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let allowed: Set<String> = ["text", "tables", "kpis", "network", "auto", "console"]
                if !allowed.contains(mode) {
                    return "extract at step index \(index) supports only mode: text, tables, kpis, network, auto, or console (got \"\(mode)\")."
                }
            }
            if step.action == .waitForHuman, !hasText(step.text) {
                return "waitForHuman at step index \(index) requires text explaining what the person should do."
            }
            if step.action == .drag {
                if !namesTarget(step) {
                    return "drag at step index \(index) requires a source: pass elementId, selector, match, or both x and y."
                }
                let hasDestination = hasText(step.toElementId) || hasText(step.toSelector) || hasMatch(step.toMatch)
                    || (step.toX != nil && step.toY != nil)
                if !hasDestination {
                    return "drag at step index \(index) requires a destination: pass toElementId, toSelector, toMatch, or both toX and toY."
                }
            }
        }
        return nil
    }

    public static func invalidDialogActionMessage(_ dialogAction: String?) -> String? {
        guard let action = dialogAction?.lowercased(), action != "accept", action != "dismiss" else {
            return nil
        }
        return "dialogAction must be \"accept\" or \"dismiss\"."
    }

    /// Why the batch can't run because a `setValue` names no field, or nil when every `setValue` has a target.
    ///
    /// A browser `setValue` replaces a field's text. With no `elementId`, `selector` or point, the extension used to
    /// press ⌘A and Backspace and type into whatever had focus in the page, and report success. Typing into the
    /// focused element is what `type` is for.
    static func targetlessSetValueMessage(in steps: [ActionStep]) -> String? {
        guard let index = steps.firstIndex(where: { $0.action == .setValue && !namesTarget($0) }) else {
            return nil
        }
        return "setValue at step index \(index) names no field: pass elementId, selector, match, or x and y. "
            + "Nothing ran. To type into the focused field, use type."
    }

    public static func invalidEmulationMessage(_ emulation: BrowserEmulationParams?) -> String? {
        emulation?.validationError()
    }

    static func hasText(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static func hasMatch(_ match: ElementMatch?) -> Bool {
        [match?.role, match?.title, match?.value, match?.text].contains(where: hasText)
    }

    static func namesTarget(_ step: ActionStep) -> Bool {
        hasText(step.elementId) || hasText(step.selector) || hasMatch(step.match) || (step.x != nil && step.y != nil)
    }
}
