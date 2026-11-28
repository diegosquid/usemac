import AppKit
import UseMacEngine
import UseMacProtocol

enum ChromeRecorderUIState: Equatable {
    case idle
    case recording(recorderId: String, generation: UInt64, tabId: Int, profile: String?, tabTitle: String,
                   events: [ChromeRecordedEvent])

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var stepCount: Int {
        if case .recording(_, _, _, _, _, let events) = self { return events.count }
        return 0
    }
}

struct SkillDraftPresentation: Identifiable {
    let id = UUID()
    let drafts: [SkillDraft]
    var originalName: String?
}

struct SkillBrowserTab: Identifiable, Hashable {
    let profile: String
    let instanceId: String
    let tab: BrowserTabInfo

    var id: String { "\(instanceId):\(tab.tabId)" }
    var label: String { "\(Self.displayTitle(tab.title)) · \(profile)" }

    static func displayTitle(_ title: String) -> String {
        if title.isEmpty { return String(localized: "Untitled tab") }
        return title
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct SkillUIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension SkillRecord {
    var uiTarget: String {
        if let target, !target.isEmpty { return target }
        // Mirror skill_run's target inference for records saved before target was explicit.
        if urlPattern?.isEmpty == false { return "browser" }
        if app?.isEmpty == false { return "native" }
        return steps.contains { $0.selector != nil || $0.action == .openURL || $0.action == .navigate }
            ? "browser" : "native"
    }

    var uiParameterNames: [String] {
        var seen = Set<String>()
        return ((params ?? []) + SkillStore.extractParamNames(from: steps)).filter { seen.insert($0).inserted }
    }

    var editorDraft: SkillDraft {
        SkillDraft(name: name, description: description ?? "", target: uiTarget, app: app,
                   urlPattern: urlPattern, steps: steps, autoParameterizedCount: 0, sourceLabel: "Saved skill",
                   validation: SkillValidator.validate(name: name, target: uiTarget, steps: steps,
                                                      urlPattern: urlPattern, app: app, mode: .save))
    }
}

extension AppState {
    func hookSkillCallbacks() {
        engine.skillStore.onChanged = { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.refreshSkills() }
        }
        refreshSkills()

        engine.chromeBridge.onRecordedEvent = { [weak self] event in
            DispatchQueue.main.async { [weak self] in self?.appendRecordedEvent(event) }
        }
        engine.chromeBridge.onRecordingRevoked = { [weak self] id, generation, tabId, reason in
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      case .recording(id, generation, tabId, _, let title, let events) = self.chromeRecorderState else { return }
                self.clearChromeRecorder()
                if reason == "stopped_by_user" {
                    self.reviewRecording(title: title, events: events)
                } else {
                    self.chromeRecorderNotice = String(localized: "Recording ended before it could be saved (\(reason.replacingOccurrences(of: "_", with: " "))).")
                }
            }
        }
    }

    private func refreshSkills() {
        skills = engine.skillStore.list()
        corruptedSkillCount = engine.skillStore.corruptedRecordCount
    }

    func saveSkillDraft(_ params: SkillSaveParams) async -> Result<SkillRecord, Error> {
        let response = await engine.saveSkillFromUI(params)
        guard response.ok, let record = response.skills?.saved else {
            return .failure(SkillUIError(message: response.error?.message ?? String(localized: "The skill could not be saved.")))
        }
        return .success(record)
    }

    func deleteSkill(named name: String) async -> Result<Void, Error> {
        let response = await engine.deleteSkillFromUI(name: name)
        guard response.ok else {
            return .failure(SkillUIError(message: response.error?.message ?? String(localized: "The skill could not be deleted.")))
        }
        return .success(())
    }

    func runSkillFromControlCenter(name: String, params: [String: String], tabId: Int?, profile: String?, app: String?) async -> RPCResponse {
        let agent = "UseMac"
        let slice = HumanHandoffTiming.mcpWaitSliceMs
        var response = await engine.handle(RPCRequest(
            method: .skillRun,
            skillRun: SkillRunParams(name: name, params: params, app: app, profile: profile, tabId: tabId,
                                    returnObservation: false),
            taskStart: TaskStartParams(summary: "Skill: \(name)", agent: agent),
            taskComplete: TaskCompleteParams(summary: "Finished skill \(name)"),
            agent: agent,
            humanHandoff: HumanHandoffParams(waitSliceMs: slice)
        ))
        while let handoff = response.humanHandoff, handoff.status.isActive {
            response = await engine.handle(RPCRequest(
                method: .humanHandoff, agent: agent,
                humanHandoff: HumanHandoffParams(operation: .await, handoffId: handoff.handoffId, waitSliceMs: slice)
            ))
        }
        return response
    }

    func presentSkillDrafts(_ drafts: [SkillDraft], originalName: String? = nil) {
        guard !drafts.isEmpty else { return }
        let presentation = SkillDraftPresentation(drafts: drafts, originalName: originalName)
        if activeSkillDraft == nil {
            activeSkillDraft = presentation
        } else {
            queuedSkillDrafts.append(presentation)
        }
        onOpenControlCenterSection?(.skills)
    }

    func showNextSkillDraft() {
        guard activeSkillDraft == nil, !queuedSkillDrafts.isEmpty else { return }
        activeSkillDraft = queuedSkillDrafts.removeFirst()
    }

    func promoteHistorySession(_ session: AuditSession) {
        let traces = engine.sessionTraces.records(forAuditEntryIds: session.entryIds, taskId: session.taskId)
        if let draft = SkillDraftBuilder.fromSession(session, traces: traces) {
            presentSkillDrafts([draft])
        }
    }

    func openChromeRecorderPicker() {
        isChromeRecorderPickerPresented = true
        onOpenControlCenterSection?(.skills)
    }

    /// Query per authenticated profile so a tab ID is never routed through the bridge's default profile.
    func skillBrowserTabs(recording: Bool) async -> (tabs: [SkillBrowserTab], notice: String?) {
        let bridge = engine.chromeBridge
        let profiles = bridge.connectedProfiles()
        guard !profiles.isEmpty else { return ([], String(localized: "Connect the UseMac extension in Chrome to choose a tab.")) }
        let grouped = Dictionary(grouping: profiles) { $0.profileName.lowercased() }
        let uniqueProfiles = profiles.filter { grouped[$0.profileName.lowercased()]?.count == 1 }
        let eligibleProfiles = uniqueProfiles.filter {
            !recording || bridge.capabilities(forProfileQuery: $0.profileName)?.contains("recorder") == true
        }
        guard !eligibleProfiles.isEmpty else {
            return ([], uniqueProfiles.isEmpty
                    ? String(localized: "Chrome profiles have the same name. Disconnect the extra profile before choosing a tab.")
                    : String(localized: "Update and reload the UseMac Chrome extension to record a skill."))
        }

        var tabs: [SkillBrowserTab] = []
        var failure: String?
        for profile in eligibleProfiles {
            let name = profile.profileName
            guard let instance = bridge.sessionInstanceId(forProfileQuery: name, tabId: nil) else { continue }
            let response = await bridge.tabs(BrowserTabsParams(profile: name))
            guard response.ok, hasCurrentBrowserProfile(name, instanceId: instance) else {
                failure = response.error?.message ?? String(localized: "A Chrome profile disconnected. Refresh the tab list.")
                continue
            }
            tabs += (response.tabs ?? []).filter { $0.restricted != true }.map {
                SkillBrowserTab(profile: name, instanceId: instance, tab: $0)
            }
        }
        return (tabs, failure ?? (tabs.isEmpty ? String(localized: "No eligible tabs are open. Open an allowed website in Chrome.") : nil))
    }

    func hasCurrentBrowserProfile(_ profile: String, instanceId: String) -> Bool {
        let bridge = engine.chromeBridge
        return bridge.connectedProfiles().count { $0.profileName.caseInsensitiveCompare(profile) == .orderedSame } == 1
            && bridge.sessionInstanceId(forProfileQuery: profile, tabId: nil) == instanceId
    }

    func startChromeRecording(tabId: Int, profile: String?, tabTitle: String) async -> Bool {
        guard !isChangingChromeRecorder, !chromeRecorderState.isRecording else { return false }
        guard !engine.isKillSwitchTripped(), engine.currentStatus().policy != .paused else {
            chromeRecorderNotice = String(localized: "Resume UseMac before starting a recording.")
            return false
        }
        guard let profile, let instance = engine.chromeBridge.sessionInstanceId(forProfileQuery: profile, tabId: tabId),
              hasCurrentBrowserProfile(profile, instanceId: instance) else {
            chromeRecorderNotice = String(localized: "The selected Chrome profile is no longer available.")
            return false
        }

        isChangingChromeRecorder = true
        chromeRecorderNotice = nil
        chromeRecorderGeneration &+= 1
        let generation = chromeRecorderGeneration
        let id = UUID().uuidString
        // Keep the identity before the command returns: the first event may follow the ACK immediately.
        chromeRecorderState = .recording(recorderId: id, generation: generation, tabId: tabId,
                                         profile: profile, tabTitle: tabTitle, events: [])
        let result = await engine.chromeBridge.startRecording(recorderId: id, generation: generation,
                                                              tabId: tabId, profileQuery: profile)
        guard case .recording(id, generation, tabId, _, _, _) = chromeRecorderState else { return false }
        isChangingChromeRecorder = false
        guard result.ok else {
            clearChromeRecorder()
            chromeRecorderNotice = result.error ?? String(localized: "Chrome could not start recording.")
            return false
        }

        showHUD(manual: false)
        // Switch to the selected tab after the recording is armed.
        if hasCurrentBrowserProfile(profile, instanceId: instance) {
            _ = await engine.chromeBridge.focusTab(profileQuery: profile, tabId: tabId)
        }
        return true
    }

    func stopChromeRecording() async {
        guard !isChangingChromeRecorder,
              case .recording(let id, let generation, let tabId, let profile, let title, _) = chromeRecorderState else { return }
        isChangingChromeRecorder = true
        let stopped = await engine.chromeBridge.stopRecording(recorderId: id, profileQuery: profile)
        // Events queued before the ACK are delivered on the same main queue as revocations.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  case .recording(id, generation, tabId, _, _, let events) = self.chromeRecorderState else { return }
            self.clearChromeRecorder()
            if stopped {
                self.reviewRecording(title: title, events: events)
            } else {
                self.chromeRecorderNotice = String(localized: "Chrome could not finish the recording.")
            }
        }
    }

    func cancelChromeRecording() async {
        guard !isChangingChromeRecorder,
              case .recording(let id, _, _, let profile, _, _) = chromeRecorderState else { return }
        isChangingChromeRecorder = true
        await engine.chromeBridge.cancelRecording(recorderId: id, profileQuery: profile)
        guard case .recording(id, _, _, _, _, _) = chromeRecorderState else { return }
        clearChromeRecorder()
        chromeRecorderNotice = String(localized: "Recording discarded.")
    }

    func clearChromeRecorder() {
        isChangingChromeRecorder = false
        chromeRecorderState = .idle
    }

    private func appendRecordedEvent(_ event: ChromeRecordedEvent) {
        guard case .recording(event.recorderId, event.generation, event.tabId, let profile, let title, var events) = chromeRecorderState else { return }
        events.append(event)
        chromeRecorderState = .recording(recorderId: event.recorderId, generation: event.generation,
                                         tabId: event.tabId, profile: profile, tabTitle: title, events: events)
    }

    private func reviewRecording(title: String, events: [ChromeRecordedEvent]) {
        guard !events.isEmpty else {
            chromeRecorderNotice = String(localized: "No actions were recorded. Interact with the selected tab before stopping.")
            onOpenControlCenterSection?(.skills)
            return
        }
        chromeRecorderNotice = nil
        let draft = SkillDraftBuilder.fromRecordedEvents(events, suggestedName: title) {
            ActionStep(action: .waitForHuman, text: $0)
        }
        presentSkillDrafts([draft])
    }
}
