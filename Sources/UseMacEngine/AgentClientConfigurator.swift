import Darwin
import Foundation

// Formats of the clients added after the first five, checked against their official documentation on 2026-11-28:
// - GitHub Copilot (VS Code and Copilot CLI): ~/.copilot/mcp-config.json, top-level "mcpServers", stdio entries
//   with "type", "command", "args" and "tools"; personal skills in ~/.copilot/skills. VS Code calls the profile
//   mcp.json the deprecated Local harness format, so UseMac uses the native Copilot file.
//   https://code.visualstudio.com/docs/agents/reference/mcp-configuration (DateApproved 11/25/2026)
//   https://code.visualstudio.com/docs/agents/reference/agent-skills-reference (DateApproved 11/26/2026)
// - Gemini CLI: ~/.gemini/settings.json, top-level "mcpServers" with "command" and "args"; user skills in
//   ~/.gemini/skills or the ~/.agents/skills alias.
//   https://github.com/google-gemini/gemini-cli/blob/main/docs/tools/mcp-server.md
//   https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/skills.md
// - Zed: ~/.config/zed/settings.json (JSON with comments, usually), top-level "context_servers" with "command",
//   "args" and "env"; global skills only in ~/.agents/skills.
//   https://zed.dev/docs/ai/mcp, https://zed.dev/docs/ai/skills, https://zed.dev/docs/configuring-zed
// - LM Studio: ~/.lmstudio/mcp.json in Cursor's notation ("mcpServers" with "command" and "args"); no skills.
//   https://lmstudio.ai/docs/app/mcp
public enum AgentClientID: String, CaseIterable, Identifiable, Sendable {
    case claudeCode = "Claude Code"
    case claudeDesktop = "Claude Desktop"
    case cursor = "Cursor"
    case codex = "Codex"
    case antigravity = "Antigravity"
    case gitHubCopilot = "GitHub Copilot"
    case geminiCLI = "Gemini CLI"
    case zed = "Zed"
    case lmStudio = "LM Studio"

    public var id: Self { self }

    private static let claudeSupport = "Library/Application Support/Claude"
    static let universalSkillRelativePath = ".agents/skills/usemac"

    public var configRelativePath: String {
        switch self {
        case .claudeCode: ".claude.json"
        case .claudeDesktop: "\(Self.claudeSupport)/claude_desktop_config.json"
        case .cursor: ".cursor/mcp.json"
        case .codex: ".codex/config.toml"
        case .antigravity: ".gemini/antigravity/mcp_config.json"
        case .gitHubCopilot: ".copilot/mcp-config.json"
        case .geminiCLI: ".gemini/settings.json"
        case .zed: ".config/zed/settings.json"
        case .lmStudio: ".lmstudio/mcp.json"
        }
    }

    /// The top-level JSON object that holds MCP servers, or nil for Codex, whose config is TOML.
    var jsonServersKey: String? {
        switch self {
        case .codex: nil
        case .zed: "context_servers"
        default: "mcpServers"
        }
    }

    /// The UseMac server entry, in the field order UseMac writes it.
    func serverEntry(cliPath: String) -> [(key: String, value: AgentMCPEntryValue)] {
        switch self {
        case .gitHubCopilot:
            return [
                (key: "type", value: .string("stdio")),
                (key: "command", value: .string(cliPath)),
                (key: "args", value: .strings(["mcp"])),
                (key: "tools", value: .strings(["*"]))
            ]
        case .zed:
            return [
                (key: "command", value: .string(cliPath)),
                (key: "args", value: .strings(["mcp"])),
                (key: "env", value: .emptyObject)
            ]
        default:
            return [
                (key: "command", value: .string(cliPath)),
                (key: "args", value: .strings(["mcp"]))
            ]
        }
    }

    private var appNames: [String] {
        switch self {
        case .claudeCode: []
        case .claudeDesktop: ["Claude.app"]
        case .cursor: ["Cursor.app"]
        case .codex: ["Codex.app"]
        case .antigravity: ["Antigravity.app"]
        case .gitHubCopilot: ["Visual Studio Code.app", "Visual Studio Code - Insiders.app"]
        case .geminiCLI: []
        case .zed: ["Zed.app", "Zed Preview.app"]
        case .lmStudio: ["LM Studio.app"]
        }
    }

    /// A command-line client found in `Environment.binaryDirectories`.
    private var commandName: String? {
        switch self {
        case .gitHubCopilot: "copilot"
        case .geminiCLI: "gemini"
        default: nil
        }
    }

    fileprivate var skillRelativePath: String? {
        switch self {
        case .claudeCode: ".claude/skills/usemac"
        case .claudeDesktop: nil
        case .cursor: ".cursor/skills/usemac"
        case .codex: ".codex/skills/usemac"
        case .antigravity: ".gemini/antigravity/skills/usemac"
        case .gitHubCopilot: ".copilot/skills/usemac"
        case .geminiCLI: ".gemini/skills/usemac"
        case .zed: Self.universalSkillRelativePath
        case .lmStudio: nil
        }
    }

    fileprivate func isInstalled(in environment: AgentClientConfigurator.Environment) -> Bool {
        let files = FileManager.default
        let home = environment.homeDirectory

        if appNames.contains(where: { appName in
            [environment.applicationsDirectory, home.appendingPathComponent("Applications")].contains(where: {
                files.fileExists(atPath: $0.appendingPathComponent(appName).path)
            })
        }) {
            return true
        }

        if let commandName, environment.binaryDirectories.contains(where: {
            Self.isExecutableFile($0.appendingPathComponent(commandName))
        }) {
            return true
        }

        let markers: [String]
        switch self {
        case .claudeCode:
            if environment.claudeBinaryCandidates.contains(where: { Self.isExecutableFile($0) }) {
                return true
            }
            markers = [".claude", configRelativePath]
        case .claudeDesktop: markers = [Self.claudeSupport]
        case .cursor: markers = [".cursor"]
        case .codex: markers = [".codex"]
        case .antigravity: markers = [".gemini/antigravity"]
        case .gitHubCopilot: markers = [".copilot"]
        // Not ~/.gemini itself: Antigravity creates it, too.
        case .geminiCLI: markers = [configRelativePath]
        case .zed: markers = [".config/zed"]
        case .lmStudio: markers = [".lmstudio"]
        }

        return markers.contains { marker in
            // Count dangling links as markers, too, so Quick Setup can explain why it won't use them.
            var info = stat()
            return lstat(home.appendingPathComponent(marker).path, &info) == 0
        }
    }

    private static func isExecutableFile(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && FileManager.default.isExecutableFile(atPath: url.path)
    }
}

/// The JSON values a UseMac server entry uses.
enum AgentMCPEntryValue: Sendable {
    case string(String)
    case strings([String])
    case emptyObject
}

public struct AgentClientStatus: Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        case configured, needsUpdate, notConfigured, notInstalled
    }

    public let client: AgentClientID
    public let isInstalled: Bool
    public let state: State
    public let configPath: URL
    /// Client-specific SKILL.md (the universal copy is also checked for skill-capable clients).
    public let skillPath: URL?
    public let detail: String
    /// The entry to paste by hand when UseMac won't rewrite the config, for example JSON with comments.
    public let manualSetup: String?

    public var id: AgentClientID { client }
}

/// Quick Setup is a native UI action; none of these writes are exposed over RPC, MCP or the CLI.
public struct AgentClientConfigurator: Sendable {
    public struct Environment: Sendable {
        public let homeDirectory: URL
        public let applicationsDirectory: URL
        public let claudeBinaryCandidates: [URL]
        /// Where command-line clients such as Gemini CLI are looked for.
        public let binaryDirectories: [URL]

        public init(
            homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
            applicationsDirectory: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
            claudeBinaryCandidates: [URL]? = nil,
            binaryDirectories: [URL]? = nil
        ) {
            self.homeDirectory = homeDirectory
            self.applicationsDirectory = applicationsDirectory
            self.claudeBinaryCandidates = claudeBinaryCandidates ?? [
                URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
                URL(fileURLWithPath: "/usr/local/bin/claude"),
                homeDirectory.appendingPathComponent(".local/bin/claude")
            ]
            self.binaryDirectories = binaryDirectories ?? [
                URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
                URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
                homeDirectory.appendingPathComponent(".local/bin", isDirectory: true)
            ]
        }
    }

    private static let setupLock = NSLock()
    private let environment: Environment
    private let files: AgentSetupFiles

    public init(environment: Environment = .init()) {
        self.environment = environment
        self.files = AgentSetupFiles(root: environment.homeDirectory)
    }

    public func inspectAll(cliPath: String, socketPath: String, agentDocsDir: URL) -> [AgentClientStatus] {
        let setup = Setup(cliPath: cliPath, socketPath: socketPath, agentDocsDir: agentDocsDir)
        return Self.setupLock.withLock {
            AgentClientID.allCases.map { inspect($0, setup: setup) }
        }
    }

    @discardableResult
    public func configure(
        client: AgentClientID,
        cliPath: String,
        socketPath: String,
        agentDocsDir: URL,
        confirmedBy click: ApprovalInputCheck.PhysicalClick
    ) throws -> AgentClientStatus {
        let setup = Setup(cliPath: cliPath, socketPath: socketPath, agentDocsDir: agentDocsDir)
        return try Self.setupLock.withLock {
            try apply(client, setup: setup)
        }
    }

    public func configureAllDetected(
        cliPath: String,
        socketPath: String,
        agentDocsDir: URL,
        confirmedBy click: ApprovalInputCheck.PhysicalClick
    ) -> [(client: AgentClientID, result: Result<AgentClientStatus, Error>)] {
        let setup = Setup(cliPath: cliPath, socketPath: socketPath, agentDocsDir: agentDocsDir)
        return Self.setupLock.withLock {
            AgentClientID.allCases
                .filter { $0.isInstalled(in: environment) }
                .map { client in (client, Result { try apply(client, setup: setup) }) }
        }
    }

    /// Removes only UseMac's MCP server entry, after backing up the config. The skill files stay, because the
    /// universal skill folder is shared by several clients and the skill also works without MCP.
    @discardableResult
    public func disconnect(
        client: AgentClientID,
        confirmedBy click: ApprovalInputCheck.PhysicalClick
    ) throws -> AgentClientStatus {
        try Self.setupLock.withLock {
            let path = client.configRelativePath
            let original = try files.read(path)
            let config = try configUpdate(for: client, original: original, cliPath: nil, path: path)
            if let updated = config.updated, let original {
                let backupPath = path + ".usemac.bak"
                let backup = try files.read(backupPath)
                try files.replace(backupPath, original: backup, with: original)
                try files.replace(path, original: original, with: updated)
            }
            return client.isInstalled(in: environment)
                ? status(client, .notConfigured, detail: "The UseMac MCP server hasn’t been added.")
                : status(client, .notInstalled, detail: "This client wasn’t found on this Mac.")
        }
    }

    private struct Setup {
        let cliPath: String
        let socketPath: String
        let agentDocsDir: URL
    }

    private struct Change {
        let path: String
        let original: Data?
        let updated: Data
    }

    private struct Plan {
        var hasServer: Bool
        var changes: [Change] = []
    }

    private func inspect(_ client: AgentClientID, setup: Setup) -> AgentClientStatus {
        guard client.isInstalled(in: environment) else {
            return status(client, .notInstalled, detail: "This client wasn’t found on this Mac.")
        }
        do {
            let plan = try plan(for: client, setup: setup)
            if plan.changes.isEmpty {
                return configured(client)
            }
            return plan.hasServer
                ? status(client, .needsUpdate, detail: "UseMac’s MCP settings or skill need an update.")
                : status(client, .notConfigured, detail: "The UseMac MCP server hasn’t been added.")
        } catch let error as AgentSetupError where error.manualSetup != nil {
            return status(client, .needsUpdate, detail: error.message, manualSetup: error.manualSetup)
        } catch {
            return status(client, .needsUpdate, detail: error.localizedDescription)
        }
    }

    private func apply(_ client: AgentClientID, setup: Setup) throws -> AgentClientStatus {
        guard client.isInstalled(in: environment) else {
            throw AgentSetupError("\(client.rawValue) wasn’t found on this Mac.")
        }
        // Check every destination before changing anything. In particular, a bad skill must not leave a new MCP entry.
        let plan = try plan(for: client, setup: setup)
        for change in plan.changes {
            try files.replace(change.path, original: change.original, with: change.updated)
        }
        return configured(client)
    }

    private func configured(_ client: AgentClientID) -> AgentClientStatus {
        status(client, .configured, detail: client.skillRelativePath == nil
               ? "The UseMac MCP server is configured."
               : "The UseMac MCP server and skill are configured.")
    }

    private func status(
        _ client: AgentClientID, _ state: AgentClientStatus.State, detail: String, manualSetup: String? = nil
    ) -> AgentClientStatus {
        AgentClientStatus(
            client: client,
            isInstalled: state != .notInstalled,
            state: state,
            configPath: environment.homeDirectory.appendingPathComponent(client.configRelativePath),
            skillPath: client.skillRelativePath.map { environment.homeDirectory.appendingPathComponent("\($0)/SKILL.md") },
            detail: detail,
            manualSetup: manualSetup
        )
    }

    /// Adds or updates UseMac's entry, or removes it when `cliPath` is nil.
    private func configUpdate(
        for client: AgentClientID, original: Data?, cliPath: String?, path: String
    ) throws -> ConfigUpdate {
        guard let serversKey = client.jsonServersKey else {
            if let cliPath {
                return try CodexMCPConfiguration.update(original, cliPath: cliPath, path: path)
            }
            return try CodexMCPConfiguration.remove(original, path: path)
        }
        let target = JSONMCPConfiguration.Target(client: client, serversKey: serversKey, path: path)
        if let cliPath {
            return try JSONMCPConfiguration.update(original, entry: client.serverEntry(cliPath: cliPath), target: target)
        }
        return try JSONMCPConfiguration.remove(original, target: target)
    }

    private func plan(for client: AgentClientID, setup: Setup) throws -> Plan {
        let path = client.configRelativePath
        let original = try files.read(path)
        let config = try configUpdate(for: client, original: original, cliPath: setup.cliPath, path: path)

        var plan = Plan(hasServer: config.hasServer)
        if config.updated != nil, let original {
            let backupPath = path + ".usemac.bak"
            let backup = try files.read(backupPath)
            plan.changes.append(Change(path: backupPath, original: backup, updated: original))
        }

        if let skill = client.skillRelativePath {
            let universal = AgentClientID.universalSkillRelativePath
            try addSkills(at: skill == universal ? [universal] : [skill, universal], setup: setup, to: &plan)
        }
        if let updated = config.updated {
            plan.changes.append(Change(path: path, original: original, updated: updated))
        }
        return plan
    }

    private func addSkills(at destinations: [String], setup: Setup, to plan: inout Plan) throws {
        let bundle = AgentSetupFiles(root: setup.agentDocsDir)
        func stamp(_ path: String) throws -> Data {
            guard let data = try bundle.read("skills/usemac/\(path)"), let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                throw AgentSetupError("The bundled UseMac skill file \(path) is missing or is not valid UTF-8.")
            }
            return Data(text
                .replacingOccurrences(of: "{{USEMAC_BIN}}", with: setup.cliPath)
                .replacingOccurrences(of: "{{USEMAC_SOCKET}}", with: setup.socketPath)
                .utf8)
        }

        let skill = try stamp("SKILL.md")
        let reference = try stamp("references/REFERENCE.md")
        for destination in destinations {
            let skillPath = "\(destination)/SKILL.md"
            let existingSkill = try files.read(skillPath)
            if let existingSkill, !Self.isUseMacSkill(existingSkill) {
                throw AgentSetupError("Not replacing ~/\(skillPath): its frontmatter does not identify it as the UseMac skill.")
            }
            if existingSkill != skill {
                plan.changes.append(Change(path: skillPath, original: existingSkill, updated: skill))
            }
            let referencePath = "\(destination)/references/REFERENCE.md"
            let existingReference = try files.read(referencePath)
            if existingReference != reference {
                plan.changes.append(Change(path: referencePath, original: existingReference, updated: reference))
            }
        }
    }

    private static func isUseMacSkill(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return false }
        let nameLines = lines[1..<end].filter { $0.hasPrefix("name:") }
        return nameLines.count == 1 && nameLines[0].dropFirst("name:".count)
            .trimmingCharacters(in: .whitespaces) == "usemac"
    }
}

private struct ConfigUpdate {
    let hasServer: Bool
    let updated: Data?
}

private struct AgentSetupError: LocalizedError {
    let message: String
    /// Text the user can paste themselves when UseMac leaves the file untouched.
    let manualSetup: String?

    init(_ message: String, manualSetup: String? = nil) {
        self.message = message
        self.manualSetup = manualSetup
    }

    var errorDescription: String? {
        guard let manualSetup else { return message }
        return message + "\n\n" + manualSetup
    }
}

/// Edits just UseMac's entry in a strict JSON config. Everything else, including the order of keys, whitespace and
/// the user's other servers, stays byte-for-byte intact. A file with comments or trailing commas (common in Zed and
/// VS Code settings) is never rewritten: the error carries the entry to paste by hand.
private enum JSONMCPConfiguration {
    typealias Entry = [(key: String, value: AgentMCPEntryValue)]

    struct Target {
        let client: AgentClientID
        let serversKey: String
        let path: String
    }

    private static let serverName = "usemac"

    private struct Parsed {
        let bytes: [UInt8]
        let root: StrictJSONScanner.Object
        let document: [String: Any]
        let newline: String
        let unit: String
    }

    static func update(_ original: Data?, entry: Entry, target: Target) throws -> ConfigUpdate {
        try verified(splicedUpdate(original, entry: entry, target: target), original: original, entry: entry, target: target)
    }

    static func remove(_ original: Data?, target: Target) throws -> ConfigUpdate {
        try verified(splicedRemoval(original, target: target), original: original, entry: nil, target: target)
    }

    /// Proves an edit before anything is written: the result must be strict JSON that lists the servers object and
    /// UseMac's entry once, and whose parsed value differs from the original's only in that entry (`entry` set, or
    /// removed when nil). Otherwise nothing is written and the user gets the same steps as for a file with comments.
    private static func verified(
        _ result: ConfigUpdate, original: Data?, entry: Entry?, target: Target
    ) throws -> ConfigUpdate {
        guard let updated = result.updated else { return result }
        let failure = manualSetupError(target, entry: entry, reason: "couldn’t be edited safely")
        let bytes = [UInt8](updated)
        guard let object = try? JSONSerialization.jsonObject(with: updated),
              let document = object as? [String: Any],
              let root = try? StrictJSONScanner.rootObject(bytes),
              root.members.filter({ $0.key == target.serversKey }).count == 1,
              let serversValue = root.members.first(where: { $0.key == target.serversKey })?.value,
              let servers = try? StrictJSONScanner.object(in: bytes, at: serversValue.lowerBound),
              servers.members.filter({ $0.key == serverName }).count == (entry == nil ? 0 : 1) else {
            throw failure
        }

        // A fresh file has no original to compare with.
        guard let original, !original.isEmpty else { return result }
        guard var expected = (try? JSONSerialization.jsonObject(with: original)) as? [String: Any] else {
            throw failure
        }
        var expectedServers = expected[target.serversKey] as? [String: Any] ?? [:]
        if let entry {
            expectedServers[serverName] = dictionary(for: entry)
        } else {
            expectedServers[serverName] = nil
        }
        expected[target.serversKey] = expectedServers
        guard let actual = canonical(document), let wanted = canonical(expected), actual == wanted else {
            throw failure
        }
        return result
    }

    /// The parsed value in a canonical form (sorted keys), so two values compare independently of their text.
    private static func canonical(_ value: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private static func dictionary(for entry: Entry) -> [String: Any] {
        var object: [String: Any] = [:]
        for field in entry {
            switch field.value {
            case .string(let text): object[field.key] = text
            case .strings(let items): object[field.key] = items
            case .emptyObject: object[field.key] = [String: Any]()
            }
        }
        return object
    }

    private static func splicedUpdate(_ original: Data?, entry: Entry, target: Target) throws -> ConfigUpdate {
        guard let original, !original.isEmpty else {
            let object = serversObject(entry, indent: "  ", unit: "  ", newline: "\n")
            let text = "{\n  \(quoted(target.serversKey)): \(object)\n}\n"
            return ConfigUpdate(hasServer: false, updated: Data(text.utf8))
        }
        let parsed = try parse(original, target: target, entry: entry)
        let bytes = parsed.bytes
        let newline = parsed.newline
        let unit = parsed.unit
        let rootMembers = parsed.root.members

        guard let servers = try serversMember(parsed, target: target, entry: entry) else {
            if let last = rootMembers.last {
                let indent = lineIndent(bytes, before: rootMembers[0].keyStart)
                let appended = serversObject(entry, indent: indent, unit: unit, newline: newline)
                let text = "\(separator(indent, newline: newline))\(quoted(target.serversKey)): \(appended)"
                return ConfigUpdate(hasServer: false, updated: splice(bytes, last.value.upperBound..<last.value.upperBound, text))
            }
            let inserted = serversObject(entry, indent: unit, unit: unit, newline: newline)
            let text = "\(newline)\(unit)\(quoted(target.serversKey)): \(inserted)\(newline)"
            return ConfigUpdate(hasServer: false, updated: splice(bytes, (parsed.root.open + 1)..<parsed.root.close, text))
        }

        guard bytes[servers.value.lowerBound] == UInt8(ascii: "{"),
              let object = try? StrictJSONScanner.object(in: bytes, at: servers.value.lowerBound) else {
            throw AgentSetupError(
                "~/\(target.path) has an invalid \(target.serversKey) setting: it must be a JSON object. Nothing was overwritten."
            )
        }
        let members = object.members
        let entries = members.filter { $0.key == serverName }
        guard entries.count <= 1 else {
            throw manualSetupError(target, entry: entry, reason: "lists \(quoted(serverName)) more than once")
        }

        if let current = entries.first {
            let existing = (parsed.document[target.serversKey] as? [String: Any])?[serverName]
            if matches(existing, entry) {
                return ConfigUpdate(hasServer: true, updated: nil)
            }
            let text = render(entry, indent: lineIndent(bytes, before: current.keyStart), unit: unit, newline: newline)
            return ConfigUpdate(hasServer: true, updated: splice(bytes, current.value, text))
        }

        if let last = members.last {
            let indent = lineIndent(bytes, before: members[0].keyStart)
            let rendered = render(entry, indent: indent, unit: unit, newline: newline)
            let text = "\(separator(indent, newline: newline))\(quoted(serverName)): \(rendered)"
            return ConfigUpdate(hasServer: false, updated: splice(bytes, last.value.upperBound..<last.value.upperBound, text))
        }

        let text: String
        if let serversIndent = lineIndent(bytes, before: servers.keyStart) {
            let inner = serversIndent + unit
            let rendered = render(entry, indent: inner, unit: unit, newline: newline)
            text = "\(newline)\(inner)\(quoted(serverName)): \(rendered)\(newline)\(serversIndent)"
        } else {
            text = "\(quoted(serverName)): \(render(entry, indent: nil, unit: unit, newline: newline))"
        }
        return ConfigUpdate(hasServer: false, updated: splice(bytes, (object.open + 1)..<object.close, text))
    }

    private static func splicedRemoval(_ original: Data?, target: Target) throws -> ConfigUpdate {
        guard let original, !original.isEmpty else { return ConfigUpdate(hasServer: false, updated: nil) }
        let parsed = try parse(original, target: target, entry: nil)
        let bytes = parsed.bytes
        guard let servers = try serversMember(parsed, target: target, entry: nil),
              bytes[servers.value.lowerBound] == UInt8(ascii: "{"),
              let object = try? StrictJSONScanner.object(in: bytes, at: servers.value.lowerBound),
              let index = object.members.firstIndex(where: { $0.key == serverName }) else {
            return ConfigUpdate(hasServer: false, updated: nil)
        }
        let members = object.members
        guard members.filter({ $0.key == serverName }).count == 1 else {
            throw manualSetupError(target, entry: nil, reason: "lists \(quoted(serverName)) more than once")
        }

        let range: Range<Int>
        if members.count == 1 {
            range = (object.open + 1)..<object.close
        } else if index == 0 {
            range = members[0].keyStart..<members[1].keyStart
        } else {
            range = members[index - 1].value.upperBound..<members[index].value.upperBound
        }
        return ConfigUpdate(hasServer: true, updated: splice(bytes, range, ""))
    }

    private static func parse(_ original: Data, target: Target, entry: Entry?) throws -> Parsed {
        let bytes = [UInt8](original)
        guard String(data: original, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: original) else {
            throw manualSetupError(target, entry: entry, reason: nil)
        }
        guard let document = object as? [String: Any] else {
            throw AgentSetupError("~/\(target.path) is not a JSON object. Nothing was overwritten.")
        }
        guard let root = try? StrictJSONScanner.rootObject(bytes) else {
            throw manualSetupError(target, entry: entry, reason: nil)
        }
        let newline = original.range(of: Data("\r\n".utf8)) == nil ? "\n" : "\r\n"
        var unit = "  "
        if let first = root.members.first, let indent = lineIndent(bytes, before: first.keyStart), !indent.isEmpty {
            unit = indent
        }
        return Parsed(bytes: bytes, root: root, document: document, newline: newline, unit: unit)
    }

    private static func serversMember(
        _ parsed: Parsed, target: Target, entry: Entry?
    ) throws -> StrictJSONScanner.Member? {
        let found = parsed.root.members.filter { $0.key == target.serversKey }
        guard found.count <= 1 else {
            throw manualSetupError(target, entry: entry, reason: "lists \(quoted(target.serversKey)) more than once")
        }
        return found.first
    }

    /// `entry` is nil when removing the server.
    private static func manualSetupError(_ target: Target, entry: Entry?, reason: String?) -> AgentSetupError {
        let name = target.client.rawValue
        let problem = reason.map { "~/\(target.path) \($0)" }
            ?? "~/\(target.path) isn’t strict JSON (it may have comments or trailing commas, or be invalid JSON)"
        guard let entry else {
            return AgentSetupError(
                "\(problem), so UseMac left it untouched. To disconnect \(name), remove the \(quoted(serverName)) entry "
                    + "from its \(quoted(target.serversKey)) object by hand, then restart \(name)."
            )
        }
        return AgentSetupError(
            "\(problem), so UseMac left it untouched. To connect \(name), paste this entry into the "
                + "\(quoted(target.serversKey)) object (add that object at the top level if it’s missing), "
                + "then restart \(name).",
            manualSetup: "\(quoted(serverName)): \(render(entry, indent: "", unit: "  ", newline: "\n"))"
        )
    }

    private static func matches(_ existing: Any?, _ entry: Entry) -> Bool {
        guard let existing = existing as? [String: Any],
              let current = canonical(existing), let wanted = canonical(dictionary(for: entry)) else {
            return false
        }
        return current == wanted
    }

    private static func serversObject(_ entry: Entry, indent: String?, unit: String, newline: String) -> String {
        guard let indent else {
            return "{\(quoted(serverName)): \(render(entry, indent: nil, unit: unit, newline: newline))}"
        }
        let inner = indent + unit
        let rendered = render(entry, indent: inner, unit: unit, newline: newline)
        return "{\(newline)\(inner)\(quoted(serverName)): \(rendered)\(newline)\(indent)}"
    }

    /// `indent` is the indentation of the line that holds the entry's key, or nil to write it on one line.
    private static func render(_ entry: Entry, indent: String?, unit: String, newline: String) -> String {
        let fields = entry.map { "\(quoted($0.key)): \(renderValue($0.value))" }
        guard let indent else { return "{\(fields.joined(separator: ", "))}" }
        let inner = indent + unit
        let body = fields.map { inner + $0 }.joined(separator: "," + newline)
        return "{\(newline)\(body)\(newline)\(indent)}"
    }

    private static func renderValue(_ value: AgentMCPEntryValue) -> String {
        switch value {
        case .string(let text): return quoted(text)
        case .strings(let items): return "[\(items.map { quoted($0) }.joined(separator: ", "))]"
        case .emptyObject: return "{}"
        }
    }

    private static func separator(_ indent: String?, newline: String) -> String {
        guard let indent else { return ", " }
        return "," + newline + indent
    }

    /// The spaces and tabs before `position` when nothing else precedes it on its line, or nil otherwise.
    private static func lineIndent(_ bytes: [UInt8], before position: Int) -> String? {
        var start = position
        while start > 0, bytes[start - 1] == 0x20 || bytes[start - 1] == 0x09 { start -= 1 }
        guard start > 0, bytes[start - 1] == 0x0A || bytes[start - 1] == 0x0D else { return nil }
        return String(decoding: bytes[start..<position], as: UTF8.self)
    }

    private static func splice(_ bytes: [UInt8], _ range: Range<Int>, _ text: String) -> Data {
        var output = bytes
        output.replaceSubrange(range, with: Array(text.utf8))
        return Data(output)
    }

    private static func quoted(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\u{0}"..."\u{1f}": output += String(format: "\\u%04X", scalar.value)
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }
}

/// A strict JSON (RFC 8259) scanner that records where an object's members are, so an edit can touch only them.
/// It rejects comments, trailing commas and anything else that is not plain JSON.
private struct StrictJSONScanner {
    struct Member {
        let key: String
        let keyStart: Int
        let value: Range<Int>
    }

    struct Object {
        let open: Int
        let close: Int
        let members: [Member]
    }

    private struct Invalid: Error {}

    private static let maximumDepth = 512
    private static let numberBytes = Set(Array("0123456789+-.eE".utf8))

    private let bytes: [UInt8]
    private var index = 0

    private init(_ bytes: [UInt8], at index: Int) {
        self.bytes = bytes
        self.index = index
    }

    static func rootObject(_ bytes: [UInt8]) throws -> Object {
        var scanner = StrictJSONScanner(bytes, at: bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0)
        scanner.skipWhitespace()
        let root = try scanner.object(depth: 0)
        scanner.skipWhitespace()
        guard scanner.index == bytes.count else { throw Invalid() }
        return root
    }

    static func object(in bytes: [UInt8], at start: Int) throws -> Object {
        var scanner = StrictJSONScanner(bytes, at: start)
        return try scanner.object(depth: 0)
    }

    private var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        index += 1
        return true
    }

    private mutating func skipWhitespace() {
        while let byte = peek, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
    }

    /// Only the outermost object records its members; nested ones are just checked and skipped.
    private mutating func object(depth: Int, recordMembers: Bool = true) throws -> Object {
        let open = index
        guard depth < Self.maximumDepth, take(UInt8(ascii: "{")) else { throw Invalid() }
        var members: [Member] = []
        skipWhitespace()
        if !take(UInt8(ascii: "}")) {
            repeat {
                skipWhitespace()
                let key = try string()
                skipWhitespace()
                guard take(UInt8(ascii: ":")) else { throw Invalid() }
                skipWhitespace()
                let value = try self.value(depth: depth + 1)
                if recordMembers {
                    let name = try Self.decode(bytes[key])
                    members.append(Member(key: name, keyStart: key.lowerBound, value: value))
                }
                skipWhitespace()
            } while take(UInt8(ascii: ","))
            guard take(UInt8(ascii: "}")) else { throw Invalid() }
        }
        return Object(open: open, close: index - 1, members: members)
    }

    private mutating func value(depth: Int) throws -> Range<Int> {
        guard depth < Self.maximumDepth, let byte = peek else { throw Invalid() }
        let start = index
        switch byte {
        case UInt8(ascii: "{"):
            _ = try object(depth: depth, recordMembers: false)
        case UInt8(ascii: "["):
            index += 1
            skipWhitespace()
            if !take(UInt8(ascii: "]")) {
                repeat {
                    skipWhitespace()
                    _ = try value(depth: depth + 1)
                    skipWhitespace()
                } while take(UInt8(ascii: ","))
                guard take(UInt8(ascii: "]")) else { throw Invalid() }
            }
        case UInt8(ascii: "\""):
            _ = try string()
        case UInt8(ascii: "t"):
            try literal("true")
        case UInt8(ascii: "f"):
            try literal("false")
        case UInt8(ascii: "n"):
            try literal("null")
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            // JSONSerialization has already checked the number's syntax.
            while let next = peek, Self.numberBytes.contains(next) { index += 1 }
        default:
            throw Invalid()
        }
        return start..<index
    }

    private mutating func string() throws -> Range<Int> {
        let start = index
        guard take(UInt8(ascii: "\"")) else { throw Invalid() }
        while let byte = peek {
            index += 1
            if byte == UInt8(ascii: "\"") { return start..<index }
            if byte == UInt8(ascii: "\\") {
                guard peek != nil else { throw Invalid() }
                index += 1
            } else if byte < 0x20 {
                throw Invalid()
            }
        }
        throw Invalid()
    }

    private mutating func literal(_ word: String) throws {
        let expected = Array(word.utf8)
        guard index + expected.count <= bytes.count,
              Array(bytes[index..<(index + expected.count)]) == expected else { throw Invalid() }
        index += expected.count
    }

    private static func decode(_ token: ArraySlice<UInt8>) throws -> String {
        // The token includes its quotes. Without escapes, its bytes are the key.
        if !token.contains(UInt8(ascii: "\\")) {
            return String(decoding: token.dropFirst().dropLast(), as: UTF8.self)
        }
        var wrapped: [UInt8] = [UInt8(ascii: "[")]
        wrapped.append(contentsOf: token)
        wrapped.append(UInt8(ascii: "]"))
        guard let array = (try? JSONSerialization.jsonObject(with: Data(wrapped))) as? [String], array.count == 1 else {
            throw Invalid()
        }
        return array[0]
    }
}

/// Use directory-relative operations so a swapped directory or symlink cannot redirect an approved write.
/// The final rename gives the same atomic replacement as Data.write(.atomic), without resolving the path again.
private struct AgentSetupFiles {
    let root: URL

    func read(_ path: String) throws -> Data? {
        try withParent(of: path, create: false) { directory, name in
            try read(name, in: directory, path: path)
        } ?? nil
    }

    func replace(_ path: String, original: Data?, with data: Data) throws {
        try withParent(of: path, create: true) { directory, name in
            guard try read(name, in: directory, path: path) == original else {
                throw AgentSetupError("~/\(path) changed during setup. Try again to keep the latest changes.")
            }

            // Keep the permissions of a file being replaced; new files, backups included, are private to the user.
            var mode: mode_t = 0o600
            var existing = stat()
            if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                mode = existing.st_mode & 0o777
            }

            let temp = ".usemac-\(UUID().uuidString).tmp"
            let output = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw ioError(path, errno) }
            defer {
                close(output)
                unlinkat(directory, temp, 0)
            }
            guard fchmod(output, mode) == 0 else { throw ioError(path, errno) }
            let handle = FileHandle(fileDescriptor: output, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            try handle.synchronize()

            // Don't replace a changed config, including a swapped symlink, while staging the write.
            guard try read(name, in: directory, path: path) == original else {
                throw AgentSetupError("~/\(path) changed during setup. Try again to keep the latest changes.")
            }
            guard renameat(directory, temp, directory, name) == 0 else { throw ioError(path, errno) }
        }
    }

    private func withParent<T>(
        of path: String, create: Bool, _ operation: (Int32, String) throws -> T
    ) throws -> T? {
        let components = path.split(separator: "/").map(String.init)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = open(root.path, flags)
        if current < 0 {
            let reason = errno
            if reason == ENOENT && !create { return nil }
            throw ioError(root.path, reason)
        }
        defer { close(current) }

        var traversed: [String] = []
        for component in components.dropLast() {
            traversed.append(component)
            let relativePath = traversed.joined(separator: "/")
            switch try fileType(component, in: current, path: relativePath) {
            case nil:
                guard create else { return nil }
                if mkdirat(current, component, 0o700) != 0 && errno != EEXIST {
                    throw ioError(relativePath, errno)
                }
            case S_IFDIR: break
            default: throw AgentSetupError("~/\(relativePath) is not a directory.")
            }
            let next = openat(current, component, flags)
            guard next >= 0 else { throw ioError(relativePath, errno) }
            close(current)
            current = next
        }

        return try operation(current, components[components.count - 1])
    }

    private func read(_ name: String, in directory: Int32, path: String) throws -> Data? {
        switch try fileType(name, in: directory, path: path) {
        case nil: return nil
        case S_IFREG: break
        default: throw AgentSetupError("~/\(path) is not a regular file.")
        }

        // Non-blocking also protects against a FIFO swapped in after the lstat-equivalent check.
        let input = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw ioError(path, errno) }
        defer { close(input) }

        var info = stat()
        guard fstat(input, &info) == 0 else { throw ioError(path, errno) }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw AgentSetupError("~/\(path) is not a regular file.")
        }
        return try FileHandle(fileDescriptor: input, closeOnDealloc: false).readToEnd() ?? Data()
    }

    private func fileType(_ name: String, in directory: Int32, path: String) throws -> mode_t? {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            let reason = errno
            if reason == ENOENT { return nil }
            throw ioError(path, reason)
        }
        let type = info.st_mode & S_IFMT
        guard type != S_IFLNK else { throw AgentSetupError("Not using ~/\(path): it is a symbolic link.") }
        return type
    }

    private func ioError(_ path: String, _ code: Int32) -> AgentSetupError {
        let displayPath = path.hasPrefix("/") ? path : "~/" + path
        let reason = NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
        return AgentSetupError("Couldn’t access \(displayPath): \(reason)")
    }
}

/// Edits just Codex’s UseMac table. The lexer keeps source ranges so everything outside the table stays byte-for-byte
/// intact, including headers inside multi-line strings. Only the table being replaced needs its values parsed.
private enum CodexMCPConfiguration {
    private static let section = ["mcp_servers", "usemac"]
    private static let lexer = try! NSRegularExpression(pattern: #"""
        (?x)
        """(?:(?!""")[^\\]|\\[\s\S])*"{3,5}
        | '''(?:(?!''')[\s\S])*'{3,5}
        | "(?!"")(?:[^"\\\r\n]|\\[^\r\n])*"
        | '(?!'')[^'\r\n]*'
        | """ | '''
        | \x23[^\r\n]* | \r?\n | [\t\x20]+ | [\[\]{},.=]
        | [^\s\[\]{},.="'\x23]+ | (?s:.)
        """#)
    private static let bareKey = try! NSRegularExpression(pattern: #"\A[A-Za-z0-9_-]+\z"#)
    private static let scalar = try! NSRegularExpression(pattern: #"""
        (?x) \A (?:
            true | false | [+-]?(?:inf|nan)
            | 0(?:x[0-9a-fA-F](?:_?[0-9a-fA-F])*|o[0-7](?:_?[0-7])*|b[01](?:_?[01])*)
            | [+-]?(?:0|[1-9](?:_?[0-9])*)(?:\.[0-9](?:_?[0-9])*)?(?:[eE][+-]?[0-9](?:_?[0-9])*)?
            | [0-9]{4}-[0-9]{2}-[0-9]{2}(?:[Tt ][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{2}:[0-9]{2})?)?
            | [0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?
        ) \z
        """#)

    private struct Token {
        let text: String
        let range: NSRange

        var isLineBreak: Bool { text == "\n" || text == "\r\n" }
        var isComment: Bool { text.hasPrefix("#") }
        var isString: Bool { text.hasPrefix("\"") || text.hasPrefix("'") }
        var isMultiline: Bool { text.hasPrefix("\"\"\"") || text.hasPrefix("'''") }
    }

    private struct Line {
        let start: Int
        let end: Int
        let tokens: [Token]
        let lineEnding: String?
    }

    private struct InvalidSyntax: Error {}

    static func update(_ original: Data?, cliPath: String, path: String) throws -> ConfigUpdate {
        guard let text = String(data: original ?? Data(), encoding: .utf8) else {
            throw invalidConfig(path)
        }
        do {
            return try update(text, cliPath: cliPath)
        } catch is InvalidSyntax {
            throw invalidConfig(path)
        }
    }

    private static func invalidConfig(_ path: String) -> AgentSetupError {
        AgentSetupError("~/\(path) contains invalid or conflicting TOML for the UseMac MCP server. Nothing was overwritten.")
    }

    static func remove(_ original: Data?, path: String) throws -> ConfigUpdate {
        guard let original else { return ConfigUpdate(hasServer: false, updated: nil) }
        guard let text = String(data: original, encoding: .utf8) else { throw invalidConfig(path) }
        let source = text as NSString
        let tables: Tables
        do {
            tables = try scanTables(source)
        } catch is InvalidSyntax {
            throw invalidConfig(path)
        }
        guard let headerIndex = tables.headerIndex else { return ConfigUpdate(hasServer: false, updated: nil) }
        guard !tables.hasSubtables else {
            throw AgentSetupError(
                "~/\(path) has more UseMac MCP settings in [mcp_servers.usemac.…] tables. Remove the "
                    + "[mcp_servers.usemac] table and those tables by hand. Nothing was changed."
            )
        }

        let lines = tables.lines
        // Keep comments and blank lines at the end of the table: they usually introduce the next table.
        var end = tables.bodyEnd
        while end > headerIndex + 1, lines[end - 1].tokens.isEmpty || lines[end - 1].tokens.first?.isComment == true {
            end -= 1
        }
        // At the end of the file, also drop the blank line that Connect added before the table.
        var start = headerIndex
        if end == lines.count, start > 0, lines[start - 1].tokens.isEmpty {
            start -= 1
        }
        let startOffset = lines[start].start
        let endOffset = end < lines.count ? lines[end].start : source.length
        let output = source.substring(to: startOffset) + source.substring(from: endOffset)
        return ConfigUpdate(hasServer: true, updated: Data(output.utf8))
    }

    private struct Tables {
        let lines: [Line]
        let newline: String
        /// The line of the [mcp_servers.usemac] header, if any.
        let headerIndex: Int?
        /// The first line after the UseMac table's body.
        let bodyEnd: Int
        let nesting: Int
        /// Whether tables such as [mcp_servers.usemac.env] add settings to the UseMac server.
        let hasSubtables: Bool
    }

    private static func update(_ text: String, cliPath: String) throws -> ConfigUpdate {
        let source = text as NSString
        let tables = try scanTables(source)
        let lines = tables.lines
        let newline = tables.newline
        let settings = "command = \(escaped(cliPath))\(newline)args = [\"mcp\"]\(newline)"
        let bodyEnd = tables.bodyEnd

        guard let headerIndex = tables.headerIndex else {
            // Appending inside an unterminated array or inline table would not create an MCP table.
            guard tables.nesting == 0 else { throw InvalidSyntax() }
            let separator: String
            if text.isEmpty || text.hasSuffix(newline + newline) {
                separator = ""
            } else {
                separator = text.utf8.last == 10 ? newline : newline + newline
            }
            let output = text + separator + "[mcp_servers.usemac]" + newline + settings
            return ConfigUpdate(hasServer: false, updated: Data(output.utf8))
        }

        let header = lines[headerIndex]
        let body = lines[(headerIndex + 1)..<bodyEnd]
        var reader = Reader(source: source, tokens: body.flatMap { line in
            let terminator = line.lineEnding.map { [Token(text: $0, range: NSRange(location: 0, length: 0))] } ?? []
            return line.tokens + terminator
        })
        let values = try reader.assignments()
        if values.count == 2, values[["command"]] == .string(cliPath), values[["args"]] == .array([.string("mcp")]) {
            return ConfigUpdate(hasServer: true, updated: nil)
        }

        let suffixStart = bodyEnd < lines.count ? lines[bodyEnd].start : source.length
        var output = source.substring(to: header.end)
        if header.lineEnding == nil { output += newline }
        output += settings
        for line in body {
            if line.tokens.isEmpty || line.tokens.first?.isComment == true {
                output += source.substring(with: NSRange(location: line.start, length: line.end - line.start))
            } else if let comment = line.tokens.last, comment.isComment {
                output += comment.text + (line.lineEnding ?? "")
            }
        }
        output += source.substring(from: suffixStart)
        return ConfigUpdate(hasServer: true, updated: Data(output.utf8))
    }

    private static func scanTables(_ source: NSString) throws -> Tables {
        let lines = try tokenize(source)
        let newline = lines.compactMap(\.lineEnding).first ?? "\n"
        var headerIndex: Int?
        var bodyEnd = lines.count
        var activeTable: [String] = []
        var nesting = 0
        var hasSubtables = false

        for (index, line) in lines.enumerated() {
            let tokens = line.tokens.filter { !$0.isComment }
            if nesting == 0, tokens.first?.text == "[" {
                var header = Reader(source: source, tokens: tokens)
                if let table = try? header.tableHeader() {
                    if table.key == section {
                        guard !table.isArray, headerIndex == nil else { throw InvalidSyntax() }
                        headerIndex = index
                    } else if headerIndex != nil && bodyEnd == lines.count {
                        bodyEnd = index
                    }
                    if table.key.starts(with: section),
                       ["command", "args"].contains(table.key.dropFirst(section.count).first ?? "") {
                        throw InvalidSyntax()
                    }
                    if table.key.count > section.count && table.key.starts(with: section) {
                        hasSubtables = true
                    }
                    activeTable = table.key
                    continue
                }
                if tokens.contains(where: { $0.text.contains("mcp_servers") })
                    && tokens.contains(where: { $0.text.contains("usemac") }) {
                    throw InvalidSyntax()
                }
            } else if nesting == 0 {
                var assignment = Reader(source: source, tokens: tokens)
                if let key = try? assignment.key(), assignment.take("=") {
                    let fullKey = activeTable + key
                    if (activeTable.isEmpty || activeTable == ["mcp_servers"])
                        && (fullKey.starts(with: section) || section.starts(with: fullKey)) {
                        throw InvalidSyntax()
                    }
                }
            }
            for token in tokens {
                switch token.text {
                case "[", "{": nesting += 1
                case "]", "}": nesting = max(0, nesting - 1)
                default: break
                }
            }
        }
        return Tables(
            lines: lines, newline: newline, headerIndex: headerIndex, bodyEnd: bodyEnd,
            nesting: nesting, hasSubtables: hasSubtables
        )
    }

    private static func tokenize(_ source: NSString) throws -> [Line] {
        let range = NSRange(location: 0, length: source.length)
        var lines: [Line] = []
        var tokens: [Token] = []
        var lineStart = 0
        for match in lexer.matches(in: source as String, range: range) {
            let text = source.substring(with: match.range)
            let token = Token(text: text, range: match.range)
            if token.isLineBreak {
                let end = NSMaxRange(match.range)
                lines.append(Line(start: lineStart, end: end, tokens: tokens, lineEnding: text))
                tokens.removeAll()
                lineStart = end
            } else if text == "\"\"\"" || text == "'''" {
                // Unclosed strings make it ambiguous whether following lines are even headers.
                throw InvalidSyntax()
            } else if !text.allSatisfy({ $0 == " " || $0 == "\t" }),
                      !(match.range.location == 0 && text == "\u{feff}") {
                tokens.append(token)
            }
        }
        if lineStart < source.length {
            lines.append(Line(start: lineStart, end: source.length, tokens: tokens, lineEnding: nil))
        }
        return lines
    }

    private static func escaped(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\u{0}"..."\u{1f}", "\u{7f}": output += String(format: "\\u%04X", scalar.value)
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }

    private enum Value: Equatable {
        case string(String)
        case array([Value])
        case other
    }

    private struct Reader {
        let source: NSString
        let tokens: [Token]
        private var index = 0

        init(source: NSString, tokens: [Token]) {
            self.source = source
            self.tokens = tokens
        }

        private var next: Token? { index < tokens.count ? tokens[index] : nil }

        mutating func take(_ expected: String) -> Bool {
            guard next?.text == expected else { return false }
            index += 1
            return true
        }

        mutating func key() throws -> [String] {
            var parts: [String] = []
            repeat {
                guard let token = next else { throw InvalidSyntax() }
                if token.isString && !token.isMultiline {
                    parts.append(try string(token))
                } else {
                    guard Self.matches(token.text, bareKey) else { throw InvalidSyntax() }
                    parts.append(token.text)
                }
                index += 1
            } while take(".")
            return parts
        }

        mutating func tableHeader() throws -> (key: [String], isArray: Bool) {
            guard take("[") else { throw InvalidSyntax() }
            let isArray = take("[")
            let name = try key()
            guard take("]"), !isArray || take("]"), next == nil else { throw InvalidSyntax() }
            return (name, isArray)
        }

        mutating func assignments() throws -> [[String]: Value] {
            var values: [[String]: Value] = [:]
            skipLineTrivia()
            while next != nil {
                let name = try key()
                guard take("="), !values.keys.contains(where: { $0.starts(with: name) || name.starts(with: $0) })
                else { throw InvalidSyntax() }
                values[name] = try value()
                if next?.isComment == true { index += 1 }
                guard next == nil || next?.isLineBreak == true else { throw InvalidSyntax() }
                skipLineTrivia()
            }
            return values
        }

        private mutating func skipLineTrivia() {
            while let token = next, token.isComment || token.isLineBreak { index += 1 }
        }

        private mutating func value(depth: Int = 0) throws -> Value {
            // A damaged file must not be able to exhaust the stack during inspection.
            guard depth < 128, let token = next else { throw InvalidSyntax() }
            if token.isString {
                index += 1
                return .string(try string(token))
            }
            if take("[") {
                var items: [Value] = []
                skipLineTrivia()
                while !take("]") {
                    items.append(try value(depth: depth + 1))
                    skipLineTrivia()
                    if take("]") { break }
                    guard take(",") else { throw InvalidSyntax() }
                    skipLineTrivia()
                }
                return .array(items)
            }
            if take("{") {
                if take("}") { return .other }
                var keys: [[String]] = []
                repeat {
                    let name = try key()
                    guard take("="), !keys.contains(where: { $0.starts(with: name) || name.starts(with: $0) })
                    else { throw InvalidSyntax() }
                    keys.append(name)
                    _ = try value(depth: depth + 1)
                } while take(",")
                guard take("}") else { throw InvalidSyntax() }
                return .other
            }

            guard !token.isLineBreak else { throw InvalidSyntax() }
            let start = token.range.location
            var end = start
            while let part = next, !part.isLineBreak, !part.isComment, ![",", "]", "}"].contains(part.text) {
                end = NSMaxRange(part.range)
                index += 1
            }
            let atom = source.substring(with: NSRange(location: start, length: end - start))
            guard Self.matches(atom, scalar) else { throw InvalidSyntax() }
            return .other
        }

        private static func matches(_ text: String, _ regex: NSRegularExpression) -> Bool {
            regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
        }

        private func string(_ token: Token) throws -> String {
            let delimiterCount = token.isMultiline ? 3 : 1
            let raw = token.text.unicodeScalars
            guard raw.count >= delimiterCount * 2 else { throw InvalidSyntax() }
            var body = raw.dropFirst(delimiterCount).dropLast(delimiterCount)
            if token.isMultiline {
                if body.starts(with: "\r\n".unicodeScalars) {
                    body = body.dropFirst(2)
                } else if body.first == "\n" {
                    body = body.dropFirst()
                }
            }
            let literal = token.text.hasPrefix("'")
            let scalars = Array(body)
            var output = ""
            var offset = 0

            while offset < scalars.count {
                let character = scalars[offset]
                offset += 1
                if character == "\\", !literal {
                    let afterSlash = offset
                    while offset < scalars.count, scalars[offset] == " " || scalars[offset] == "\t" { offset += 1 }
                    if token.isMultiline, offset < scalars.count, scalars[offset] == "\r" || scalars[offset] == "\n" {
                        while offset < scalars.count, [" ", "\t", "\r", "\n"].contains(scalars[offset]) { offset += 1 }
                        continue
                    }
                    offset = afterSlash
                    guard offset < scalars.count else { throw InvalidSyntax() }
                    let escape = scalars[offset]
                    offset += 1
                    switch escape {
                    case "b": output += "\u{8}"
                    case "t": output += "\t"
                    case "n": output += "\n"
                    case "f": output += "\u{c}"
                    case "r": output += "\r"
                    case "\"", "\\": output.unicodeScalars.append(escape)
                    case "u", "U":
                        let count = escape == "u" ? 4 : 8
                        guard offset + count <= scalars.count else { throw InvalidSyntax() }
                        let hexadecimal = String(String.UnicodeScalarView(scalars[offset..<(offset + count)]))
                        guard hexadecimal.allSatisfy(\.isHexDigit), let number = UInt32(hexadecimal, radix: 16),
                              let decoded = Unicode.Scalar(number) else { throw InvalidSyntax() }
                        output.unicodeScalars.append(decoded)
                        offset += count
                    default: throw InvalidSyntax()
                    }
                } else {
                    let isMultilineBreak = token.isMultiline && (character == "\n"
                        || (character == "\r" && offset < scalars.count && scalars[offset] == "\n"))
                    guard character == "\t" || isMultilineBreak || (character.value >= 0x20 && character.value != 0x7f)
                    else { throw InvalidSyntax() }
                    output.unicodeScalars.append(character)
                }
            }
            return output
        }
    }
}
