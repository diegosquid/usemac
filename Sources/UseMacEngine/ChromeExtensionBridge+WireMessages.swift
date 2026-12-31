import Foundation
import UseMacProtocol
import Network

struct BrowserTaskGroup: Encodable, Sendable {
    let taskId: String
    let title: String?
}

extension ChromeExtensionBridge {
    struct TabUrlPayload: Decodable, Sendable {
        let tabId: Int?
        let windowId: Int?
        let url: String?
        let pendingUrl: String?
        let title: String?
        let active: Bool?
        let removed: Bool?
        let loading: Bool?
    }

    struct TabsSnapshotItem: Decodable, Sendable {
        let tabId: Int
        let url: String?
        let loading: Bool?
        let active: Bool?
        let usemac: Bool?
    }

    struct TabsSnapshotPayload: Decodable, Sendable {
        let tabs: [TabsSnapshotItem]?
        let lastTabId: Int?
    }

    struct CachedTabURL {
        var url: String
        var loading: Bool
    }

    struct WireSiteRules: Encodable, Equatable, Sendable {
        let mode: String
        let deniedSites: [String]
        let readOnlySites: [String]
        let askSites: [String]
        let allowedSites: [String]

        init(rules: TargetRules) {
            self.mode = rules.mode.rawValue
            self.deniedSites = rules.deniedSites
            self.readOnlySites = rules.readOnlySites
            self.askSites = rules.askSites
            self.allowedSites = rules.allowedSites
        }
    }

    struct SiteRulesWireMessage: Encodable {
        let type = "site_rules"
        let siteRules: WireSiteRules
    }

    /// Single-pass decoder for incoming WebSocket messages (avoids decoding JSON twice per message).
    enum IncomingMessage: Decodable {
        case hello(HelloPayload?)
        case auth(AuthPayload?)
        case profileInfo(ProfileInfoPayload?)
        case ping
        case tabActivity(TabActivityPayload?)
        case frame(FramePayload?)
        case cursor(CursorPayload?)
        case streamStopped(StreamStoppedPayload?)
        case stopRequested(StopRequestedPayload?)
        case handoffDecision(HandoffDecisionPayload?)
        case tabUrl(TabUrlPayload?)
        case tabsSnapshot(TabsSnapshotPayload?)
        case response(ResponsePayload?)
        case recordAck(RecordAck?)
        case recordedEvent(RecordedEventEnvelope?)
        case recordRevoked(RecordRevoked?)
        case unknown

        private enum CodingKeys: String, CodingKey {
            case type
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = try container.decode(String.self, forKey: .type)
            switch type {
            case "hello":
                self = .hello(try? HelloPayload(from: decoder))
            case "auth":
                self = .auth(try? AuthPayload(from: decoder))
            case "profile_info":
                self = .profileInfo(try? ProfileInfoPayload(from: decoder))
            case "ping":
                self = .ping
            case "tab_activity":
                self = .tabActivity(try? TabActivityPayload(from: decoder))
            case "frame":
                self = .frame(try? FramePayload(from: decoder))
            case "cursor":
                self = .cursor(try? CursorPayload(from: decoder))
            case "stream_stopped":
                self = .streamStopped(try? StreamStoppedPayload(from: decoder))
            case "stop_requested":
                self = .stopRequested(try? StopRequestedPayload(from: decoder))
            case "handoff_decision":
                self = .handoffDecision(try? HandoffDecisionPayload(from: decoder))
            case "tab_url":
                self = .tabUrl(try? TabUrlPayload(from: decoder))
            case "tabs_snapshot":
                self = .tabsSnapshot(try? TabsSnapshotPayload(from: decoder))
            case "record_ack":
                self = .recordAck(try? RecordAck(from: decoder))
            case "recorded_event":
                self = .recordedEvent(try? RecordedEventEnvelope(from: decoder))
            case "record_revoked":
                self = .recordRevoked(try? RecordRevoked(from: decoder))
            case "response":
                self = .response(try? ResponsePayload(from: decoder))
            default:
                self = .unknown
            }
        }
    }

    struct HelloPayload: Decodable {
        let `protocol`: Int?
        let extensionVersion: String?
        /// `chrome.runtime.id`. Extensions that send it also accept `reload_extension`.
        let extensionId: String?
        let extensionInstanceId: String?
        let profileName: String?
        let clientNonce: String?
        let hasKey: Bool?
        let capabilities: [String]?
        /// The browser family the extension sees from inside (`chrome`, `edge`, `brave`, `opera`). Informational.
        let browser: String?

        private enum CodingKeys: String, CodingKey {
            case `protocol`, extensionVersion, extensionId, extensionInstanceId, profileName, clientNonce, hasKey, browser, capabilities
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.protocol = try c.decodeIfPresent(Int.self, forKey: .protocol)
            self.extensionVersion = try c.decodeIfPresent(String.self, forKey: .extensionVersion)
            // Optional and informational: a malformed value must never cost the extension its handshake.
            self.extensionId = try? c.decodeIfPresent(String.self, forKey: .extensionId)
            self.extensionInstanceId = try? c.decodeIfPresent(String.self, forKey: .extensionInstanceId)
            self.profileName = try c.decodeIfPresent(String.self, forKey: .profileName)
            self.clientNonce = try c.decodeIfPresent(String.self, forKey: .clientNonce)
            self.hasKey = try c.decodeIfPresent(Bool.self, forKey: .hasKey)
            self.capabilities = try? c.decodeIfPresent([String].self, forKey: .capabilities)
            self.browser = try? c.decodeIfPresent(String.self, forKey: .browser)
        }
    }

    struct AuthPayload: Decodable {
        let clientProof: String?
    }

    struct ProfileInfoPayload: Decodable {
        let profileName: String?
        let tabCount: Int?
    }

    struct TabActivityPayload: Decodable {
        enum State: String, Decodable {
            case started, blocked, resumed, ended
        }

        let tabId: Int
        let requestId: String
        let state: State
    }

    struct FramePayload: Decodable, Sendable {
        let tabId: Int?
        let requestId: String?
        let profileName: String?
        let url: String?
        let title: String?
        let viewportWidth: Int?
        let viewportHeight: Int?
        let jpegBase64: String?
        /// True while the tab indicator (#27) is on screen in this frame; older extensions never send it.
        let indicator: Bool?
    }

    struct CursorPayload: Decodable {
        let tabId: Int?
        let requestId: String?
        let x: Double?
        let y: Double?
        let viewportWidth: Double?
        let viewportHeight: Double?
        let phase: String?
        let label: String?
    }

    struct StreamStoppedPayload: Decodable {
        let tabId: Int?
        /// "closed", "stopped", "detached" (the tab is gone or the user stopped it) or "idle", "evicted" (the
        /// tab is still open; only its live stream stopped). Older extensions send no reason.
        let reason: String?
    }

    struct SnapshotAXNodesEnvelope: Decodable, Sendable {
        let axNodes: [BrowserAXWireNode]?
    }

    struct ActionResultAXNodesEnvelope: Decodable, Sendable {
        let observation: SnapshotAXNodesEnvelope?
    }

    struct ResponsePayload: Decodable, Sendable {
        let id: String
        let ok: Bool
        let tabId: Int?
        let profileName: String?
        let url: String?
        let title: String?
        let tabs: [BrowserTabInfo]?
        let extractResult: WireExtractResult?
        let snapshot: WindowSnapshot?
        let screenshotBase64: String?
        let screenshotWidth: Int?
        let screenshotHeight: Int?
        let screenshotLatencyMs: Double?
        let screenshotTruncated: Bool?
        let actionResult: BatchActionResult?
        let error: RPCErrorPayload?
        let windowId: Int?
        let restricted: Bool?
        let createdTab: Bool?
        let closedTabs: [OwnedTabOutcome]?
        let keptTabs: [OwnedTabOutcome]?
        let deferredMutationsForRule: String?
        let axNodes: [BrowserAXWireNode]?

        private enum CodingKeys: String, CodingKey {
            case id, ok, tabId, profileName, url, title, tabs, extractResult, snapshot
            case screenshotBase64, screenshotWidth, screenshotHeight, screenshotLatencyMs, screenshotTruncated
            case actionResult, error, windowId, restricted, createdTab, closedTabs, keptTabs
            case deferredMutationsForRule, axNodes
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try c.decode(String.self, forKey: .id)
            self.ok = try c.decode(Bool.self, forKey: .ok)
            self.tabId = try c.decodeIfPresent(Int.self, forKey: .tabId)
            self.profileName = try c.decodeIfPresent(String.self, forKey: .profileName)
            self.url = try c.decodeIfPresent(String.self, forKey: .url)
            self.title = try c.decodeIfPresent(String.self, forKey: .title)
            self.tabs = try c.decodeIfPresent([BrowserTabInfo].self, forKey: .tabs)
            self.extractResult = try c.decodeIfPresent(WireExtractResult.self, forKey: .extractResult)
            self.snapshot = try c.decodeIfPresent(WindowSnapshot.self, forKey: .snapshot)
            self.screenshotBase64 = try c.decodeIfPresent(String.self, forKey: .screenshotBase64)
            self.screenshotWidth = try c.decodeIfPresent(Int.self, forKey: .screenshotWidth)
            self.screenshotHeight = try c.decodeIfPresent(Int.self, forKey: .screenshotHeight)
            self.screenshotLatencyMs = try c.decodeIfPresent(Double.self, forKey: .screenshotLatencyMs)
            self.screenshotTruncated = try c.decodeIfPresent(Bool.self, forKey: .screenshotTruncated)
            self.actionResult = try c.decodeIfPresent(BatchActionResult.self, forKey: .actionResult)
            self.error = try c.decodeIfPresent(RPCErrorPayload.self, forKey: .error)
            self.windowId = try c.decodeIfPresent(Int.self, forKey: .windowId)
            self.restricted = try c.decodeIfPresent(Bool.self, forKey: .restricted)
            self.createdTab = try c.decodeIfPresent(Bool.self, forKey: .createdTab)
            self.closedTabs = try c.decodeIfPresent([OwnedTabOutcome].self, forKey: .closedTabs)
            self.keptTabs = try c.decodeIfPresent([OwnedTabOutcome].self, forKey: .keptTabs)
            self.deferredMutationsForRule = try c.decodeIfPresent(String.self, forKey: .deferredMutationsForRule)
            if let topLevel = try? c.decodeIfPresent([BrowserAXWireNode].self, forKey: .axNodes) {
                self.axNodes = topLevel
            } else if let fromSnapshot = (try? c.decodeIfPresent(SnapshotAXNodesEnvelope.self, forKey: .snapshot))?.axNodes {
                self.axNodes = fromSnapshot
            } else if let fromActionObs = (try? c.decodeIfPresent(ActionResultAXNodesEnvelope.self, forKey: .actionResult))?.observation?.axNodes {
                self.axNodes = fromActionObs
            } else {
                self.axNodes = nil
            }
        }
    }

    struct WireExtractResult: Decodable, Sendable {
        let mode: String
        let tabId: Int?
        let url: String?
        let title: String?
        let latencyMs: Double
        let tablesMarkdown: String?
        let rowCount: Int?
        let columnCount: Int?
        let scannedHorizontalSteps: Int?
        let text: String?
        let jsonResult: String?
        let downloads: [WireDownloadItem]?

        var isDownloads: Bool { mode.lowercased() == "downloads" }

        func publicResult(rules: TargetRules) -> BrowserExtractResult {
            if isDownloads {
                let visible = (downloads ?? []).filter {
                    ChromeExtensionBridge.targetRulesPermitDownload(urls: [$0.url, $0.originalUrl, $0.referrer], rules: rules)
                }
                return BrowserExtractResult(mode: mode, latencyMs: latencyMs, downloads: visible.map(\.publicInfo))
            }
            return BrowserExtractResult(
                mode: mode, tabId: tabId, url: url, title: title, latencyMs: latencyMs,
                tablesMarkdown: tablesMarkdown, rowCount: rowCount, columnCount: columnCount,
                scannedHorizontalSteps: scannedHorizontalSteps, text: text, jsonResult: jsonResult
            )
        }
    }

    struct WireDownloadItem: Decodable, Sendable {
        let id: Int
        let filename: String
        let url: String?
        let originalUrl: String?
        let referrer: String?
        let state: String
        let bytesReceived: Int?
        let totalBytes: Int?
        let mime: String?
        let startTime: String?
        let error: String?

        var publicInfo: BrowserDownloadInfo {
            BrowserDownloadInfo(
                id: id,
                filename: filename,
                url: TargetRules.sanitizeDownloadURL(url ?? originalUrl),
                state: state,
                bytesReceived: bytesReceived.flatMap { $0 >= 0 ? $0 : nil },
                totalBytes: totalBytes.flatMap { $0 >= 0 ? $0 : nil },
                mime: mime,
                startTime: startTime,
                error: error
            )
        }
    }

    struct PairingRequiredWireMessage: Encodable {
        let type = "pairing_required"
    }

    struct ChallengeWireMessage: Encodable {
        let type = "challenge"
        let serverNonce: String
        let serverProof: String
    }

    struct ReadyWireMessage: Encodable {
        let type = "ready"
        /// Omitted when nil. What the app knows about this extension, for the extension popup.
        var extensionStatus: ReadyExtensionStatus? = nil
        var ownedTabIds: [Int]? = nil
        /// The browser the app takes the extension to run in, for its native-fallback hints. Older extensions ignore it.
        var browserName: String? = nil
        var browserBundleId: String? = nil
        /// Compact site rules for extension-side 1-turn `open` redirect gating. Older extensions ignore it.
        var siteRules: WireSiteRules? = nil
    }

    struct SyncOwnedTabsWireMessage: Encodable {
        let type = "sync_owned_tabs"
        let tabIds: [Int]
    }

    struct ReadyExtensionStatus: Encodable {
        let source: String
        let bundledVersion: String?
        let outdated: Bool?
        let reloadable: Bool
        let note: String?
    }

    struct ReloadExtensionWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "reload_extension"
    }

    struct AuthFailedWireMessage: Encodable {
        let type = "auth_failed"
        let reason: String
    }

    struct CancelWireMessage: Encodable {
        let type = "cancel"
        let tabId: Int?
        let requestId: String?

        init(tabId: Int?, requestId: String? = nil) {
            self.tabId = tabId
            self.requestId = requestId
        }

        private enum CodingKeys: String, CodingKey {
            case type
            case tabId
            case requestId
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
            if let tabId {
                try container.encode(tabId, forKey: .tabId)
            } else {
                try container.encodeNil(forKey: .tabId)
            }
            if let requestId {
                try container.encode(requestId, forKey: .requestId)
            }
        }
    }

    struct CloseOwnedTabsWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "close_owned_tabs"
        let keepTabIds: [Int]
        /// Close only these (the finished task's own tabs). Omitted: every owned tab not kept, as before.
        let closeTabIds: [Int]?
        let releaseTabIds: [Int]?
    }

    struct TabsWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "tabs"
        let query: String?
    }

    struct OpenWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "open"
        let url: String
        let tabId: Int?
        let newTab: Bool
        let taskGroup: BrowserTaskGroup?
        let workTab: TaskTabRegistry.WorkTab?
        let stream: Bool
        /// Omitted when nil. With `tabId` and an empty `url`, the extension only activates the tab.
        let activate: Bool?
        /// Omitted when nil. Opens the URL in a new unfocused Chrome window owned by UseMac.
        let newWindow: Bool?
        /// Omitted when nil. Inline steps to run immediately after page load.
        let steps: [ActionStep]?
        /// Omitted when nil. Automatically dismiss high-confidence cookie/consent overlays after load.
        let autoDismissOverlays: Bool?
        let returnDiffOnly: Bool?
        let observationMode: ObservationMode?
        let dialogAction: String?
        let dialogPromptText: String?
        let emulation: BrowserEmulationParams?
        let deferSettle: Bool?
        let captureSemanticTargets: Bool?
        let includeOffscreen: Bool?
    }

    struct ObserveWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "observe"
        let tabId: Int?
        let maxElements: Int?
        let includeText: Bool
        let includeTables: Bool
        let includeScreenshot: Bool
        let filter: ElementFilter?
        let viewportWidth: Int?
        let viewportHeight: Int?
        let deviceScaleFactor: Double?
        let preferCdpAx: Bool?
        let includeOffscreen: Bool?
    }

    struct ExtractWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "extract"
        let tabId: Int?
        let mode: String
        let selector: String?
        let expression: String?
        let scanHorizontal: Bool
        let scanVertical: Bool?
        let urlFilter: String?
        let frameIndex: Int?
        let maxChars: Int
        let level: String?
    }

    struct ScreenshotWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "screenshot"
        let tabId: Int?
        let selector: String?
        let elementId: String?
        let fullPage: Bool
        let viewportWidth: Int?
        let viewportHeight: Int?
        let deviceScaleFactor: Double?
        let quality: Int
    }

    struct ActWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "act"
        let tabId: Int?
        let steps: [ActionStep]
        let stopOnError: Bool
        let returnObservation: Bool
        let returnDiffOnly: Bool
        let includeScreenshot: Bool
        let observationMode: ObservationMode?
        let maxElements: Int?
        let includeText: Bool?
        let includeTables: Bool?
        let dialogAction: String?
        let dialogPromptText: String?
        let emulation: BrowserEmulationParams?
        let deferSettle: Bool?
        let captureSemanticTargets: Bool?
        let includeOffscreen: Bool?
    }

    struct StopStreamWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "stop_stream"
        let tabId: Int?
    }

    struct FocusTabWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "focus_tab"
        let tabId: Int?
    }

    /// Fire-and-forget: UseMac put the user's app back in front, so the extension puts back the tabs that a page
    /// switched on the way (Extension/background/focus-guard.js). It sends no response.
    struct FocusGuardRestoreWireCommand: Encodable {
        let type = "request"
        let id: String
        let command = "focus_guard_restore"
    }

    struct PongWireMessage: Encodable {
        let type = "pong"
    }
}
