import SwiftUI

/// Settings: the remotes, and on the iPad and iPhone where kernels run
/// first (`KernelLocationSection`); the Mac's Settings has a Kernels tab
/// for that (#332).
struct RemotesView<Extra: View>: View {
    @Environment(AppModel.self) private var model
    /// Sections after these: the iPad and iPhone's Settings screen (#210).
    private let extra: Extra
    /// The remote being edited; a new one when it isn't in the list yet.
    @State private var editing: Remote?
    /// The remote waiting for the user to confirm its removal.
    @State private var removing: Remote?

    init(@ViewBuilder extra: () -> Extra) {
        self.extra = extra()
    }

    var body: some View {
        Form {
            #if os(iOS)
            KernelLocationSection()
            PyodideSettingsSection()
            InstalledKernelsSection()
            #endif
            Section {
                ForEach(model.remotes) { remote in
                    row(remote)
                }
                Button("Add Remote…") { editing = Remote() }
            } header: {
                Text("Remotes")
            } footer: {
                Text("A remote is a Jupyter or Ganymede server, for kernels and terminals, "
                    + "an SSH host, for terminals or an SSH tunnel to a machine's server, or both.")
            }
            #if os(iOS)
            SSHKeySection()
            #endif
            extra
        }
        .formStyle(.grouped)
        .task(id: remotesProbeKey) {
            guard editing == nil else { return }
            model.syncRemoteCapabilities(startProbing: true)
        }
        .sheet(item: $editing) { remote in
            RemoteEditor(remote: remote, isNew: model.remote(remote.id) == nil)
                .environment(model)
        }
        .confirmationDialog(
            "Remove \(removing?.title ?? "remote")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { remote in
            Button("Remove", role: .destructive) {
                Task { @MainActor in await model.requestDelete(remote: remote.id) }
            }
        } message: { remote in
            Text(remote.id == model.kernelRemoteID
                ? "Kernels run on this remote. They will move to this device, and running kernels are shut down."
                : remote.usesPassword
                ? "Its password is removed from the keychain."
                : "Its token is removed from the keychain.")
        }
        #if os(iOS)
        .modifier(SwitchSaveAlert(coordinator: model.kernelSwitchGuard, isEnabled: editing == nil))
        #endif
    }

    private var remotesProbeKey: String {
        let items = model.remotes.map { remote in
            let tunnelPort: Int
            if remote.usesSSHTunnel, case .connected(let port) = model.sshTunnels.status(for: remote.id) {
                tunnelPort = port
            } else {
                tunnelPort = 0
            }
            return "\(remote.id.uuidString)|\(remote.serverURL)|\(remote.signInKind.rawValue)|\(remote.usesSSHTunnel)|\(tunnelPort)"
        }
        let localServer = model.serverURL?.absoluteString ?? ""
        return items.joined(separator: "\n") + "|\(localServer)|\(editing == nil)"
    }

    private func row(_ remote: Remote) -> some View {
        let capabilities = model.probeTarget(for: remote.id).flatMap {
            model.remoteCapabilities.capabilities(for: remote.id, matching: $0)
        }
        let tunnelStatus = remote.usesSSHTunnel ? model.sshTunnels.status(for: remote.id) : nil
        return RemoteRow(
            remote: remote,
            summary: summary(remote),
            tunnelStatus: tunnelStatus,
            capabilities: capabilities,
            onRetryTunnel: { model.sshTunnels.retryNow(remoteID: remote.id) },
            onEdit: { editing = remote },
            onRemove: { removing = remote }
        )
    }

    private func summary(_ remote: Remote) -> String {
        var parts: [String] = []
        if remote.hasServer { parts.append(remote.serverURL) }
        if let ssh = remote.ssh {
            let user = ssh.user.isEmpty ? "" : "\(ssh.user)@"
            let port = ssh.port.map { ":\($0)" } ?? ""
            let tunnelSuffix = remote.usesSSHTunnel ? " (tunnel)" : ""
            parts.append("ssh \(user)\(ssh.host)\(port)\(tunnelSuffix)")
        }
        return parts.joined(separator: " · ")
    }
}

/// One remote row in Settings › Remotes, showing its detected server kind badge
/// and any capability limitation note (#706).
private struct RemoteRow: View {
    let remote: Remote
    let summary: String
    let tunnelStatus: SSHTunnelStatus?
    let capabilities: ServerCapabilities?
    let onRetryTunnel: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(remote.title)
                    if let badge = capabilities?.kindBadge {
                        ServerKindBadge(title: badge)
                    }
                }
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let tunnelStatus {
                    HStack(spacing: 6) {
                        Text(tunnelStatus.summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if case .reconnecting = tunnelStatus {
                            Button("Retry", action: onRetryTunnel)
                                .font(.caption2)
                                .buttonStyle(.borderless)
                        }
                    }
                }
                if let note = capabilities?.rowNote {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("remote-capability-note")
                }
            }
            Spacer()
            Button("Edit", action: onEdit)
                .buttonStyle(.borderless)
            #if os(macOS)
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove \(remote.title)")
            .help("Remove \(remote.title)")
            #endif
        }
        #if os(iOS)
        .swipeActions {
            Button("Remove", role: .destructive, action: onRemove)
        }
        #endif
    }
}

/// Compact capsule badge labeling a detected server kind ("Ganymede" or
/// "Jupyter Server") in Settings › Remotes (#706).
private struct ServerKindBadge: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("remote-server-kind-badge")
    }
}

/// Where kernels run: on this device (the Mac's kernelspecs, or TypeScript
/// kernels on iOS) or on one remote's server, which the in-process server
/// proxies (`gateway_url`).
struct KernelLocationSection: View {
    @Environment(AppModel.self) private var model
    /// The server's answer, and the remote it was fetched for: another
    /// remote's answer is not this one's (#832).
    private struct RemoteSpecs {
        var remote: UUID
        var specs: KernelSpecs
    }

    /// What the server says of the remote kernels run on (#832): the line
    /// under the picker while it isn't answering.
    @State private var loaded: RemoteSpecs?

    var body: some View {
        Section {
            Picker("Run kernels on", selection: kernels) {
                Text(Self.thisDevice).tag(UUID?.none)
                ForEach(model.remotes.filter(\.canRunKernels)) { remote in
                    Text(remote.title).tag(UUID?.some(remote.id))
                }
            }
            status
        } header: {
            Text("Where Kernels Run")
        } footer: {
            Text(Self.footer)
        }
        // A remote that goes down or comes back, as the server finds it.
        .task(id: "\(model.serverURL?.absoluteString ?? "")\n\(model.kernelRemoteID?.uuidString ?? "")") {
            await check()
        }
    }

    /// "workmbp isn't answering: …", under the picker (#832). Named as the
    /// remote is here, not as its server's URL names it, and shown only for
    /// the remote it was fetched for (which drops one fetched before a
    /// switch to this device), and only while the running server is that
    /// remote's (#854).
    @ViewBuilder
    private var status: some View {
        if let loaded, loaded.remote == model.kernelRemoteID,
           let line = Remote.notAnswering(in: loaded.specs, chosen: model.kernelRemote,
                                          served: model.servedKernels) {
            Text(line)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Asks for the kernelspecs, and with them the remote's status, every
    /// 15 seconds while a remote is chosen: the server retries it at the
    /// same pace.
    private func check() async {
        // The answer belongs to the remote chosen when it was asked for: a
        // switch to this device, or to another remote, drops the last one's.
        loaded = nil
        guard let remote = model.kernelRemoteID,
              let server = model.serverURL.flatMap(ServerEndpoint.init(serverURL:))
        else { return }
        while !Task.isCancelled {
            if let specs = try? await KernelSpecs.load(from: server) {
                loaded = RemoteSpecs(remote: remote, specs: specs)
            } else if loaded?.remote != remote {
                // A failed load says nothing of another remote.
                loaded = nil
            }
            try? await Task.sleep(for: .seconds(15))
        }
    }

    private var kernels: Binding<UUID?> {
        Binding(
            get: { model.kernelRemoteID },
            set: { next in
                Task { @MainActor in await model.requestUseForKernels(next) }
            }
        )
    }

    #if os(iOS)
    private static let thisDevice = "This device"
    private static let footer = "On this device, notebooks run in-app TypeScript and Python (Pyodide) kernels. "
        + "On a remote, notebooks stay here and their kernels run on its server, such as "
        + "`ganymede serve --ip 0.0.0.0` on your Mac. "
        + "Add remotes below. Running kernels are shut down when this changes."
    #else
    private static let thisDevice = "This Mac"
    private static let footer = "On this Mac, notebooks use the kernels installed here, along with in-app "
        + "TypeScript and Python (Pyodide) kernels. On a remote, notebooks stay here and their kernels run on its "
        + "server; add one in Remotes. Running kernels are shut down when this changes."
    #endif
}

/// Adds or edits one remote.
struct RemoteEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var forgotHostKey = false
    @State private var remote: Remote
    @State private var token = ""
    /// The Hub the Sign in with JupyterHub sheet is up for (#1271); nil when
    /// no sheet is. The sheet hangs off the form, not the button's row, so a
    /// row SwiftUI recycles can't dismiss it.
    @State private var hubSignInServer: HubServer?
    /// The token that sheet made and the server URL it was made for, for the
    /// caption under the field while both still stand.
    @State private var hubMintedToken: String?
    @State private var hubSignedInURL: String?
    /// What the secret below is: a token, or a standard Jupyter server's
    /// password (#706).
    @State private var signIn: Remote.SignIn
    /// What was typed under each kind in this edit, with the server it was
    /// typed for, kept while the picker switches kinds. Another server's is
    /// never shown (`SecretRefill`).
    @State private var typedSecrets: [Remote.SignIn: SecretRefill.Typed] = [:]
    @State private var useSSH: Bool
    @State private var ssh: Remote.SSH
    @State private var port = ""
    /// Connect this machine's Ganymede server over a local SSH tunnel (#707).
    @State private var viaSSHTunnel: Bool
    /// Start `ganymede serve` on the remote over SSH when none is running (#707).
    @State private var autoStartServer: Bool
    /// Run kernels on this remote's server once it is saved (#473).
    @State private var runsKernels: Bool
    /// Whether this machine's rooms get this Mac's account name (#842).
    @State private var sharesName: Bool
    /// Whether this machine's notebooks may use this device (#877).
    @State private var usesDevice: Bool
    /// Optional path relative to the server's root for the Files tab (#827).
    @State private var startFolder: String
    #if os(macOS)
    /// Other devices on the tailnet, to fill in the URL (ganymede#816).
    @State private var peers: [AppTailnet.Peer] = []
    /// The name the picker last filled in, so a second pick replaces it.
    @State private var pickedName: String?
    #endif
    /// Server URLs saved before, most recent first (#731).
    @State private var recentURLs = RecentHosts.load()
    @State private var saving = false
    /// On-demand capability probe state for the remote being edited (#706).
    @State private var probeTask: Task<Void, Never>?
    @State private var probedKey: RemoteProbeTarget.Key?
    @State private var probeState: RemoteCapabilityState?
    let isNew: Bool

    init(remote: Remote, isNew: Bool) {
        _remote = State(initialValue: remote)
        _signIn = State(initialValue: remote.signInKind)
        _useSSH = State(initialValue: remote.ssh != nil)
        _ssh = State(initialValue: remote.ssh ?? Remote.SSH(host: ""))
        _port = State(initialValue: remote.ssh?.port.map(String.init) ?? "")
        _viaSSHTunnel = State(initialValue: remote.usesSSHTunnel)
        _autoStartServer = State(initialValue: remote.sshTunnel?.autoStartServer ?? false)
        _runsKernels = State(initialValue: AppModel.shared.kernelRemoteID == remote.id)
        _sharesName = State(initialValue: remote.shares)
        _usesDevice = State(initialValue: remote.letsNotebooksUseDevice)
        _startFolder = State(initialValue: remote.resolvedStartFolder ?? "")
        self.isNew = isNew
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $remote.name, prompt: Text(edited.title))
                }
                Section {
                    TextField("URL", text: $remote.serverURL, prompt: Text(urlPrompt))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                    #if os(macOS)
                    if !peers.isEmpty {
                        Menu("Tailnet Device") {
                            ForEach(peers) { peer in
                                Button(peer.online ? peer.name : "\(peer.name) (offline)") {
                                    // Another server's token isn't for this one.
                                    token = RecentHosts.tokenAfterPicking(peer.serverURL, field: remote.serverURL, token: token)
                                    remote.serverURL = peer.serverURL
                                    if remote.name.trimmingCharacters(in: .whitespaces).isEmpty || remote.name == pickedName {
                                        remote.name = peer.name
                                        pickedName = peer.name
                                    }
                                }
                            }
                        }
                    }
                    #endif
                    let recent = RecentHosts.excluding(remote.serverURL, from: recentURLs)
                    if !recent.isEmpty {
                        Menu("Recent") {
                            ForEach(recent, id: \.self) { url in
                                Button(url) {
                                    // Another server's token isn't for this one.
                                    token = RecentHosts.tokenAfterPicking(url, field: remote.serverURL, token: token)
                                    remote.serverURL = url
                                }
                            }
                        }
                    }
                    if usesDirectServer {
                        Picker("Sign in with", selection: $signIn) {
                            Text("Token").tag(Remote.SignIn.token)
                            Text("Password").tag(Remote.SignIn.password)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("remote-sign-in-picker")
                    }
                    SecureField(secretLabel, text: $token)
                    if let hub = HubServer.signInTarget(
                        serverURL: remote.serverURL, usesDirectServer: usesDirectServer,
                        passwordSelected: passwordSelected) {
                        Button("Sign in with JupyterHub…") { hubSignInServer = hub }
                            .accessibilityIdentifier("remote-hub-sign-in")
                        if HubServer.showsSignedInCaption(
                            token: token, mintedToken: hubMintedToken, signedInURL: hubSignedInURL,
                            currentURL: remote.serverURL) {
                            Text("Signed in to \(hub.host): a new token is filled in. Save to keep it.")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("remote-hub-signed-in")
                        }
                    }
                    if hasDirectURL || (useSSH && viaSSHTunnel) {
                        LabeledContent("Start folder") {
                            TextField("Start folder", text: $startFolder, prompt: Text("Server root"))
                                .labelsHidden()
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .multilineTextAlignment(.trailing)
                                #endif
                        }
                        if !startFolderIsValid {
                            Text("Start folder can’t contain “.”, “..”, or “\\”.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        // A password isn't a gateway token: kernels run on a
                        // remote that takes a token (#706).
                        if hasDirectURL && !passwordSelected {
                            Toggle("Run kernels on this remote", isOn: $runsKernels)
                        }
                        Toggle("Show my name in this machine's notebooks", isOn: $sharesName)
                        Toggle("Let this machine's notebooks use this device", isOn: $usesDevice)
                            .accessibilityIdentifier("remote-use-device-toggle")
                        Text(deviceFooter)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Jupyter or Ganymede server")
                } footer: {
                    Text(serverFooter)
                }
                if hasDirectURL || (useSSH && viaSSHTunnel) {
                    RemoteCapabilitiesSection(
                        state: displayedProbeState,
                        canCheck: currentProbeTarget != nil,
                        waitingForTunnel: waitingForTunnel,
                        passwordUnsaved: passwordUnsaved,
                        passwordNotConnected: passwordNotConnected,
                        machineFailure: model.machineFailure(for: remote.id),
                        secretName: secretLabel.lowercased(),
                        onCheck: {
                            if let target = currentProbeTarget {
                                runProbe(for: target)
                            }
                        }
                    )
                }
                Section {
                    Toggle("Connect with SSH", isOn: $useSSH)
                    if useSSH {
                        TextField("Host", text: $ssh.host, prompt: Text(hostPrompt))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        if !ssh.host.trimmingCharacters(in: .whitespaces).isEmpty && !Remote.SSH.isValidHost(ssh.host) {
                            Text("Host can’t start with “-” or contain spaces or shell characters.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        TextField("User", text: $ssh.user, prompt: Text(userPrompt))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        if !Remote.SSH.isValidUser(ssh.user) {
                            Text("User can’t start with “-” or contain spaces or shell characters.")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        TextField("Port", text: $port, prompt: Text("22"))
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                        Toggle("Connect machine over SSH tunnel", isOn: $viaSSHTunnel)
                            .accessibilityIdentifier("remote-ssh-tunnel-toggle")
                        if viaSSHTunnel {
                            Toggle("Start ganymede serve if not running", isOn: $autoStartServer)
                                .accessibilityIdentifier("remote-ssh-autostart-toggle")
                        }
                    }
                    #if os(iOS)
                    if useSSH, !isNew, !forgotHostKey, model.hostKeys.key(for: remote.id) != nil {
                        Button("Forget Host Key", role: .destructive) {
                            model.hostKeys.forget(remote.id)
                            forgotHostKey = true
                            model.sshTunnels.retryNow(remoteID: remote.id)
                        }
                    }
                    #endif
                } header: {
                    Text("SSH")
                } footer: {
                    Text(sshFooter)
                }
            }
            .formStyle(.grouped)
            .sheet(item: $hubSignInServer) { hub in
                HubSignInView(server: hub) { minted in
                    token = minted
                    hubMintedToken = minted
                    hubSignedInURL = remote.serverURL
                    if let target = currentProbeTarget { runProbe(for: target) }
                }
            }
            .navigationTitle(isNew ? "Add Remote" : "Edit Remote")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save") {
                        saving = true
                        Task { @MainActor in
                            let saved = await save()
                            saving = false
                            if saved { dismiss() }
                        }
                    }
                    .disabled(saving || !edited.isValid || useSSH && (!portIsValid || !userIsValid))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #else
        .modifier(SwitchSaveAlert(coordinator: model.kernelSwitchGuard))
        #endif
        .onChange(of: signIn) { old, kind in
            // What was typed stays for its kind, so Token, Password and Token
            // again keeps the first. Otherwise the secret is the saved one's
            // only while the kind is: a token isn't the password, and the
            // other way round.
            typedSecrets[old] = SecretRefill.Typed(url: remote.serverURL, secret: token)
            let saved = isNew ? nil : model.remote(remote.id)
            token = SecretRefill.secret(
                saved: saved, savedSecret: saved.map { model.token(for: $0.id) } ?? "",
                currentURL: remote.serverURL, kind: kind, typed: typedSecrets)
        }
        .onAppear {
            token = isNew ? "" : model.token(for: remote.id)
            if !isNew, let target = currentProbeTarget {
                let existingState = model.remoteCapabilities.state(for: remote.id, matching: target)
                switch existingState {
                case .probing?:
                    break
                case .detected(let caps)? where caps.serverKind != .unknown:
                    break
                default:
                    runProbe(for: target)
                }
            }
        }
        .onDisappear {
            probeTask?.cancel()
            probeTask = nil
        }
        #if os(macOS)
        .task {
            peers = await AppTailnet.loadPeers()
        }
        #endif
    }

    /// Active endpoint to probe for the current editor state, or nil when
    /// no valid direct URL or connected saved SSH tunnel is available (#706).
    /// A password remote is probed through the app's own mount, which signs
    /// in, so only as it is saved.
    private var currentProbeTarget: RemoteProbeTarget? {
        if useSSH && viaSSHTunnel {
            guard !isNew,
                  let existing = model.remote(remote.id),
                  existing.usesSSHTunnel,
                  SSHTunnelConfig(remote: edited) == SSHTunnelConfig(remote: existing)
            else { return nil }
            return model.probeTarget(for: remote.id)
        }
        guard hasDirectURL else { return nil }
        if signIn == .password {
            return matchesSaved ? model.probeTarget(for: remote.id) : nil
        }
        guard let endpoint = ServerEndpoint(string: remote.serverURL, token: token) else { return nil }
        let fallback = matchesSaved ? model.localServer?.mounted(machine: remote.id.uuidString) : nil
        return RemoteProbeTarget(endpoint: endpoint, fallbackMounted: fallback)
    }

    /// Whether the form is a direct remote as it is saved: the same URL,
    /// sign-in kind and secret (#706).
    private var matchesSaved: Bool {
        let trimmedURL = remote.serverURL.trimmingCharacters(in: .whitespaces)
        return !isNew
            && model.remote(remote.id).map {
                !$0.usesSSHTunnel && $0.serverURL == trimmedURL && $0.signInKind == signIn
            } == true
            && token == model.token(for: remote.id)
    }

    /// A password remote that differs from the saved one: it can't be
    /// checked until it is saved (#706).
    private var passwordUnsaved: Bool {
        passwordSelected && currentProbeTarget == nil && !matchesSaved
    }

    /// A password remote as saved, with no connection to check through yet
    /// (the server is down, or the machine isn't mounted).
    private var passwordNotConnected: Bool {
        passwordSelected && currentProbeTarget == nil && matchesSaved
    }

    private var waitingForTunnel: Bool {
        useSSH && viaSSHTunnel && currentProbeTarget == nil
    }

    private var displayedProbeState: RemoteCapabilityState? {
        guard let target = currentProbeTarget else { return nil }
        if probedKey == target.key { return probeState }
        if !isNew {
            return model.remoteCapabilities.state(for: remote.id, matching: target)
        }
        return nil
    }

    private func runProbe(for target: RemoteProbeTarget) {
        probeTask?.cancel()
        probedKey = target.key
        probeState = .probing
        let remoteID = remote.id
        let isExisting = !isNew
        probeTask = Task { @MainActor in
            let caps = await ServerCapabilities.probe(
                endpoint: target.endpoint,
                fallbackMounted: target.fallbackMounted
            )
            guard !Task.isCancelled, probedKey == target.key else { return }
            probeState = .detected(caps)
            if isExisting, model.probeTarget(for: remoteID)?.key == target.key {
                model.remoteCapabilities.record(caps, for: remoteID, target: target)
            }
        }
    }

    /// Saves the remote and moves kernels to it, or back to this device,
    /// if the toggle changed where they run. Like Settings › Kernels, it
    /// saves any open dirty notebooks first if applying requires a restart.
    private func save() async -> Bool {
        let saved = edited
        let current = model.kernelRemoteID == saved.id
        let move = Remote.kernelMove(saved: saved, runsKernels: runsKernels, current: current)
        let apply: @MainActor () -> Void = {
            if move == .toDevice { model.useForKernels(nil) }
            model.save(saved, token: token)
            if let caps = probeState?.capabilities,
               let probed = probedKey,
               let savedTarget = model.probeTarget(for: saved.id),
               savedTarget.key == probed {
                model.remoteCapabilities.record(caps, for: saved.id, target: savedTarget)
            }
            if saved.hasServer { RecentHosts.record(saved.serverURL) }
            if move == .toRemote { model.useForKernels(saved.id) }
        }
        let willRestart = move != .none
            || model.wouldRestartSaving(saved, token: token)
        if willRestart {
            return await model.guardServerRestart(commit: apply)
        }
        apply()
        return true
    }

    /// iOS has no tailnet picker, so its placeholder shows the address to type.
    private var urlPrompt: String {
        #if os(macOS)
        "https://host:8888"
        #else
        "https://host.tailnet.ts.net/"
        #endif
    }

    /// What the device toggle means, under it (#877): handlers are made with
    /// a window's page, and a read of the clipboard always asks.
    private var deviceFooter: String {
        "Applies to this machine's windows opened after the change. A notebook asking for your "
            + "clipboard always asks first."
    }

    private var serverFooter: String {
        #if os(macOS)
        let words = "Optional. Used for kernels and terminals. Choose where kernels run here, from the foot of a "
            + "window's sidebar, or from the Kernel menu. Running kernels are shut down when it changes. "
            + "A Ganymede server that lets you in by your tailnet login needs no token."
        #else
        let words = "Optional. Used for kernels and terminals. Choose where kernels run here, above, or from a "
            + "notebook's More menu. Running kernels are shut down when it changes. "
            + "A Ganymede server that lets you in by your tailnet login needs no token. "
            + "On your tailnet, enter the device's address, like https://name.tailnet.ts.net/, "
            + "with the Tailscale app connected; the full name is in the Tailscale app. "
            + "A Mac shares Ganymede there when Share on my tailnet is on in Settings › General › "
            + "Tailnet and your Tailscale login is listed."
        #endif
        guard hasDirectURL || (useSSH && viaSSHTunnel) else { return words }
        let startNote = (signInFooter.isEmpty ? "" : " " + signInFooter)
            + " Start folder is a path relative to the server’s root; leave it empty for the root."
        // The name setting's words, under its toggle (#842).
        #if os(macOS)
        return words + startNote + " "
            + "With Show my name on, your Mac account's name goes to that machine's notebooks, "
            + "so its agents and other people there see who edited; off, they see \"a person\". "
            + "A machine that lets you in by your tailnet login shows that login either way."
        #else
        return words + startNote + " "
            + "An iPad or iPhone sends no name, so Show my name has no effect here."
        #endif
    }

    /// Whether the secret is for a URL the app signs in to itself: a URL
    /// remote that isn't connected over an SSH tunnel, whose token is read
    /// over SSH (#706).
    private var usesDirectServer: Bool {
        hasDirectURL && !(useSSH && viaSSHTunnel)
    }

    /// Whether the form signs in with a password: only a remote the app
    /// signs in to itself has the choice, so one switched to an SSH tunnel
    /// takes a token again.
    private var passwordSelected: Bool { usesDirectServer && signIn == .password }

    private var secretLabel: String { passwordSelected ? "Password" : "Token" }

    /// What the secret is, under it (#706). Compact: iPad and iPhone share it.
    private var signInFooter: String {
        guard usesDirectServer else { return "" }
        if passwordSelected {
            return "For a standard Jupyter server that uses a password. The password stays in the keychain "
                + "and the app's own server signs in, so pages never see it."
        }
        return "A JupyterHub server works with its https://hub.example/user/<name>/ URL: sign in with "
            + "JupyterHub, or paste an API token from the Hub's Token page."
    }

    private var hasDirectURL: Bool {
        !remote.serverURL.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var hostPrompt: String {
        #if os(macOS)
        "Host name or ~/.ssh/config alias"
        #else
        "Host name"
        #endif
    }

    private var userPrompt: String {
        #if os(macOS)
        "Default"
        #else
        "Required"
        #endif
    }

    /// iOS has no ssh-config or local user name to fall back on.
    private var userIsValid: Bool {
        #if os(iOS)
        !ssh.user.trimmingCharacters(in: .whitespaces).isEmpty
        #else
        true
        #endif
    }

    private var sshFooter: String {
        #if os(macOS)
        if useSSH && viaSSHTunnel {
            return "Opens a local 127.0.0.1 SSH port forward to the remote’s loopback ganymede serve, "
                + "reading its port and token automatically over SSH. Uses this Mac's ssh, its config and keys."
        }
        return "Optional. Used for terminals or an SSH tunnel to a machine's Ganymede server, with this Mac's ssh, its config and keys."
        #else
        if useSSH && viaSSHTunnel {
            return "Opens a local 127.0.0.1 SSH port forward to the remote’s loopback ganymede serve while the app is active, "
                + "reading its port and token automatically over SSH. Signs in with the app's SSH key (or Tailscale SSH); "
                + "the host key is trusted the first time and checked after that."
        }
        return "Optional. Used for terminals or an SSH tunnel to a machine's Ganymede server, signing in with the app's SSH key. "
            + "The host key is trusted the first time and checked after that."
        #endif
    }

    private var portIsValid: Bool {
        port.trimmingCharacters(in: .whitespaces).isEmpty || Int(port.trimmingCharacters(in: .whitespaces)) != nil
    }

    private var startFolderIsValid: Bool {
        Remote.isValidStartFolder(startFolder)
    }

    /// The remote as it would be saved.
    private var edited: Remote {
        var result = remote
        if useSSH {
            var value = ssh
            value.host = value.host.trimmingCharacters(in: .whitespaces)
            value.user = value.user.trimmingCharacters(in: .whitespaces)
            value.port = Int(port.trimmingCharacters(in: .whitespaces))
            result.ssh = value
            result.sshTunnel = viaSSHTunnel ? Remote.SSHTunnel(autoStartServer: autoStartServer) : nil
        } else {
            result.ssh = nil
            result.sshTunnel = nil
        }
        // A token stays nil, as a remote saved by an older build is. The
        // choice is kept while an SSH tunnel is on, so turning it off again
        // finds it; `usesPassword` ignores it for a tunnel (#706).
        result.signIn = Remote.signInSetting(signIn)
        // On stays nil, as a remote saved by an older build is (#842).
        result.sharesName = Remote.sharesNameSetting(sharesName)
        // Off stays nil, as a remote saved by an older build is, which means
        // off too (#877).
        result.usesDevice = Remote.usesDeviceSetting(usesDevice)
        if !result.hasMachine {
            result.startFolder = nil
        } else if startFolderIsValid {
            result.startFolder = Remote.startFolderSetting(startFolder)
        } else {
            result.startFolder = startFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
}

/// Detected server kind and capability rows inside `RemoteEditor` (#706).
private struct RemoteCapabilitiesSection: View {
    let state: RemoteCapabilityState?
    let canCheck: Bool
    let waitingForTunnel: Bool
    /// A password remote can only be checked as saved (#706).
    let passwordUnsaved: Bool
    /// A saved password remote with nothing to check through yet (#706).
    let passwordNotConnected: Bool
    /// Why the app's own connection to this machine failed, if it did
    /// (`AppModel.machineFailure(for:)`, #1277).
    let machineFailure: String?
    /// What the secret is called in the notes: "token" or "password".
    let secretName: String
    let onCheck: () -> Void

    var body: some View {
        Section {
            serverRow
            if let caps = state?.capabilities {
                ForEach(caps.detailRows) { item in
                    LabeledContent(item.title, value: item.value)
                        .accessibilityIdentifier("remote-capability-\(item.id)")
                }
            }
            if let note = footerNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-capabilities-note")
            }
            if canCheck {
                Button(checkButtonTitle, action: onCheck)
                    .disabled(state == .probing)
                    .accessibilityIdentifier("remote-check-server-button")
            }
        } header: {
            Text("Server Capabilities")
        }
    }

    private var serverRow: some View {
        LabeledContent("Server") {
            switch state {
            case .probing?:
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking…")
                        .foregroundStyle(.secondary)
                }
            case .detected(let caps)?:
                if let name = caps.kindBadge {
                    Text(name)
                        .accessibilityIdentifier("remote-editor-server-kind")
                } else {
                    Text("Unavailable")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote-editor-server-kind")
                }
            case nil:
                Text(waitingForTunnel ? "Waiting for tunnel" : "Not checked")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footerNote: String? {
        if waitingForTunnel {
            return "Connect the SSH tunnel to detect what this server supports."
        }
        if passwordUnsaved {
            return "Save the remote to detect what this server supports: the app's own server signs in "
                + "with the password, and checks through that."
        }
        if passwordNotConnected {
            // A failed connection says why, not "yet" for good (#1277).
            return Remote.passwordConnectionNote(failure: machineFailure)
        }
        if state?.capabilities?.serverKind == .unknown {
            return "Couldn’t detect server capabilities. Check the server address, \(secretName), and network connection."
        }
        return state?.capabilities?.detailNote
    }

    private var checkButtonTitle: String {
        switch state {
        case nil: "Check Server"
        case .probing?: "Checking…"
        case .detected?: "Check Again"
        }
    }
}

#if os(iOS)
/// The app's SSH key: generate or import one, and copy its public key for
/// the remote's ~/.ssh/authorized_keys.
private struct SSHKeySection: View {
    @Environment(AppModel.self) private var model
    @State private var importing = false
    @State private var confirmingRemove = false

    var body: some View {
        Section {
            if let line = model.sshPublicKey {
                Text(line)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Button("Copy Public Key") { UIPasteboard.general.string = line }
                Button("Remove Key", role: .destructive) { confirmingRemove = true }
            } else {
                Button("Generate Key") { model.generateSSHKey() }
                Button("Import Key…") { importing = true }
            }
        } header: {
            Text("SSH key")
        } footer: {
            Text("An ed25519 key kept in this device's keychain. Add the public key to "
                + "~/.ssh/authorized_keys on each SSH remote.")
        }
        .sheet(isPresented: $importing) {
            SSHKeyImport().environment(model)
        }
        .confirmationDialog("Remove the SSH key?", isPresented: $confirmingRemove) {
            Button("Remove", role: .destructive) { model.removeSSHKey() }
        } message: {
            Text("Remotes that only accept this key can't be reached until you add a new one there.")
        }
    }
}

/// Paste an unencrypted OpenSSH ed25519 private key.
private struct SSHKeyImport: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .font(.caption.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .frame(minHeight: 200)
                } footer: {
                    Text(failure ?? "Paste the contents of an ed25519 private key file, such as ~/.ssh/id_ed25519, "
                        + "without a passphrase.")
                }
            }
            .navigationTitle("Import Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        do {
                            try model.importSSHKey(text)
                            dismiss()
                        } catch {
                            failure = error.localizedDescription
                        }
                    }
                    .disabled(text.isEmpty)
                }
            }
        }
    }
}
#endif

extension RemotesView where Extra == EmptyView {
    init() {
        self.init { EmptyView() }
    }
}
