import Foundation

/// Browser emulation only covers what leaves a tab's layout alone: `prefers-color-scheme` and touch input.
/// UseMac never changes a tab's viewport or layout size, for any tab or request, so width, height, scale,
/// `mobile` and device presets are decoded only to be refused with a clear message (never silently dropped).
public enum BrowserEmulationPreset: String, Codable, Equatable, Sendable, CaseIterable {
    case reset
}

public enum BrowserColorScheme: String, Codable, Equatable, Sendable, CaseIterable {
    case dark
    case light
    case system
}

public struct ResolvedBrowserEmulationSpec: Codable, Equatable, Sendable {
    public var reset: Bool
    public var touch: Bool?
    public var colorScheme: BrowserColorScheme?

    public init(reset: Bool, touch: Bool? = nil, colorScheme: BrowserColorScheme? = nil) {
        self.reset = reset
        self.touch = touch
        self.colorScheme = colorScheme
    }
}

public struct BrowserEmulationParams: Codable, Equatable, Sendable {
    public static let viewportLockedMessage =
        "UseMac never changes a tab's viewport size, so width, height, scale and device presets are not supported. "
        + "Screenshots are scaled or cropped instead; emulation only sets colorScheme and touch."

    /// Removed device presets, refused with `viewportLockedMessage`.
    static let viewportPresets: Set<String> = ["mobile", "tablet", "desktop"]

    public var preset: String?
    public var touch: Bool?
    public var colorScheme: String?
    /// Decoded only to refuse it: UseMac never resizes a tab.
    public private(set) var requestsViewportChange = false

    public init(preset: String? = nil, touch: Bool? = nil, colorScheme: String? = nil) {
        self.preset = preset
        self.touch = touch
        self.colorScheme = colorScheme
    }

    private enum CodingKeys: String, CodingKey {
        case preset, touch, colorScheme
        case width, height, scale, deviceScaleFactor, mobile
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.preset = try c.decodeIfPresent(String.self, forKey: .preset)
        self.touch = try c.decodeIfPresent(Bool.self, forKey: .touch)
        self.colorScheme = try c.decodeIfPresent(String.self, forKey: .colorScheme)
        self.requestsViewportChange = try [CodingKeys.width, .height, .scale, .deviceScaleFactor, .mobile].contains {
            try c.contains($0) && !c.decodeNil(forKey: $0)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(preset, forKey: .preset)
        try c.encodeIfPresent(touch, forKey: .touch)
        try c.encodeIfPresent(colorScheme, forKey: .colorScheme)
    }

    public var isEmpty: Bool {
        !requestsViewportChange && touch == nil && [preset, colorScheme].allSatisfy {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        }
    }

    public var isResetOnly: Bool {
        normalizedPreset == .reset && touch == nil && !requestsViewportChange
            && (colorScheme == nil || normalizedColorScheme == .system)
    }

    public func validationError() -> String? {
        if requestsViewportChange || preset.map(Self.normalizedName).map(Self.viewportPresets.contains) == true {
            return Self.viewportLockedMessage
        }
        if isEmpty {
            return "Emulation requires colorScheme, touch, or preset reset."
        }
        if preset != nil && normalizedPreset == nil {
            return "preset must be reset."
        }
        if colorScheme != nil && normalizedColorScheme == nil {
            return "colorScheme must be one of: dark, light, system."
        }
        if normalizedPreset == .reset && !isResetOnly {
            return "The reset preset cannot be combined with overrides other than colorScheme system."
        }
        return nil
    }

    public func resolvedSpec() -> ResolvedBrowserEmulationSpec? {
        guard validationError() == nil else { return nil }
        if normalizedPreset == .reset { return .init(reset: true, colorScheme: .system) }
        return .init(reset: false, touch: touch, colorScheme: normalizedColorScheme)
    }

    private var normalizedPreset: BrowserEmulationPreset? {
        preset.map(Self.normalizedName).flatMap(BrowserEmulationPreset.init(rawValue:))
    }

    private var normalizedColorScheme: BrowserColorScheme? {
        colorScheme.map(Self.normalizedName).flatMap(BrowserColorScheme.init(rawValue:))
    }

    private static func normalizedName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
