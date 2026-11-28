import SwiftUI
import UseMacEngine
import UseMacProtocol

/// Control Center → Skills: saved skills, the Chrome recorder, and review of drafts before they are saved.
struct SkillsSectionView: View {
    @ObservedObject var appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    @State private var runningSkill: SkillRecord?
    @State private var pendingDelete: SkillRecord?
    @State private var listMessage: String?

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Skills")
                        .font(.system(size: 20, weight: .semibold))
                        .tracking(-0.4)
                    Text("Reusable step lists agents and you can run. Record one in Chrome or save one from History.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }

                recorderGroup

                if let presentation = appState.activeSkillDraft {
                    SkillDraftReviewView(appState: appState, presentation: presentation)
                        .id(presentation.id)
                }

                if let runningSkill {
                    SkillRunPanel(appState: appState, skill: runningSkill) { self.runningSkill = nil }
                        .id(runningSkill.name)
                }

                skillList
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(
            "Delete the skill “\(pendingDelete?.name ?? "")”?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { skill in
            Button("Delete", role: .destructive) {
                Task {
                    if case .failure(let error) = await appState.deleteSkill(named: skill.name) {
                        listMessage = error.localizedDescription
                    }
                }
            }
        } message: { _ in
            Text("It is removed from this Mac. Agents can no longer run it.")
        }
    }

    // MARK: Recorder

    @ViewBuilder
    private var recorderGroup: some View {
        SkillsCard {
            switch appState.chromeRecorderState {
            case .recording(_, _, _, let profile, let title, let events):
                HStack(spacing: 10) {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Recording “\(SkillBrowserTab.displayTitle(title))”")
                            .font(.system(size: 13, weight: .medium))
                        Text("\(events.count) steps\(profile.map { " · \($0)" } ?? ""). Typed text is never recorded.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Discard") { Task { await appState.cancelChromeRecording() } }
                    Button("Stop and Review") { Task { await appState.stopChromeRecording() } }
                        .keyboardShortcut(.defaultAction)
                }
                .disabled(appState.isChangingChromeRecorder)
            case .idle:
                if appState.isChromeRecorderPickerPresented {
                    ChromeRecorderPicker(appState: appState)
                } else {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Record a Chrome skill")
                                .font(.system(size: 13, weight: .medium))
                            Text("Pick a tab, do the task once, and review the steps before saving.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Record…") { appState.openChromeRecorderPicker() }
                    }
                }
            }
            if let notice = appState.chromeRecorderNotice {
                Text(notice)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: Saved skills

    private var skillList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Saved skills")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)

            if appState.corruptedSkillCount > 0 {
                Text("\(appState.corruptedSkillCount) saved skill file(s) could not be read and are hidden.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            }
            if let listMessage {
                Text(listMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            }

            if appState.skills.isEmpty {
                SkillsCard {
                    Text("No skills yet.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            } else {
                SkillsCard(spacing: 0) {
                    ForEach(Array(appState.skills.enumerated()), id: \.element.name) { index, skill in
                        if index > 0 { Divider().padding(.vertical, 8) }
                        skillRow(skill)
                    }
                }
            }
        }
    }

    private func skillRow(_ skill: SkillRecord) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: skill.uiTarget == "browser" ? "globe" : "macwindow")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(skill.name)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                if let description = skill.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text(rowDetail(skill))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Button("Run") { runningSkill = skill }
            Button("Edit") { appState.presentSkillDrafts([skill.editorDraft], originalName: skill.name) }
            Button(role: .destructive) { pendingDelete = skill } label: { Image(systemName: "trash") }
                .help("Delete skill")
        }
        .controlSize(.small)
    }

    private func rowDetail(_ skill: SkillRecord) -> String {
        let count = skill.steps.count
        var parts = [count == 1 ? String(localized: "1 step") : String(localized: "\(count) steps")]
        let params = skill.uiParameterNames
        if !params.isEmpty { parts.append(String(localized: "params: \(params.joined(separator: ", "))")) }
        if let app = skill.app, !app.isEmpty { parts.append(app) }
        if let pattern = skill.urlPattern, !pattern.isEmpty { parts.append(pattern) }
        parts.append(String(localized: "run \(skill.runCount)×"))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Recorder tab picker

private struct ChromeRecorderPicker: View {
    @ObservedObject var appState: AppState
    @State private var tabs: [SkillBrowserTab] = []
    @State private var selection: SkillBrowserTab?
    @State private var notice: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose the Chrome tab to record")
                .font(.system(size: 13, weight: .medium))
            if loading {
                ProgressView().controlSize(.small)
            } else if tabs.isEmpty {
                Text(notice ?? String(localized: "No eligible tabs are open."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            } else {
                Picker("Tab", selection: $selection) {
                    ForEach(tabs) { tab in
                        Text(tab.label).lineLimit(1).tag(Optional(tab))
                    }
                }
                .labelsHidden()
                if let notice {
                    Text(notice).font(.system(size: 11.5)).foregroundStyle(.orange)
                }
            }
            HStack {
                Button("Refresh") { Task { await load() } }
                Spacer()
                Button("Cancel") { appState.isChromeRecorderPickerPresented = false }
                Button("Start Recording") {
                    guard let tab = selection else { return }
                    Task {
                        if await appState.startChromeRecording(tabId: tab.tab.tabId, profile: tab.profile,
                                                               tabTitle: tab.tab.title) {
                            appState.isChromeRecorderPickerPresented = false
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil || appState.isChangingChromeRecorder)
            }
            .controlSize(.small)
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        let result = await appState.skillBrowserTabs(recording: true)
        tabs = result.tabs
        notice = result.notice
        if selection == nil || !tabs.contains(where: { $0 == selection }) {
            selection = tabs.first { $0.tab.active } ?? tabs.first
        }
        loading = false
    }
}

// MARK: - Draft review

private struct SkillDraftReviewView: View {
    @ObservedObject var appState: AppState
    let presentation: SkillDraftPresentation

    @State private var index = 0
    @State private var name = ""
    @State private var description = ""
    @State private var urlPattern = ""
    @State private var error: String?
    @State private var saving = false

    private var draft: SkillDraft { presentation.drafts[min(index, presentation.drafts.count - 1)] }

    var body: some View {
        SkillsCard {
            HStack {
                Text(presentation.originalName == nil ? "Review new skill" : "Edit skill")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(Self.localizedSource(draft.sourceLabel))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if presentation.drafts.count > 1 {
                    Text("\(index + 1) of \(presentation.drafts.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Name").foregroundStyle(.secondary)
                    TextField("my-skill", text: $name).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Description").foregroundStyle(.secondary)
                    TextField("What it does", text: $description).textFieldStyle(.roundedBorder)
                }
                if draft.target == "browser" {
                    GridRow {
                        Text("URL pattern").foregroundStyle(.secondary)
                        TextField("https://example.com/*", text: $urlPattern).textFieldStyle(.roundedBorder)
                    }
                }
            }
            .font(.system(size: 12))

            if draft.autoParameterizedCount > 0 {
                Text("\(draft.autoParameterizedCount) value(s) were turned into {{parameters}}.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(draft.steps.enumerated()), id: \.offset) { offset, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(offset + 1)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .frame(width: 20, alignment: .trailing)
                        Text(SkillStepFormatter.describe(step))
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(2)
                    }
                    ForEach(Array(issues(forStep: offset).enumerated()), id: \.offset) { _, issue in
                        issueLine(issue).padding(.leading, 28)
                    }
                }
            }

            ForEach(Array(issues(forStep: nil).enumerated()), id: \.offset) { _, issue in
                issueLine(issue)
            }
            ForEach(draft.validation.sensitiveSummaries, id: \.self) { summary in
                Label(summary, systemImage: "lock")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            }
            if let error {
                Text(error).font(.system(size: 11.5)).foregroundStyle(.red)
            }

            HStack {
                Button("Discard") { finish() }
                Spacer()
                Button("Save Skill") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty || !draft.validation.isValid)
            }
            .controlSize(.small)
        }
        .onAppear(perform: loadFields)
        .onChange(of: index) { loadFields() }
    }

    /// The engine names where a draft came from in English (agents read it too); the app shows it translated.
    static func localizedSource(_ label: String) -> String {
        switch label {
        case "Chrome recording": return String(localized: "Chrome recording")
        case "History session": return String(localized: "History session")
        case "Imported file": return String(localized: "Imported file")
        case "Saved skill": return String(localized: "Saved skill")
        default: return label
        }
    }

    private func issues(forStep step: Int?) -> [SkillValidationIssue] {
        draft.validation.issues.filter { $0.stepIndex == step }
    }

    private func issueLine(_ issue: SkillValidationIssue) -> some View {
        Label(issue.message, systemImage: issue.severity == .error ? "xmark.octagon" : "exclamationmark.triangle")
            .font(.system(size: 11.5))
            .foregroundStyle(issue.severity == .error ? .red : .orange)
    }

    private func loadFields() {
        name = draft.name
        description = draft.description
        urlPattern = draft.urlPattern ?? ""
        error = nil
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let params = SkillSaveParams(
            name: trimmedName,
            description: description.isEmpty ? nil : description,
            target: draft.target,
            app: draft.app,
            urlPattern: draft.target == "browser" && !urlPattern.isEmpty ? urlPattern : nil,
            params: nil,
            steps: draft.steps
        )
        switch await appState.saveSkillDraft(params) {
        case .failure(let failure):
            error = failure.localizedDescription
        case .success:
            if let original = presentation.originalName, original != trimmedName {
                _ = await appState.deleteSkill(named: original)
            }
            finish()
        }
    }

    private func finish() {
        if index + 1 < presentation.drafts.count {
            index += 1
            return
        }
        appState.activeSkillDraft = nil
        appState.showNextSkillDraft()
    }
}

// MARK: - Run

private struct SkillRunPanel: View {
    @ObservedObject var appState: AppState
    let skill: SkillRecord
    let onClose: () -> Void

    @State private var values: [String: String] = [:]
    @State private var tabs: [SkillBrowserTab] = []
    @State private var tab: SkillBrowserTab?
    @State private var notice: String?
    @State private var running = false
    @State private var result: String?
    @State private var failed = false

    var body: some View {
        SkillsCard {
            HStack {
                Text("Run \(skill.name)")
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                Spacer()
                Button { onClose() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .disabled(running)
            }

            if !skill.uiParameterNames.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    ForEach(skill.uiParameterNames, id: \.self) { param in
                        GridRow {
                            Text(param).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                            TextField(param, text: Binding(get: { values[param, default: ""] },
                                                           set: { values[param] = $0 }))
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                }
            }

            if skill.uiTarget == "browser" {
                if tabs.isEmpty {
                    Text(notice ?? String(localized: "Loading Chrome tabs…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Tab", selection: $tab) {
                        ForEach(tabs) { Text($0.label).lineLimit(1).tag(Optional($0)) }
                    }
                }
            }

            if let result {
                Text(result)
                    .font(.system(size: 11.5))
                    .foregroundStyle(failed ? .red : .green)
                    .textSelection(.enabled)
            }

            HStack {
                Spacer()
                if running { ProgressView().controlSize(.small) }
                Button("Run") { Task { await run() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(running || (skill.uiTarget == "browser" && tab == nil))
            }
            .controlSize(.small)
        }
        .task {
            guard skill.uiTarget == "browser" else { return }
            let loaded = await appState.skillBrowserTabs(recording: false)
            tabs = loaded.tabs
            notice = loaded.notice
            tab = tabs.first { $0.tab.active } ?? tabs.first
        }
    }

    private func run() async {
        running = true
        result = nil
        defer { running = false }
        let response = await appState.runSkillFromControlCenter(
            name: skill.name, params: values, tabId: tab?.tab.tabId, profile: tab?.profile,
            app: skill.uiTarget == "native" ? skill.app : nil
        )
        failed = !response.ok
        result = response.ok ? String(localized: "Finished.")
            : (response.error?.message ?? String(localized: "The skill did not finish."))
    }
}

// MARK: - Shared bits

private struct SkillsCard<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(UseMacTheme.surface(colorScheme), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(UseMacTheme.hairline(colorScheme)))
    }
}

enum SkillStepFormatter {
    static func describe(_ step: ActionStep) -> String {
        var parts = [step.action.rawValue]
        if let selector = step.selector { parts.append(selector) }
        if let url = step.url { parts.append(url) }
        if let key = step.key {
            parts.append(((step.modifiers ?? []) + [key]).joined(separator: "+"))
        }
        if let text = step.text { parts.append("“\(text)”") }
        return parts.joined(separator: " ")
    }
}
