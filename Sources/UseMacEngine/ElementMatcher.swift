import Foundation
import UseMacProtocol

/// Text matching shared by `ElementMatch` resolution (engine) and tests. Case- and diacritic-insensitive,
/// whitespace collapsed.
public enum ElementMatcher {
    public static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    public static func normalizeRole(_ role: String) -> String {
        let lower = role.lowercased()
        return lower.hasPrefix("ax") ? String(lower.dropFirst(2)) : lower
    }

    /// Role matching for server-side `ElementFilter`, also accepting compact short role aliases
    /// (`btn`, `input`, `select`, `text`, `img`).
    public static func matchesFilterRole(_ wanted: String, actual: String) -> Bool {
        let normWant = normalizeRole(wanted.trimmingCharacters(in: .whitespacesAndNewlines))
        let normActual = normalizeRole(actual)
        if normWant == normActual { return true }
        switch normWant {
        case "btn": return normActual == "button"
        case "input": return normActual == "textfield" || normActual == "searchfield"
        case "select": return normActual == "popupbutton" || normActual == "combobox"
        case "text": return normActual == "statictext"
        case "img": return normActual == "image"
        default: return false
        }
    }

    public static func matches(
        role: String,
        title: String?,
        description: String?,
        value: String?,
        match: ElementMatch
    ) -> Bool {
        matchesLazy(
            role: role,
            match: match,
            title: { title },
            description: { description },
            value: { value }
        )
    }

    /// Short-circuiting variant of `matches`: checks `match.role` FIRST before calling any attribute
    /// closures, and only invokes `value()` when `match.value != nil || match.text != nil`.
    public static func matchesLazy(
        role: String,
        match: ElementMatch,
        title fetchTitle: () -> String?,
        description fetchDescription: () -> String?,
        value fetchValue: () -> String?
    ) -> Bool {
        guard !match.isEmpty else { return false }
        if let wantRole = match.role, !wantRole.isEmpty,
           normalizeRole(wantRole) != normalizeRole(role) {
            return false
        }

        let exact = match.exact == true
        var cachedTitle: String??
        var cachedDesc: String??
        var cachedValue: String??

        func getTitle() -> String? {
            if let existing = cachedTitle { return existing }
            let resolved = fetchTitle()
            cachedTitle = resolved
            return resolved
        }

        func getDescription() -> String? {
            if let existing = cachedDesc { return existing }
            let resolved = fetchDescription()
            cachedDesc = resolved
            return resolved
        }

        func getValue() -> String? {
            if let existing = cachedValue { return existing }
            let resolved = fetchValue()
            cachedValue = resolved
            return resolved
        }

        func matchesCandidate(_ candidate: String?, want: String) -> Bool {
            guard let candidate, !candidate.isEmpty else { return false }
            let have = normalize(candidate)
            return exact ? have == want : have.contains(want)
        }

        if let needTitle = match.title, !needTitle.isEmpty {
            let want = normalize(needTitle)
            if !matchesCandidate(getTitle(), want: want) && !matchesCandidate(getDescription(), want: want) {
                return false
            }
        }

        if let needValue = match.value, !needValue.isEmpty {
            let want = normalize(needValue)
            if !matchesCandidate(getValue(), want: want) {
                return false
            }
        }

        if let needText = match.text, !needText.isEmpty {
            let want = normalize(needText)
            if !matchesCandidate(getTitle(), want: want)
                && !matchesCandidate(getDescription(), want: want)
                && !matchesCandidate(getValue(), want: want) {
                return false
            }
        }

        return true
    }
}
