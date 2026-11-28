import Foundation
import Darwin

public enum UseMacDefaults {
    public static let version = "1.0.0-rc.2"
    public static let buildNumber = "69"
    /// Version of the agent-facing protocol (socket methods and fields, error codes, CLI exit codes, MCP tool
    /// names). Bump it only for a breaking change; additive changes keep it. See docs/COMPATIBILITY.md.
    public static let protocolVersion = 1
    /// The socket methods this build answers, sorted. Derived from `RPCMethod` so it cannot drift.
    public static let protocolCapabilities: [String] = RPCMethod.allCases.map(\.rawValue).sorted()
    public static let applicationSupportFolderName = "UseMac"

    /// Private per-user folder (mode 0700) that holds the default socket, like tmux's `/tmp/tmux-$UID`.
    public static var defaultSocketDirectory: String {
        "/tmp/usemac-\(getuid())"
    }

    public static var defaultSocketPath: String {
        if let env = ProcessInfo.processInfo.environment["USEMAC_SOCKET"], !env.isEmpty {
            return env
        }
        return "\(defaultSocketDirectory)/usemac.sock"
    }

    /// Per-user private directory (inside the user's 0700 temporary directory), never the shared `/tmp`.
    public static let captureDirectory: String = {
        let base = (NSTemporaryDirectory() as NSString).standardizingPath
        return (base as NSString).appendingPathComponent("usemac-captures")
    }()
    public static let defaultExtensionPort: UInt16 = 49222
    public static let defaultAppcastURL = "https://usemac.app/appcast.xml"

    /// Set this to the 32-character Chrome Web Store ID once approved (or via Info.plist key `UseMacChromeExtensionID`).
    public static var chromeWebStoreExtensionId: String? {
        if let env = ProcessInfo.processInfo.environment["USEMAC_CHROME_EXTENSION_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        if let plistId = Bundle.main.object(forInfoDictionaryKey: "UseMacChromeExtensionID") as? String {
            let trimmed = plistId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// The extension's Chrome Web Store page, or nil while no valid store ID (32 letters a–p) is set.
    public static var chromeWebStoreListingURL: URL? {
        guard let id = chromeWebStoreExtensionId?.lowercased(),
              id.unicodeScalars.count == 32,
              id.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 112 }) else {
            return nil
        }
        return URL(string: "https://chromewebstore.google.com/detail/\(id)")
    }
}

public struct PermissionStatus: Codable, Equatable, Sendable {
    public var accessibilityGranted: Bool
    public var screenRecordingGranted: Bool

    public init(accessibilityGranted: Bool, screenRecordingGranted: Bool) {
        self.accessibilityGranted = accessibilityGranted
        self.screenRecordingGranted = screenRecordingGranted
    }
}

public enum GovernancePolicy: String, Codable, CaseIterable, Sendable {
    case autonomous
    case readOnly
    case confirmSensitive
    case paused
    /// "Ask": a sensitive step waits for the user to allow it in the HUD (denied when nobody answers in time).
    case ask
}

public struct TelemetrySummary: Codable, Equatable, Sendable {
    public var uptimeSeconds: Double
    public var totalRequests: Int
    public var totalActions: Int
    public var lastObserveLatencyMs: Double
    public var avgObserveLatencyMs: Double
    public var hotCacheHits: Int
    public var activeClients: Int

    public init(
        uptimeSeconds: Double = 0,
        totalRequests: Int = 0,
        totalActions: Int = 0,
        lastObserveLatencyMs: Double = 0,
        avgObserveLatencyMs: Double = 0,
        hotCacheHits: Int = 0,
        activeClients: Int = 0
    ) {
        self.uptimeSeconds = uptimeSeconds
        self.totalRequests = totalRequests
        self.totalActions = totalActions
        self.lastObserveLatencyMs = lastObserveLatencyMs
        self.avgObserveLatencyMs = avgObserveLatencyMs
        self.hotCacheHits = hotCacheHits
        self.activeClients = activeClients
    }
}

public struct DaemonStatus: Codable, Equatable, Sendable {
    public var version: String
    /// nil when an older daemon, from before protocol versions, wrote this status.
    public var protocolVersion: Int?
    /// The socket methods the daemon answers, sorted; nil from an older daemon.
    public var capabilities: [String]?
    public var pid: Int32
    public var socketPath: String
    public var policy: GovernancePolicy
    public var killSwitchTripped: Bool
    public var permissions: PermissionStatus
    public var pairedApp: AppDescriptor?
    public var frontmostApp: AppDescriptor?
    public var telemetry: TelemetrySummary
    public var browserProfiles: [BrowserProfileStatus]
    /// The Mac's screen is locked: real input and foreground bursts fail with `SCREEN_LOCKED`.
    public var screenLocked: Bool

    public init(
        version: String = UseMacDefaults.version,
        protocolVersion: Int? = UseMacDefaults.protocolVersion,
        capabilities: [String]? = UseMacDefaults.protocolCapabilities,
        pid: Int32,
        socketPath: String,
        policy: GovernancePolicy,
        killSwitchTripped: Bool,
        permissions: PermissionStatus,
        pairedApp: AppDescriptor? = nil,
        frontmostApp: AppDescriptor? = nil,
        telemetry: TelemetrySummary,
        browserProfiles: [BrowserProfileStatus] = [],
        screenLocked: Bool = false
    ) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.pid = pid
        self.socketPath = socketPath
        self.policy = policy
        self.killSwitchTripped = killSwitchTripped
        self.permissions = permissions
        self.pairedApp = pairedApp
        self.frontmostApp = frontmostApp
        self.telemetry = telemetry
        self.browserProfiles = browserProfiles
        self.screenLocked = screenLocked
    }

    /// Status from an older daemon has no `protocolVersion`, `capabilities` or `screenLocked`: the first two
    /// decode as nil and the last as not locked.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decode(String.self, forKey: .version)
        self.protocolVersion = try c.decodeIfPresent(Int.self, forKey: .protocolVersion)
        self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities)
        self.pid = try c.decode(Int32.self, forKey: .pid)
        self.socketPath = try c.decode(String.self, forKey: .socketPath)
        self.policy = try c.decode(GovernancePolicy.self, forKey: .policy)
        self.killSwitchTripped = try c.decode(Bool.self, forKey: .killSwitchTripped)
        self.permissions = try c.decode(PermissionStatus.self, forKey: .permissions)
        self.pairedApp = try c.decodeIfPresent(AppDescriptor.self, forKey: .pairedApp)
        self.frontmostApp = try c.decodeIfPresent(AppDescriptor.self, forKey: .frontmostApp)
        self.telemetry = try c.decode(TelemetrySummary.self, forKey: .telemetry)
        self.browserProfiles = try c.decode([BrowserProfileStatus].self, forKey: .browserProfiles)
        self.screenLocked = try c.decodeIfPresent(Bool.self, forKey: .screenLocked) ?? false
    }
}

extension DaemonStatus {
    /// "Protocol: 1 | 29 socket methods", for the CLI and MCP status text. The method names themselves are only
    /// in the structured result (`capabilities`), to keep what agents read short.
    public var protocolSummaryLine: String {
        let version = protocolVersion.map { "\($0)" } ?? "unknown (older daemon)"
        let methods = capabilities.map { " | \($0.count) socket methods" } ?? ""
        return "Protocol: \(version)\(methods)"
    }

    /// One line when the daemon's protocol version differs from the client's, saying which side is older;
    /// nil when they match. A status without `protocolVersion` comes from a daemon older than protocol 1.
    public func protocolMismatchNote(clientProtocolVersion: Int = UseMacDefaults.protocolVersion) -> String? {
        let daemonVersion = protocolVersion ?? 0
        guard daemonVersion != clientProtocolVersion else { return nil }
        if daemonVersion < clientProtocolVersion {
            let reported = protocolVersion.map { "speaks protocol \($0)" } ?? "reports no protocol version"
            return "Protocol mismatch: the daemon is older (it \(reported), this CLI speaks protocol \(clientProtocolVersion)). Update or restart UseMac."
        }
        return "Protocol mismatch: this CLI is older (it speaks protocol \(clientProtocolVersion), the daemon speaks protocol \(daemonVersion)). Use the usemac CLI that ships with UseMac.app."
    }
}
