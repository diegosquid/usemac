import Foundation
import Darwin

public enum UseMacDefaults {
    public static let version = "1.5.0"
    public static let buildNumber = "81"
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
    /// The Chrome bridge's port. Below 30000 on purpose: macOS hands out 49152–65535 to any app asking for a free
    /// port, Docker and OrbStack publish container ports from Linux's 32768–60999, Kubernetes NodePorts use
    /// 30000–32767, and 23222 is unassigned at IANA (checked 2026-12-03). See docs/BRIDGE-PROTOCOL.md.
    public static let defaultExtensionPort: UInt16 = 23222
    /// The port extensions before 1.4.0 dial. The bridge listens on it too until those extensions are gone.
    public static let legacyExtensionPort: UInt16 = 49222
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

/// Whether the Chrome bridge's WebSocket listener (127.0.0.1:23222) is up, and why not when it isn't.
/// Extensions dial that address first and then the legacy 49222; older extensions dial only 49222, which the
/// bridge also listens on (`legacyPorts`).
public struct ChromeBridgeListenerStatus: Codable, Equatable, Sendable {
    /// `PORT_IN_USE`: another process holds the port. `LISTEN_FAILED`: the listener failed for another reason.
    public static let portInUseCode = "PORT_IN_USE"
    public static let listenFailedCode = "LISTEN_FAILED"

    public var host: String
    /// The port the bridge binds (the extension's fixed port; 0 means any free port, in tests).
    public var port: UInt16
    /// The listener accepts connections.
    public var listening: Bool
    /// `PORT_IN_USE` or `LISTEN_FAILED` while the bridge cannot listen; nil otherwise.
    public var errorCode: String?
    /// The system's error text, e.g. "Address already in use".
    public var errorDetail: String?
    /// The process holding the port, e.g. "cloudflared (pid 4242)", when it could be found.
    public var portHolder: String?
    /// Failed bind attempts in a row; the bridge retries every `retryIntervalSeconds` until one succeeds.
    public var failedAttempts: Int
    public var retryIntervalSeconds: Double?
    /// The legacy listener(s) for older extensions (49222). Empty in their own entries and from older daemons.
    public var legacyPorts: [ChromeBridgeListenerStatus]

    public init(
        host: String = "127.0.0.1",
        port: UInt16,
        listening: Bool,
        errorCode: String? = nil,
        errorDetail: String? = nil,
        portHolder: String? = nil,
        failedAttempts: Int = 0,
        retryIntervalSeconds: Double? = nil,
        legacyPorts: [ChromeBridgeListenerStatus] = []
    ) {
        self.host = host
        self.port = port
        self.listening = listening
        self.errorCode = errorCode
        self.errorDetail = errorDetail
        self.portHolder = portHolder
        self.failedAttempts = failedAttempts
        self.retryIntervalSeconds = retryIntervalSeconds
        self.legacyPorts = legacyPorts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1"
        self.port = try c.decode(UInt16.self, forKey: .port)
        self.listening = try c.decode(Bool.self, forKey: .listening)
        self.errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        self.errorDetail = try c.decodeIfPresent(String.self, forKey: .errorDetail)
        self.portHolder = try c.decodeIfPresent(String.self, forKey: .portHolder)
        self.failedAttempts = try c.decodeIfPresent(Int.self, forKey: .failedAttempts) ?? 0
        self.retryIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .retryIntervalSeconds)
        self.legacyPorts = try c.decodeIfPresent([ChromeBridgeListenerStatus].self, forKey: .legacyPorts) ?? []
    }

    public var isFailing: Bool { errorCode != nil }

    /// A legacy listener that cannot bind only cuts off older extensions, so it is a note, not an error:
    /// one sentence per failing legacy port, empty when they all listen.
    public var legacyProblemSummaries: [String] {
        legacyPorts.compactMap(\.legacyProblemSummary)
    }

    /// This entry, read as a legacy port: one sentence when it cannot listen, nil when it can.
    public var legacyProblemSummary: String? {
        guard let errorCode else { return nil }
        let address = "\(host):\(port)"
        let retry = retryIntervalSeconds.map { " UseMac retries every \(Self.formatSeconds($0))." } ?? ""
        let cause: String
        if errorCode == Self.portInUseCode {
            cause = "\(address) is in use \(portHolder.map { "by \($0)" } ?? "by another process")"
        } else {
            cause = "UseMac cannot listen on \(address)\(errorDetail.map { " (\($0))" } ?? "")"
        }
        return "Older Chrome extensions, which only dial port \(port), cannot connect: \(cause). "
            + "Updating the extension fixes it.\(retry)"
    }

    /// One English sentence for the CLI, MCP status and the `EXTENSION_NOT_CONNECTED` error; nil when nothing is wrong.
    public var problemSummary: String? {
        guard let errorCode else { return nil }
        let address = "\(host):\(port)"
        let retry = retryIntervalSeconds.map { " UseMac retries every \(Self.formatSeconds($0))." } ?? ""
        if errorCode == Self.portInUseCode {
            let holder = portHolder.map { "by \($0)" } ?? "by another process"
            return "The Chrome bridge cannot listen: \(address) is in use \(holder), so the extension cannot connect. "
                + "Quit that process to free the port.\(retry)"
        }
        let detail = errorDetail.map { " (\($0))" } ?? ""
        return "The Chrome bridge cannot listen on \(address)\(detail), so the extension cannot connect.\(retry)"
    }

    static func formatSeconds(_ seconds: Double) -> String {
        String(format: "%g s", seconds)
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
    /// The Chrome bridge listener; nil from an older daemon.
    public var chromeBridge: ChromeBridgeListenerStatus?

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
        screenLocked: Bool = false,
        chromeBridge: ChromeBridgeListenerStatus? = nil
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
        self.chromeBridge = chromeBridge
    }

    /// Status from an older daemon has no `protocolVersion`, `capabilities`, `screenLocked` or `chromeBridge`:
    /// `screenLocked` decodes as not locked and the others as nil.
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
        self.chromeBridge = try c.decodeIfPresent(ChromeBridgeListenerStatus.self, forKey: .chromeBridge)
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
