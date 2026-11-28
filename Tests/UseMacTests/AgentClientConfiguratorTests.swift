import Darwin
import Foundation
import XCTest
@testable import UseMacEngine

final class AgentClientConfiguratorTests: XCTestCase {
    private let cliPath = "/Applications/UseMac.app/Contents/Helpers/usemac"
    private let socketPath = "/tmp/usemac-test.sock"
    private let click = ApprovalInputCheck.PhysicalClick(sourcePid: 0, downTime: 1, upTime: 1.1)

    func testDetectsAllClientsWithoutWriting() throws {
        try withFixture { fixture in
            let count = AgentClientID.allCases.count
            XCTAssertEqual(inspect(fixture).map(\.state), Array(repeating: .notInstalled, count: count))
            try fixture.installAll()
            let statuses = inspect(fixture)
            XCTAssertEqual(statuses.map(\.client), AgentClientID.allCases)
            XCTAssertTrue(statuses.allSatisfy { $0.isInstalled && $0.state == .notConfigured })
            XCTAssertEqual(statuses.map(\.configPath), AgentClientID.allCases.map {
                fixture.home.appendingPathComponent($0.configRelativePath)
            })
            XCTAssertNil(statuses.first(where: { $0.client == .claudeDesktop })?.skillPath)
            XCTAssertNil(statuses.first(where: { $0.client == .lmStudio })?.skillPath)
            XCTAssertEqual(
                statuses.first(where: { $0.client == .zed })?.skillPath,
                fixture.home.appendingPathComponent(".agents/skills/usemac/SKILL.md")
            )
            XCTAssertTrue(statuses.allSatisfy { $0.manualSetup == nil })
            XCTAssertFalse(fixture.exists(".agents"))
            XCTAssertTrue(statuses.allSatisfy { !FileManager.default.fileExists(atPath: $0.configPath.path) })
        }
    }

    func testDetectsConfigMarkersAndRequiresExecutableClaudeBinary() throws {
        try withFixture { fixture in
            try fixture.mkdir(".local/bin/claude")
            XCTAssertEqual(inspect(fixture, client: .claudeCode).state, .notInstalled)
            try FileManager.default.removeItem(at: fixture.home.appendingPathComponent(".local/bin/claude"))
            try fixture.write("", to: ".local/bin/claude")
            XCTAssertEqual(inspect(fixture, client: .claudeCode).state, .notInstalled)
            try fixture.write("{}", to: ".claude.json")
            try fixture.mkdir("Library/Application Support/Claude")
            try fixture.mkdir(".cursor")
            try fixture.mkdir(".codex")
            try fixture.mkdir(".gemini/antigravity")
            // Antigravity's folder lives in ~/.gemini, too, but doesn't mean Gemini CLI is installed.
            XCTAssertEqual(inspect(fixture, client: .geminiCLI).state, .notInstalled)
            try fixture.mkdir(".copilot")
            try fixture.write("{}", to: ".gemini/settings.json")
            try fixture.mkdir(".config/zed")
            try fixture.mkdir(".lmstudio")
            XCTAssertEqual(
                inspect(fixture).map(\.state), Array(repeating: .notConfigured, count: AgentClientID.allCases.count)
            )
        }
    }

    func testCreatesConfigurationAndStampedSkillsForAllDetectedClients() throws {
        try withFixture { fixture in
            try fixture.installAll()
            let results = fixture.configurator.configureAllDetected(
                cliPath: cliPath, socketPath: socketPath, agentDocsDir: fixture.docs, confirmedBy: click
            )

            XCTAssertEqual(results.map(\.client), AgentClientID.allCases)
            for result in results { XCTAssertEqual(try result.result.get().state, .configured) }
            for client in AgentClientID.allCases where client != .codex {
                try assertJSONServer(fixture, client: client)
                XCTAssertFalse(fixture.exists(client.configRelativePath + ".usemac.bak"))
            }
            XCTAssertEqual(
                try fixture.read(".codex/config.toml"),
                "[mcp_servers.usemac]\ncommand = \"\(cliPath)\"\nargs = [\"mcp\"]\n"
            )
            let copilot = try assertJSONServer(fixture, client: .gitHubCopilot)
            let copilotServer = try XCTUnwrap((copilot["mcpServers"] as? [String: Any])?["usemac"] as? [String: Any])
            XCTAssertEqual(copilotServer["type"] as? String, "stdio")
            XCTAssertEqual(copilotServer["tools"] as? [String], ["*"])
            let zed = try assertJSONServer(fixture, client: .zed)
            XCTAssertNil(zed["mcpServers"])
            for root in [
                ".agents/skills", ".claude/skills", ".cursor/skills", ".codex/skills", ".gemini/antigravity/skills",
                ".copilot/skills", ".gemini/skills"
            ] {
                let skill = try fixture.read(root + "/usemac/SKILL.md")
                let reference = try fixture.read(root + "/usemac/references/REFERENCE.md")
                XCTAssertEqual(skill, "---\nname: usemac\n---\nRun \(cliPath) on \(socketPath).\n")
                XCTAssertEqual(reference, "Reference for \(cliPath) and \(socketPath).\n")
            }
            XCTAssertFalse(fixture.exists("Library/Application Support/Claude/skills"))
            XCTAssertFalse(fixture.exists(".lmstudio/skills"))
            XCTAssertFalse(fixture.exists(".config/zed/skills"))
            XCTAssertTrue(inspect(fixture).allSatisfy { $0.state == .configured })
        }
    }

    func testClaudeDesktopOnlyDoesNotInstallUniversalSkill() throws {
        try withFixture { fixture in
            try fixture.mkdir("Library/Application Support/Claude")
            try configure(.claudeDesktop, in: fixture)
            XCTAssertFalse(fixture.exists(".agents"))
            try assertJSONServer(fixture, client: .claudeDesktop)
        }
    }

    func testJSONMergesPreserveSettingsAndOtherServersAndOnlyBackUpOncePerChange() throws {
        try withFixture { fixture in
            for client in AgentClientID.allCases where client != .codex {
                let key = try XCTUnwrap(client.jsonServersKey)
                let prefix = #"{"\#(key)":{"anotherServer":{"command":"/bin/echo","args":["existing"]},"usemac":"#
                let suffix = #"},"ui":{"enabled":true},"count":7}"#
                let original = prefix + #"{"command":"/old","args":["mcp"]}"# + suffix
                let path = client.configRelativePath
                try fixture.write(original, to: path)
                try fixture.setPermissions(0o644, of: path)
                XCTAssertEqual(inspect(fixture, client: client).state, .needsUpdate)
                try configure(client, in: fixture)
                let updated = try fixture.read(path)
                // Only UseMac's value changes: the order and spacing of everything else stay as they were.
                XCTAssertTrue(updated.hasPrefix(prefix), updated)
                XCTAssertTrue(updated.hasSuffix(suffix), updated)
                XCTAssertEqual(try fixture.permissions(of: path), 0o644, client.rawValue)
                XCTAssertEqual(try fixture.permissions(of: path + ".usemac.bak"), 0o600, client.rawValue)
                let object = try assertJSONServer(fixture, client: client)
                XCTAssertEqual(object["count"] as? Int, 7)
                XCTAssertEqual(object["ui"] as? [String: Bool], ["enabled": true])
                let servers = try XCTUnwrap(object[key] as? [String: [String: Any]])
                XCTAssertEqual(servers["anotherServer"]?["command"] as? String, "/bin/echo")
                XCTAssertEqual(servers["anotherServer"]?["args"] as? [String], ["existing"])
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), original)

                try configure(client, in: fixture)
                XCTAssertEqual(try fixture.read(path), updated)
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), original)
            }
        }
    }

    func testAppendsCodexTableWithSeparatorWithoutRewritingOriginalBytes() throws {
        try withFixture { fixture in
            let original = "# A comment\r\n[projects.\"/tmp/example\"]\r\ntrust_level = 'trusted'\r\n"
            let path = AgentClientID.codex.configRelativePath
            try fixture.write(original, to: path)
            try configure(.codex, in: fixture)
            XCTAssertEqual(
                try fixture.read(path),
                original + "\r\n[mcp_servers.usemac]\r\ncommand = \"\(cliPath)\"\r\nargs = [\"mcp\"]\r\n"
            )
            XCTAssertEqual(try fixture.read(path + ".usemac.bak"), original)
        }
    }

    func testUpdatesOnlyCodexTableEvenWithHeadersInMultilineStrings() throws {
        try withFixture { fixture in
            let prefix = "# Before\r\ntext = '''\r\n[mcp_servers.usemac]\r\nNot a table\r\n'''\r\n"
            let header = "[mcp_servers . 'usemac'] # Keep the header comment\r\n"
            let previousSettings = "command = '/old/bin' # Keep this note\r\nargs = [\r\n 'mcp'\r\n]\r\n# Before the next table\r\n\r\n"
            let suffix = "[[another]] # Keep spacing\r\nweird  =  'text'\r\n[mcp_servers.other]\r\ncommand = '/another'"
            let original = prefix + header + previousSettings + suffix
            let path = AgentClientID.codex.configRelativePath
            try fixture.write(original, to: path)

            let escapedPath = "/Example \"with quotes\" and \\ backslash/UseMac\t"
            try configure(.codex, in: fixture, cli: escapedPath)
            let updated = try fixture.read(path)
            let expectedSettings = "command = \"/Example \\\"with quotes\\\" and \\\\ backslash/UseMac\\u0009\"\r\nargs = [\"mcp\"]\r\n"
            XCTAssertEqual(updated, prefix + header + expectedSettings + "# Keep this note\r\n# Before the next table\r\n\r\n" + suffix)
            XCTAssertEqual(try fixture.read(path + ".usemac.bak"), original)
            XCTAssertEqual(inspect(fixture, client: .codex, cli: escapedPath).state, .configured)

            try configure(.codex, in: fixture, cli: escapedPath)
            XCTAssertEqual(try fixture.read(path), updated)
            XCTAssertEqual(try fixture.read(path + ".usemac.bak"), original)
        }
    }

    func testRejectsMalformedJSONAndContinuesWithOtherDetectedClients() throws {
        try withFixture { fixture in
            let malformed = "{ \"mcpServers\": "
            let cursorPath = AgentClientID.cursor.configRelativePath
            let claudePath = AgentClientID.claudeCode.configRelativePath
            let desktopPath = AgentClientID.claudeDesktop.configRelativePath
            try fixture.write(malformed, to: cursorPath)
            try fixture.write("[]", to: claudePath)
            try fixture.write("{\"mcpServers\": false}", to: desktopPath)
            try fixture.mkdir(".gemini/antigravity")

            let results = fixture.configurator.configureAllDetected(
                cliPath: cliPath, socketPath: socketPath, agentDocsDir: fixture.docs, confirmedBy: click
            )
            XCTAssertEqual(results.count, 4)
            for entry in results {
                if entry.client == .antigravity {
                    XCTAssertEqual(try entry.result.get().state, .configured)
                } else {
                    XCTAssertThrowsError(try entry.result.get())
                }
            }
            XCTAssertTrue(inspect(fixture, client: .cursor).detail.contains("invalid JSON"))
            XCTAssertNotNil(inspect(fixture, client: .cursor).manualSetup)
            XCTAssertEqual(try fixture.read(cursorPath), malformed)
            XCTAssertEqual(try fixture.read(claudePath), "[]")
            XCTAssertEqual(try fixture.read(desktopPath), "{\"mcpServers\": false}")
            XCTAssertFalse(fixture.exists(cursorPath + ".usemac.bak"))
            XCTAssertFalse(fixture.exists(".cursor/skills"))
        }
    }

    func testRefusesMalformedOrConflictingCodexTableWithoutBackupOrSkillWrites() throws {
        let malformed = [
            Data([0xff]),
            Data("[mcp_servers.usemac]\ncommand = ".utf8),
            Data("[mcp_servers.usemac]\ncommand = /no-quotes\n[other]\nname = 'unchanged'".utf8),
            Data("[mcp_servers.usemac]\nargs = [\"mcp\"\n[other]\nname = 'unchanged'".utf8),
            Data("[mcp_servers.usemac]\ncommand = '/old'\ncommand = '/duplicate'\n".utf8),
            Data("[mcp_servers.usemac]\n[mcp_servers.'usemac']\n".utf8),
            Data("[mcp_servers]\nusemac.command = '/old'\n".utf8),
            Data("[mcp_servers.usemac\ncommand = '/old'\n".utf8),
            Data("entries = ['incomplete'\n".utf8)
        ]
        try withFixture { fixture in
            let path = AgentClientID.codex.configRelativePath
            for original in malformed {
                try fixture.write(original, to: path)
                XCTAssertThrowsError(try configure(.codex, in: fixture)) {
                    XCTAssertTrue($0.localizedDescription.contains("TOML"), $0.localizedDescription)
                }
                XCTAssertEqual(try Data(contentsOf: fixture.home.appendingPathComponent(path)), original)
                XCTAssertFalse(fixture.exists(path + ".usemac.bak"))
                XCTAssertFalse(fixture.exists(".codex/skills"))
            }
        }
    }

    func testRefusesSymlinksAtConfigBackupAndEverySkillDestination() throws {
        let config = ".cursor/mcp.json"
        let paths = [
            config, ".cursor", config + ".usemac.bak", ".cursor/skills/usemac",
            ".cursor/skills/usemac/SKILL.md", ".cursor/skills/usemac/references",
            ".cursor/skills/usemac/references/REFERENCE.md", ".agents/skills", ".agents/skills/usemac"
        ]
        for path in paths {
            try withFixture { fixture in
                let protected = fixture.home.appendingPathComponent("protected")
                if path == ".cursor" {
                    try fixture.write("{}", to: "protected/mcp.json")
                } else {
                    try fixture.write("keep me", to: "protected")
                }
                let original = path == config || path == ".cursor" ? nil : "{}"
                if let original { try fixture.write(original, to: config) }
                try fixture.symlink(path, to: protected)

                XCTAssertThrowsError(try configure(.cursor, in: fixture), path) {
                    XCTAssertTrue($0.localizedDescription.contains("symbolic link"), $0.localizedDescription)
                }
                if let original { XCTAssertEqual(try fixture.read(config), original) }
                if path == ".cursor" {
                    XCTAssertEqual(try fixture.read("protected/mcp.json"), "{}")
                } else {
                    XCTAssertEqual(try fixture.read("protected"), "keep me")
                }
                XCTAssertFalse(fixture.exists(".agents/skills/usemac/references"))
            }
        }
    }

    func testRefusesAnotherSkillEvenWhenItsBodyContainsNameUsemac() throws {
        try withFixture { fixture in
            let path = ".claude/skills/usemac/SKILL.md"
            let original = "---\nname: another-skill\n---\nname: usemac\n"
            try fixture.write(original, to: path)

            XCTAssertThrowsError(try configure(.claudeCode, in: fixture)) {
                XCTAssertTrue($0.localizedDescription.contains("frontmatter"))
            }
            XCTAssertEqual(try fixture.read(path), original)
            XCTAssertFalse(fixture.exists(".claude.json"))
            XCTAssertFalse(fixture.exists(".agents"))
        }
    }

    func testNeedsUpdateForNewCLIPathNewSocketOrMissingReference() throws {
        try withFixture { fixture in
            try fixture.installAll()
            try configure(.codex, in: fixture)
            XCTAssertEqual(inspect(fixture, client: .codex).state, .configured)
            XCTAssertEqual(inspect(fixture, client: .codex, cli: "/new/path/usemac").state, .needsUpdate)
            XCTAssertEqual(inspect(fixture, client: .codex, socket: "/new/usemac.sock").state, .needsUpdate)
            try FileManager.default.removeItem(at: fixture.home.appendingPathComponent(".codex/skills/usemac/references/REFERENCE.md"))
            XCTAssertEqual(inspect(fixture, client: .codex).state, .needsUpdate)
            try configure(.codex, in: fixture)
            XCTAssertEqual(inspect(fixture, client: .codex).state, .configured)
            XCTAssertFalse(fixture.exists(".codex/config.toml.usemac.bak"))
        }
    }

    func testCreatesFreshConfigsInEachNewClientsDocumentedFormat() throws {
        try withFixture { fixture in
            try fixture.installAll()
            for client in [AgentClientID.gitHubCopilot, .geminiCLI, .zed, .lmStudio] {
                XCTAssertFalse(fixture.exists(client.configRelativePath))
                try configure(client, in: fixture)
                XCTAssertFalse(fixture.exists(client.configRelativePath + ".usemac.bak"))
            }
            XCTAssertEqual(try fixture.read(".copilot/mcp-config.json"), """
                {
                  "mcpServers": {
                    "usemac": {
                      "type": "stdio",
                      "command": "\(cliPath)",
                      "args": ["mcp"],
                      "tools": ["*"]
                    }
                  }
                }

                """)
            XCTAssertEqual(try fixture.read(".config/zed/settings.json"), """
                {
                  "context_servers": {
                    "usemac": {
                      "command": "\(cliPath)",
                      "args": ["mcp"],
                      "env": {}
                    }
                  }
                }

                """)
            let plain = """
                {
                  "mcpServers": {
                    "usemac": {
                      "command": "\(cliPath)",
                      "args": ["mcp"]
                    }
                  }
                }

                """
            XCTAssertEqual(try fixture.read(".gemini/settings.json"), plain)
            XCTAssertEqual(try fixture.read(".lmstudio/mcp.json"), plain)
            XCTAssertEqual(try fixture.permissions(of: ".lmstudio/mcp.json"), 0o600)
        }
    }

    func testAddsToExistingServersAndDisconnectRestoresTheOriginalBytes() throws {
        let zedOriginal = """
            {
              "theme": "One Dark",
              "context_servers": {
                "other": {
                  "command": "/bin/echo",
                  "args": []
                }
              },
              "vim_mode": true
            }

            """
        let zedConnected = """
            {
              "theme": "One Dark",
              "context_servers": {
                "other": {
                  "command": "/bin/echo",
                  "args": []
                },
                "usemac": {
                  "command": "\(cliPath)",
                  "args": ["mcp"],
                  "env": {}
                }
              },
              "vim_mode": true
            }

            """
        let copilotOriginal = "{\r\n\t\"mcpServers\": {\r\n\t\t\"other\": {\"type\": \"http\", \"url\": \"https://example.com/mcp\"}\r\n\t}\r\n}"
        let copilotConnected = "{\r\n\t\"mcpServers\": {\r\n\t\t\"other\": {\"type\": \"http\", \"url\": \"https://example.com/mcp\"},"
            + "\r\n\t\t\"usemac\": {\r\n\t\t\t\"type\": \"stdio\",\r\n\t\t\t\"command\": \"\(cliPath)\",\r\n"
            + "\t\t\t\"args\": [\"mcp\"],\r\n\t\t\t\"tools\": [\"*\"]\r\n\t\t}\r\n\t}\r\n}"
        let lmStudioOriginal = #"{"mcpServers": {"other": {"command": "/bin/echo"}}, "z": [1, 2]}"#
        let lmStudioConnected = #"{"mcpServers": {"other": {"command": "/bin/echo"}, "usemac": {"command": ""#
            + cliPath + #"", "args": ["mcp"]}}, "z": [1, 2]}"#
        let cases: [(client: AgentClientID, original: String, connected: String)] = [
            (client: .zed, original: zedOriginal, connected: zedConnected),
            (client: .gitHubCopilot, original: copilotOriginal, connected: copilotConnected),
            (client: .lmStudio, original: lmStudioOriginal, connected: lmStudioConnected)
        ]
        try withFixture { fixture in
            try fixture.installAll()
            for entry in cases {
                let path = entry.client.configRelativePath
                try fixture.write(entry.original, to: path)
                XCTAssertEqual(inspect(fixture, client: entry.client).state, .notConfigured)

                try configure(entry.client, in: fixture)
                XCTAssertEqual(try fixture.read(path), entry.connected, entry.client.rawValue)
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), entry.original)
                XCTAssertEqual(inspect(fixture, client: entry.client).state, .configured)

                // Connecting again changes nothing, not even the backup.
                try configure(entry.client, in: fixture)
                XCTAssertEqual(try fixture.read(path), entry.connected)
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), entry.original)

                try fixture.configurator.disconnect(client: entry.client, confirmedBy: click)
                XCTAssertEqual(try fixture.read(path), entry.original, entry.client.rawValue)
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), entry.connected)
                XCTAssertEqual(inspect(fixture, client: entry.client).state, .notConfigured)

                try fixture.configurator.disconnect(client: entry.client, confirmedBy: click)
                XCTAssertEqual(try fixture.read(path), entry.original)
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), entry.connected)
            }
        }
    }

    func testLeavesNonStrictJSONUntouchedAndOffersTheEntryToPaste() throws {
        let cases: [(client: AgentClientID, original: String)] = [
            (client: .zed, original: "// Zed settings\n{\n  \"theme\": \"One Dark\",\n  \"context_servers\": {}\n}\n"),
            (client: .gitHubCopilot, original: "{\n  \"mcpServers\": {\n    \"other\": {\"type\": \"stdio\", \"command\": \"/bin/echo\"},\n  },\n}\n"),
            (client: .geminiCLI, original: "{\n  /* theme */ \"theme\": \"Default\"\n}\n")
        ]
        try withFixture { fixture in
            try fixture.installAll()
            for entry in cases {
                let path = entry.client.configRelativePath
                let key = try XCTUnwrap(entry.client.jsonServersKey)
                try fixture.write(entry.original, to: path)

                let status = inspect(fixture, client: entry.client)
                XCTAssertEqual(status.state, .needsUpdate)
                XCTAssertTrue(status.detail.contains("isn’t strict JSON"), status.detail)
                XCTAssertTrue(status.detail.contains("\"\(key)\""), status.detail)
                let snippet = try XCTUnwrap(status.manualSetup)
                XCTAssertTrue(snippet.hasPrefix("\"usemac\": {\n"), snippet)
                XCTAssertTrue(snippet.contains("\"command\": \"\(cliPath)\""), snippet)

                XCTAssertThrowsError(try configure(entry.client, in: fixture)) {
                    XCTAssertTrue($0.localizedDescription.contains(snippet), $0.localizedDescription)
                }
                XCTAssertThrowsError(try fixture.configurator.disconnect(client: entry.client, confirmedBy: click)) {
                    XCTAssertTrue($0.localizedDescription.contains("by hand"), $0.localizedDescription)
                }
                XCTAssertEqual(try fixture.read(path), entry.original)
                XCTAssertFalse(fixture.exists(path + ".usemac.bak"))
            }

            let results = fixture.configurator.configureAllDetected(
                cliPath: cliPath, socketPath: socketPath, agentDocsDir: fixture.docs, confirmedBy: click
            )
            for result in results where cases.contains(where: { $0.client == result.client }) {
                XCTAssertThrowsError(try result.result.get())
            }
            for entry in cases {
                XCTAssertEqual(try fixture.read(entry.client.configRelativePath), entry.original)
            }
        }
    }

    func testDisconnectRemovesOnlyTheUseMacServerForEveryClient() throws {
        try withFixture { fixture in
            try fixture.installAll()
            _ = fixture.configurator.configureAllDetected(
                cliPath: cliPath, socketPath: socketPath, agentDocsDir: fixture.docs, confirmedBy: click
            )
            for client in AgentClientID.allCases {
                let path = client.configRelativePath
                let connected = try fixture.read(path)
                let status = try fixture.configurator.disconnect(client: client, confirmedBy: click)
                XCTAssertEqual(status.state, .notConfigured)
                XCTAssertEqual(inspect(fixture, client: client).state, .notConfigured)
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), connected)
                let disconnected = try fixture.read(path)
                if let key = client.jsonServersKey {
                    let object = try XCTUnwrap(
                        JSONSerialization.jsonObject(with: Data(disconnected.utf8)) as? [String: Any]
                    )
                    XCTAssertEqual((object[key] as? [String: Any])?.count, 0, client.rawValue)
                } else {
                    XCTAssertEqual(disconnected, "")
                }

                try fixture.configurator.disconnect(client: client, confirmedBy: click)
                XCTAssertEqual(try fixture.read(path), disconnected)
                XCTAssertEqual(try fixture.read(path + ".usemac.bak"), connected)
            }
            // The skill stays: the universal copy is shared, and the skill works without MCP.
            XCTAssertTrue(fixture.exists(".agents/skills/usemac/SKILL.md"))
            XCTAssertTrue(fixture.exists(".claude/skills/usemac/SKILL.md"))
        }
    }

    func testDisconnectRestoresCodexBytesAndKeepsTheNextTablesComments() throws {
        try withFixture { fixture in
            let path = AgentClientID.codex.configRelativePath
            let original = "# A comment\r\n[projects.\"/tmp/example\"]\r\ntrust_level = 'trusted'\r\n"
            try fixture.write(original, to: path)
            try configure(.codex, in: fixture)
            XCTAssertNotEqual(try fixture.read(path), original)
            try fixture.configurator.disconnect(client: .codex, confirmedBy: click)
            XCTAssertEqual(try fixture.read(path), original)
            try fixture.configurator.disconnect(client: .codex, confirmedBy: click)
            XCTAssertEqual(try fixture.read(path), original)

            try fixture.write("[mcp_servers.usemac]\ncommand = '/old'\n\n# Next\n[other]\nkey = 1\n", to: path)
            try fixture.configurator.disconnect(client: .codex, confirmedBy: click)
            XCTAssertEqual(try fixture.read(path), "\n# Next\n[other]\nkey = 1\n")

            let withSubtable = "[mcp_servers.usemac]\ncommand = '/old'\n[mcp_servers.usemac.env]\nKEY = 'value'\n"
            try fixture.write(withSubtable, to: path)
            XCTAssertThrowsError(try fixture.configurator.disconnect(client: .codex, confirmedBy: click)) {
                XCTAssertTrue($0.localizedDescription.contains("by hand"), $0.localizedDescription)
            }
            XCTAssertEqual(try fixture.read(path), withSubtable)
        }
    }

    /// Every in-place edit is checked against the parsed original before it is written. These configs must pass
    /// that check, and the written result must equal the original with only UseMac's entry changed.
    func testInPlaceEditsChangeOnlyUseMacsEntryInTheParsedDocument() throws {
        try withFixture { fixture in
            for client in [AgentClientID.cursor, .zed, .gitHubCopilot] {
                let key = try XCTUnwrap(client.jsonServersKey)
                let configs = [
                    "{}",
                    "{\n  \"theme\": \"dark\"\n}\n",
                    #"{"\#(key)":{"anotherServer":{"command":"/bin/echo","args":["existing"]},"usemac":{"command":"/old","args":["mcp"]}},"ui":{"enabled":true},"count":7}"#,
                    "{\r\n\t\"\(key)\": {\r\n\t\t\"other\": {\"type\": \"http\", \"url\": \"https://example.com/mcp\"}\r\n\t}\r\n}",
                    // An escaped key still names UseMac's entry.
                    "{\"\(key)\": {\"use\\u006dac\": {\"command\": \"/old\"}}, \"n\": [1, 2.5, true, null, \"\\u00e9\"]}"
                ]
                var entry: [String: Any] = ["command": cliPath, "args": ["mcp"]]
                if client == .zed { entry["env"] = [String: Any]() }
                if client == .gitHubCopilot {
                    entry["type"] = "stdio"
                    entry["tools"] = ["*"]
                }

                for original in configs {
                    let path = client.configRelativePath
                    try fixture.write(original, to: path)
                    let originalObject = try parsedObject(original)

                    try configure(client, in: fixture)
                    var expected = originalObject
                    var servers = expected[key] as? [String: Any] ?? [:]
                    servers["usemac"] = entry
                    expected[key] = servers
                    let connected = try parsedObject(fixture.read(path))
                    XCTAssertEqual(NSDictionary(dictionary: connected), NSDictionary(dictionary: expected), original)

                    try fixture.configurator.disconnect(client: client, confirmedBy: click)
                    servers["usemac"] = nil
                    expected[key] = servers
                    let disconnected = try parsedObject(fixture.read(path))
                    XCTAssertEqual(NSDictionary(dictionary: disconnected), NSDictionary(dictionary: expected), original)
                }
            }
        }
    }

    private func parsedObject(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private struct Fixture {
        let root: URL

        var home: URL { root.appendingPathComponent("home", isDirectory: true) }
        var apps: URL { root.appendingPathComponent("Applications", isDirectory: true) }
        var docs: URL { root.appendingPathComponent("agent-docs", isDirectory: true) }

        var configurator: AgentClientConfigurator {
            AgentClientConfigurator(environment: .init(
                homeDirectory: home,
                applicationsDirectory: apps,
                claudeBinaryCandidates: [home.appendingPathComponent(".local/bin/claude")],
                binaryDirectories: [home.appendingPathComponent(".local/bin")]
            ))
        }

        func installAll() throws {
            try write("#!/bin/sh\n", to: ".local/bin/claude")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.appendingPathComponent(".local/bin/claude").path)
            try FileManager.default.createDirectory(at: apps.appendingPathComponent("Claude.app"), withIntermediateDirectories: true)
            try mkdir("Applications/Cursor.app")
            try FileManager.default.createDirectory(at: apps.appendingPathComponent("Codex.app"), withIntermediateDirectories: true)
            try mkdir("Applications/Antigravity.app")
            try write("#!/bin/sh\n", to: ".local/bin/gemini")
            try setPermissions(0o700, of: ".local/bin/gemini")
            try FileManager.default.createDirectory(
                at: apps.appendingPathComponent("Visual Studio Code.app"), withIntermediateDirectories: true
            )
            try mkdir("Applications/Zed.app")
            try FileManager.default.createDirectory(
                at: apps.appendingPathComponent("LM Studio.app"), withIntermediateDirectories: true
            )
        }

        func setPermissions(_ mode: Int, of path: String) throws {
            try FileManager.default.setAttributes(
                [.posixPermissions: mode], ofItemAtPath: home.appendingPathComponent(path).path
            )
        }

        func permissions(of path: String) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(path).path)
            return try XCTUnwrap(attributes[.posixPermissions] as? Int)
        }

        func mkdir(_ path: String) throws {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
        }

        func write(_ string: String, to path: String) throws { try write(Data(string.utf8), to: path) }

        func write(_ data: Data, to path: String) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        func read(_ path: String) throws -> String {
            try String(contentsOf: home.appendingPathComponent(path), encoding: .utf8)
        }

        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path) }

        func symlink(_ path: String, to target: URL) throws {
            let link = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard Darwin.symlink(target.path, link.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }

    private func withFixture(_ test: (Fixture) throws -> Void) throws {
        let fixture = Fixture(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try fixture.mkdir("")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let skill = fixture.docs.appendingPathComponent("skills/usemac")
        let reference = skill.appendingPathComponent("references")
        try FileManager.default.createDirectory(at: reference, withIntermediateDirectories: true)
        try "---\nname: usemac\n---\nRun {{USEMAC_BIN}} on {{USEMAC_SOCKET}}.\n"
            .write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try "Reference for {{USEMAC_BIN}} and {{USEMAC_SOCKET}}.\n"
            .write(to: reference.appendingPathComponent("REFERENCE.md"), atomically: true, encoding: .utf8)
        try test(fixture)
    }

    private func inspect(_ fixture: Fixture, cli: String? = nil, socket: String? = nil) -> [AgentClientStatus] {
        fixture.configurator.inspectAll(cliPath: cli ?? cliPath, socketPath: socket ?? socketPath, agentDocsDir: fixture.docs)
    }

    private func inspect(_ fixture: Fixture, client: AgentClientID, cli: String? = nil, socket: String? = nil) -> AgentClientStatus {
        inspect(fixture, cli: cli, socket: socket).first { $0.client == client }!
    }

    private func configure(_ client: AgentClientID, in fixture: Fixture, cli: String? = nil) throws {
        try fixture.configurator.configure(
            client: client, cliPath: cli ?? cliPath, socketPath: socketPath, agentDocsDir: fixture.docs, confirmedBy: click
        )
    }

    @discardableResult
    private func assertJSONServer(_ fixture: Fixture, client: AgentClientID) throws -> [String: Any] {
        let url = fixture.home.appendingPathComponent(client.configRelativePath)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let key = try XCTUnwrap(client.jsonServersKey)
        let servers = try XCTUnwrap(object[key] as? [String: Any])
        let server = try XCTUnwrap(servers["usemac"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, cliPath, client.rawValue)
        XCTAssertEqual(server["args"] as? [String], ["mcp"], client.rawValue)
        return object
    }
}
