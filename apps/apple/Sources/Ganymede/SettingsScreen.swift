import SwiftUI
#if os(iOS)
import GameController

/// The iPad and iPhone app's one Settings screen (#210, #332): where
/// kernels run, the remotes and the SSH key, the agent, and, with a
/// hardware keyboard, the keyboard shortcuts. The page's own Settings and
/// Connect sheets are for the browser; in the app they open this screen.
/// Pushes `.agent` or `.shortcuts` (the navigation stack's path), and
/// Developer while General's switch for it is on (#698).
struct SettingsScreen: View {
    var page: PageModel
    let done: () -> Void
    /// The iPad's or iPhone's Settings › Help › API Reference (#1160, #1185):
    /// the sheet closes and the scene opens its reference — the iPad's tab or
    /// the iPhone's pushed screen.
    let openReference: () -> Void
    @Environment(AppModel.self) private var model
    @State private var hardwareKeyboard = GCKeyboard.coalesced != nil || UITestHarness.hardwareKeyboard
    /// General's "Show Developer Settings" (#698).
    @AppStorage(SettingsTab.developerKey, store: UITestHarness.defaults) private var developer = false

    var body: some View {
        RemotesView {
            Section {
                NavigationLink(value: SettingsTab.appearance) {
                    Label("Appearance", systemImage: "textformat")
                }
                NavigationLink(value: SettingsTab.agent) {
                    Label("Agent", systemImage: "sparkles")
                }
                NavigationLink(value: SettingsTab.device) {
                    Label("Device", systemImage: "hand.raised")
                }
                if developer {
                    NavigationLink(value: SettingsTab.developer) {
                        Label("Developer", systemImage: "hammer")
                    }
                }
            }
            CrashReportsSettings()
            SpotlightSettingsSection()
            // The folders `ganymede://open` links may read (#640), and the
            // notebooks Shortcuts may run without asking (#1002).
            Section {
                NavigationLink {
                    LinkFoldersSettings()
                } label: {
                    Label("Link Folders", systemImage: "link")
                }
                NavigationLink {
                    ShortcutRunPermissionsSettings()
                } label: {
                    Label("Shortcuts Permissions", systemImage: "play.rectangle")
                }
            } footer: {
                Text("The folders links from other apps may open notebooks in, and the notebooks Shortcuts may run without asking.")
            }
            if hardwareKeyboard {
                Section {
                    NavigationLink(value: SettingsTab.shortcuts) {
                        Label("Keyboard Shortcuts", systemImage: "keyboard")
                    }
                    .accessibilityIdentifier("settings-keyboard-shortcuts")
                } footer: {
                    Text("Lists the notebook's shortcuts, and changes them.")
                }
            }
            ShowDeveloperSettingsSection()
            // The bundled offline API reference (#423) and online docs (#409).
            Section("Help") {
                Button {
                    openReference()
                } label: {
                    Label(APIReferenceResources.title, systemImage: "books.vertical")
                }
                .accessibilityIdentifier("settings-api-reference")
                ForEach(HelpLink.allCases, id: \.self) { link in
                    Link(destination: link.url) {
                        Label(link.title, systemImage: link.systemImage)
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: SettingsTab.self) { tab in
            switch tab {
            case .appearance:
                Form {
                    ThemeSettings()
                    CodeFontSettings()
                }
                .navigationTitle("Appearance")
                .navigationBarTitleDisplayMode(.inline)
            case .agent:
                AgentSettingsView(page: page)
            case .device:
                // What notebooks may use on this device (#383).
                DeviceSettings()
                    .navigationTitle("Device")
                    .navigationBarTitleDisplayMode(.inline)
            case .shortcuts:
                Group {
                    if let server = model.serverURL {
                        ShortcutsPane(server: server)
                    } else {
                        Text("Waiting for the server…").foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("Keyboard Shortcuts")
                .navigationBarTitleDisplayMode(.inline)
            case .developer:
                // The crash report tests (#698).
                DeveloperSettings()
                    .navigationBarTitleDisplayMode(.inline)
            default:
                EmptyView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: done)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in
            hardwareKeyboard = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in
            hardwareKeyboard = GCKeyboard.coalesced != nil
        }
    }
}

/// Settings › Shortcuts Permissions: the notebooks Shortcuts actions were
/// allowed to run with "Always Allow" (#1002), each revocable by swipe or Edit.
private struct ShortcutRunPermissionsSettings: View {
    private let permissions = URLRunPermissions.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            Section {
                if permissions.paths.isEmpty {
                    Text("No notebook may be run from a Shortcut without asking.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(permissions.paths, id: \.self) { key in
                        let entry = URLRunPermissions.parts(key)
                        VStack(alignment: .leading, spacing: 2) {
                            Text((entry.path as NSString).lastPathComponent)
                            Text(
                                [
                                    (entry.path as NSString).abbreviatingWithTildeInPath,
                                    entry.withParameters ? "With any parameters" : nil,
                                ]
                                .compactMap { $0 }
                                .joined(separator: " · ")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        let keys = offsets.map { permissions.paths[$0] }
                        for key in keys { permissions.revoke(key) }
                    }
                }
            } footer: {
                Text("A Shortcuts action that runs a notebook asks before it first runs one. Swipe a notebook to revoke Always Allow; a notebook changed outside Ganymede asks again automatically.")
            }
            if !permissions.paths.isEmpty {
                Section {
                    Button("Revoke All", role: .destructive) {
                        permissions.revokeAll()
                    }
                }
            }
        }
        .navigationTitle("Shortcuts Permissions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !permissions.paths.isEmpty {
                EditButton()
            }
        }
        .onAppear { permissions.pruneStale(accessing: .shared) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { permissions.pruneStale(accessing: .shared) }
        }
    }
}
#endif

/// The optional agent: on or off, the provider, model and key, and a
/// test. In the iPad and iPhone's Settings screen and the Mac's Settings
/// window (#332). The page keeps the settings and runs the test (`native-agent.ts`);
/// the key goes to the Keychain, where the page reads it.
struct AgentSettingsView: View {
    var page: PageModel
    var secrets: SecretStore = UITestHarness.secretStore(fallback: KeychainStore())

    @State private var panel: AgentPanel?
    /// Whether the person changed the settings, so loading them doesn't
    /// save them straight back.
    @State private var changed = false
    @State private var testRun: Task<Void, Never>?
    @State private var problem: String?
    @State private var key = ""
    @State private var models: [String] = []
    @State private var customModel = false
    /// True from when the app (not the person) takes Custom… away until the
    /// person is back in the Model ID field; its writes are ignored meanwhile
    /// (#1490).
    @State private var modelFieldWritesHeld = false
    @FocusState private var customModelFocused: Bool
    @State private var testing = false
    @State private var result: (ok: Bool, message: String)?
    @State private var savedKeys = false

    var body: some View {
        Group {
            if let panel {
                form(panel)
            } else if let problem {
                VStack(spacing: 8) {
                    Text("Couldn’t Load the Agent’s Settings").font(.headline)
                    Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding()
            } else if page.ready {
                ProgressView()
            } else {
                // No backend yet: the server didn't start, or a remote
                // can't be reached. The settings load once it connects.
                VStack(spacing: 8) {
                    ProgressView()
                    Text("The agent’s settings load once the notebook page has connected to its server.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            }
        }
        .navigationTitle("Agent")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: page.ready) { await load() }
        // Saved a moment after the last change, not on each keystroke.
        // Saves run in order on the page, so the last one wins.
        .task(id: panel) {
            guard changed, let panel,
                  (try? await Task.sleep(nanoseconds: 400_000_000)) != nil
            else { return }
            await save(panel)
        }
        .task(id: key) {
            guard (try? await Task.sleep(nanoseconds: 600_000_000)) != nil else { return }
            saveKey()
        }
        .onDisappear {
            saveKey()
            // Also on pushing Model: a cancelled test must not leave the
            // button at "Testing…".
            stopTest()
            // Leaving cancels the wait above: save what is there now.
            if changed, let panel { Task { @MainActor in await save(panel) } }
        }
    }

    private func form(_ panel: AgentPanel) -> some View {
        Form {
            Section {
                Toggle("Agent", isOn: binding(\.enabled))
            } footer: {
                Text("An assistant that can edit and run the notebook, with a model you choose. "
                    + "Nothing of it loads until it is on.")
            }
            if panel.enabled {
                modelSection(panel)
                Section {
                    SecureField(panel.current?.needsKey ?? true ? "API Key" : "API Key (optional)", text: $key)
                        .plainTextInput()
                        .onSubmit(saveKey)
                } header: {
                    Text("API Key")
                } footer: {
                    Text(panel.current?.needsKey ?? true
                        ? "Kept in the Keychain on this device."
                        : "Only if the server asks for one. Kept in the Keychain on this device.")
                }
                Section {
                    Button(testing ? "Testing…" : "Test") {
                        testRun?.cancel()
                        testRun = Task { @MainActor in await test(panel) }
                    }
                    .disabled(testing)
                    if let result {
                        Label(result.message, systemImage: result.ok ? "checkmark.circle" : "xmark.octagon")
                            .foregroundStyle(result.ok ? Color.green : Color.red)
                    }
                } footer: {
                    Text("Sends one short request to the model.")
                }
                approvalsSection(panel)
            } else if savedKeys {
                Section {
                    Button("Forget Saved Keys", role: .destructive, action: forgetKeys)
                } footer: {
                    Text("Turning the agent off keeps its keys until you forget them.")
                }
            }
        }
        .formStyle(.grouped)
        .task(id: panel.enabled ? panel.provider : nil) { await loadModels(panel) }
    }

    private func approvalsSection(_ panel: AgentPanel) -> some View {
        let currentMode = AgentApprovalMode(rawValue: panel.approvalMode) ?? .ask
        return Section {
            Picker("Approvals", selection: binding(\.approvalMode)) {
                ForEach(AgentApprovalMode.allCases) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            }
            if currentMode != .ask {
                Stepper(
                    "Pause after \(panel.maxAutoRuns) auto-runs",
                    value: binding(\.maxAutoRuns),
                    in: AgentPanel.maxAutoRunsRange
                )
            }
        } header: {
            Text("Approvals")
        } footer: {
            Text(
                currentMode.summary
                + " Safety valves pause on untrusted notebooks, 3 consecutive failures, the auto-run limit, and a best-effort destructive-command check on shell_run (auto-run kernel code and cells are not parsed). You can also switch modes per session in the Agent tab."
            )
        }
    }

    private func modelSection(_ panel: AgentPanel) -> some View {
        Section {
            Picker("Provider", selection: Binding(get: { panel.provider }, set: pick)) {
                ForEach(panel.providers) { Text($0.name).tag($0.id) }
            }
            if models.isEmpty {
                TextField(
                    "Model",
                    text: binding(\.model),
                    prompt: modelPrompt(for: panel)
                )
                .plainTextInput()
            } else {
                let choice = AgentModelChoice.selection(
                    model: panel.model,
                    known: models,
                    customSelected: customModel
                )
                Picker("Model", selection: modelPickerBinding()) {
                    Section {
                        ForEach(models, id: \.self) { id in
                            Text(id).tag(AgentModelChoice.known(id))
                        }
                    }
                    Section {
                        Text("Custom…").tag(AgentModelChoice.custom)
                    }
                }
                #if os(iOS)
                .pickerStyle(.navigationLink)
                #else
                .pickerStyle(.menu)
                #endif
                if choice == .custom {
                    TextField(
                        "Model ID",
                        text: customModelTextBinding(),
                        prompt: modelPrompt(for: panel)
                    )
                    .plainTextInput()
                    .focused($customModelFocused)
                    .onChange(of: customModelFocused, initial: true) { _, focused in
                        if focused { modelFieldWritesHeld = false }
                    }
                }
            }
            if panel.current?.needsBaseUrl ?? false {
                TextField(
                    "Server URL",
                    text: binding(\.baseUrl),
                    prompt: serverURLPrompt(for: panel)
                )
                .plainTextInput(url: true)
            }
        } header: {
            Text("Model")
        } footer: {
            if let footer = modelFooter(for: panel) {
                Text(footer)
            }
        }
    }

    private func customModelTextBinding() -> Binding<String> {
        Binding(
            get: { panel?.model ?? "" },
            set: { text in
                guard AgentModelChoice.acceptsFieldWrite(
                    text, model: panel?.model ?? "", held: modelFieldWritesHeld
                ) else { return }
                customModel = true
                panel?.model = text
                changed = true
                stopTest()
            }
        )
    }

    private func modelPickerBinding() -> Binding<AgentModelChoice> {
        Binding(
            get: {
                AgentModelChoice.selection(
                    model: panel?.model ?? "",
                    known: models,
                    customSelected: customModel
                )
            },
            set: { choice in
                switch choice {
                case .known(let id):
                    customModel = false
                    customModelFocused = false
                    modelFieldWritesHeld = true
                    if panel?.model != id {
                        panel?.model = id
                        changed = true
                        stopTest()
                    }
                case .custom:
                    modelFieldWritesHeld = false
                    customModel = true
                    Task { @MainActor in customModelFocused = true }
                }
            }
        )
    }

    private func modelPrompt(for panel: AgentPanel) -> Text? {
        if panel.provider == "openai-compatible" {
            return Text("e.g. anthropic/claude-sonnet-4")
        }
        if let fallback = panel.current?.defaultModel, !fallback.isEmpty {
            return Text(fallback)
        }
        return nil
    }

    private func serverURLPrompt(for panel: AgentPanel) -> Text {
        Text(panel.provider == "local" ? "http://localhost:11434/v1" : "https://openrouter.ai/api/v1")
    }

    private func modelFooter(for panel: AgentPanel) -> String? {
        switch panel.provider {
        case "openai-compatible":
            return "Any external OpenAI-compatible API, such as OpenRouter or Ollama Cloud."
        case "local":
            return "An OpenAI-compatible server on this machine or network, such as Ollama or LM Studio."
        default:
            return nil
        }
    }

    private func binding<T>(_ field: WritableKeyPath<AgentPanel, T>) -> Binding<T> {
        Binding(
            get: { panel![keyPath: field] },
            set: {
                panel?[keyPath: field] = $0
                changed = true
                stopTest()
                if field as AnyKeyPath == \AgentPanel.enabled, let panel {
                    savedKeys = hasSavedKeys(panel)
                    if !panel.enabled {
                        models = []
                        customModel = false
                        customModelFocused = false
                        modelFieldWritesHeld = true
                    }
                }
            }
        )
    }

    private func load() async {
        guard panel == nil else { return }
        guard page.ready else { return }
        do {
            guard let loaded = AgentPanel(body: try await page.call("agent-settings")) else {
                problem = "The notebook page answered with something else."
                return
            }
            key = secrets.get(AgentKeys.account(loaded.provider)) ?? ""
            savedKeys = hasSavedKeys(loaded)
            panel = loaded
        } catch {
            problem = error.localizedDescription
        }
    }

    private func pick(_ provider: String) {
        guard panel?.canPick(provider) == true else { return }
        // The key typed so far is the old provider's.
        saveKey()
        panel?.pick(provider)
        models = []
        customModel = false
        customModelFocused = false
        modelFieldWritesHeld = true
        changed = true
        key = secrets.get(AgentKeys.account(provider)) ?? ""
        stopTest()
    }

    private func save(_ panel: AgentPanel) async {
        do {
            _ = try await page.call("save-agent-settings", arg: panel.json())
        } catch {
            result = (false, "The settings weren’t saved: \(error.localizedDescription)")
        }
    }

    /// A change makes the last test's answer out of date.
    private func stopTest() {
        testRun?.cancel()
        testRun = nil
        testing = false
        result = nil
    }

    private func saveKey() {
        guard let panel else { return }
        let account = AgentKeys.account(panel.provider)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only when it changed: an empty field mustn't keep rewriting.
        guard trimmed != (secrets.get(account) ?? "") else { return }
        do {
            try secrets.set(account, trimmed)
            savedKeys = hasSavedKeys(panel)
        } catch {
            result = (false, "The key wasn’t saved: \(error.localizedDescription)")
        }
    }

    private func hasSavedKeys(_ panel: AgentPanel) -> Bool {
        panel.providers.contains { secrets.get(AgentKeys.account($0.id)) != nil }
    }

    private func forgetKeys() {
        guard let panel else { return }
        for provider in panel.providers {
            try? secrets.set(AgentKeys.account(provider.id), "")
        }
        key = ""
        savedKeys = hasSavedKeys(panel)
    }

    private func loadModels(_ panel: AgentPanel) async {
        guard panel.enabled else { return }
        let fetched = (try? await page.call("agent-models", arg: panel.provider)) as? [String] ?? []
        guard !Task.isCancelled, self.panel?.provider == panel.provider else { return }
        models = fetched
        customModel = AgentModelChoice.customSelectedAfterLoading(
            model: self.panel?.model ?? "",
            known: fetched,
            wasCustomSelected: customModel
        )
    }

    private func test(_ panel: AgentPanel) async {
        testing = true
        result = nil
        defer { if !Task.isCancelled { testing = false } }
        let answer: [String: Any]?
        do {
            answer = try await page.call("test-agent", arg: panel.json(key: key)) as? [String: Any]
        } catch {
            if !Task.isCancelled { result = (false, error.localizedDescription) }
            return
        }
        // A change since it started: its answer is for other settings.
        guard !Task.isCancelled else { return }
        result = (answer?["ok"] as? Bool ?? false, answer?["message"] as? String ?? "No answer.")
    }
}

private extension View {
    /// A field for names, keys and URLs: no capitals or corrections.
    func plainTextInput(url: Bool = false) -> some View {
        #if os(iOS)
        return self
            .keyboardType(url ? .URL : .default)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        return autocorrectionDisabled()
        #endif
    }
}
