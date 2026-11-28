import Foundation
import UseMacProtocol
import Network

extension ChromeExtensionBridge {
    // MARK: - Tab Control (the tab indicator)

    // The extension draws a blue border and a pill on a Chrome tab an agent controls while the user can see it (#27).
    // The daemon tells it when that control stops or ends (`tab_control`); the pill's Stop button comes back as
    // `stop_requested`. See docs/BRIDGE-PROTOCOL.md.

    private struct TabControlWireMessage: Encodable {
        let type = "tab_control"
        let state: String
        let keepTabIds: [Int]?

        private enum CodingKeys: String, CodingKey {
            case type
            case state
            case keepTabIds
        }
    }

    struct StopRequestedPayload: Decodable {
        let tabId: Int?
    }

    /// The user pressed Stop in the pill on a controlled tab. The app handles it like its emergency stop (⌘⇧⎋).
    public var onUserStopRequested: (@Sendable (_ profileName: String, _ tabId: Int?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onUserStopRequested
        }
        set {
            lock.lock()
            _onUserStopRequested = newValue
            lock.unlock()
        }
    }

    /// The kill switch or Pause stopped the agent: every controlled tab's pill says "Stopped" for a few seconds.
    public func sendTabControlStopped() {
        broadcastTabControl(TabControlWireMessage(state: "stopped", keepTabIds: nil))
    }

    /// A task completed: the indicator goes away on every tab except those other running tasks still own.
    public func sendTabControlEnded(keepTabIds: [Int]) {
        broadcastTabControl(TabControlWireMessage(state: "ended", keepTabIds: Array(Set(keepTabIds)).sorted()))
    }

    private func broadcastTabControl(_ message: TabControlWireMessage) {
        lock.lock()
        let targets = readySessionsLocked().map(\.connection)
        lock.unlock()
        for connection in targets {
            sendEncodable(message, on: connection)
        }
    }

    func handleStopRequested(_ payload: StopRequestedPayload?, sessionId: String) {
        lock.lock()
        guard let session = sessions[sessionId], session.isReady else {
            lock.unlock()
            return
        }
        let profileName = session.profileName
        let handler = _onUserStopRequested
        lock.unlock()
        handler?(profileName, payload?.tabId)
    }
}
