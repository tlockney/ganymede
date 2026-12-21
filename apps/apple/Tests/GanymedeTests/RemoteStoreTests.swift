import XCTest

/// Remotes in UserDefaults with tokens in a secret store, and the move from
/// the single kernel server setting.
final class RemoteStoreTests: XCTestCase {
    private final class Secrets: SecretStore {
        var items: [String: String] = [:]
        var failing = false
        func get(_ key: String) -> String? { items[key] }
        func set(_ key: String, _ value: String) throws {
            if failing && !value.isEmpty { throw CocoaError(.fileWriteUnknown) }
            items[key] = value.isEmpty ? nil : value
        }
    }

    private var suite: String!
    private var defaults: UserDefaults!
    private var secrets: Secrets!
    private var store: RemoteStore { RemoteStore(defaults: defaults, secrets: secrets) }

    override func setUp() {
        suite = "RemoteStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        secrets = Secrets()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testNothingSavedLoadsNoRemotes() {
        let loaded = store.load()
        XCTAssertEqual(loaded.remotes, [])
        XCTAssertNil(loaded.kernels)
    }

    func testTheKernelServerBecomesTheKernelRemote() throws {
        defaults.set(" https://example.org:8888 ", forKey: "kernelServer")
        secrets.items["kernelServer"] = "secret"
        let loaded = store.load()
        let remote = try XCTUnwrap(loaded.remotes.first)
        XCTAssertEqual(loaded.remotes.count, 1)
        XCTAssertEqual(remote.serverURL, "https://example.org:8888")
        XCTAssertEqual(remote.title, "example.org")
        XCTAssertEqual(loaded.kernels, remote.id)
        XCTAssertEqual(store.token(for: remote.id), "secret")
        // The old items are gone, and a second load reads the new ones.
        XCTAssertNil(defaults.string(forKey: "kernelServer"))
        XCTAssertNil(secrets.items["kernelServer"])
        let again = store.load()
        XCTAssertEqual(again.remotes, loaded.remotes)
        XCTAssertEqual(again.kernels, remote.id)
    }

    func testAFailedMoveKeepsTheOldTokenInUseAndRetries() throws {
        defaults.set("https://example.org", forKey: "kernelServer")
        secrets.items["kernelServer"] = "secret"
        secrets.failing = true
        let loaded = store.load()
        let remote = try XCTUnwrap(loaded.remotes.first)
        // The remote is saved, and its token is read from the old item.
        XCTAssertEqual(store.token(for: remote.id), "secret")
        XCTAssertEqual(secrets.items["kernelServer"], "secret")
        // Saving the list (an edit that session) doesn't stop the retry.
        try store.save(loaded.remotes, kernels: nil)
        secrets.failing = false
        let again = store.load()
        XCTAssertEqual(again.remotes, loaded.remotes)
        XCTAssertEqual(secrets.items["remote.\(remote.id.uuidString)"], "secret")
        XCTAssertNil(secrets.items["kernelServer"])
        XCTAssertEqual(store.token(for: remote.id), "secret")
    }

    func testANewTokenReplacesTheOneNotYetMoved() throws {
        defaults.set("https://example.org", forKey: "kernelServer")
        secrets.items["kernelServer"] = "old"
        secrets.failing = true
        let remote = try XCTUnwrap(store.load().remotes.first)
        secrets.failing = false
        try store.setToken("new", for: remote.id)
        XCTAssertEqual(store.token(for: remote.id), "new")
        XCTAssertNil(secrets.items["kernelServer"])
        XCTAssertEqual(store.load().remotes.count, 1)
        XCTAssertEqual(store.token(for: remote.id), "new")
    }

    func testUnreadableRemotesAreKeptAside() {
        let junk = Data("not json".utf8)
        defaults.set(junk, forKey: "remotes")
        let loaded = store.load()
        XCTAssertEqual(loaded.remotes, [])
        XCTAssertNotNil(loaded.problem)
        XCTAssertEqual(defaults.data(forKey: "remotes.unreadable"), junk)
    }

    func testRemotesRoundTrip() throws {
        let both = Remote(name: "Lab", serverURL: "http://lab:8888", ssh: .init(host: "lab", user: "me", port: 2222))
        let sshOnly = Remote(ssh: .init(host: "box"))
        try store.save([both, sshOnly], kernels: both.id)
        try store.setToken("t", for: both.id)
        let loaded = store.load()
        XCTAssertEqual(loaded.remotes, [both, sshOnly])
        XCTAssertEqual(loaded.kernels, both.id)
        XCTAssertEqual(store.token(for: both.id), "t")
        XCTAssertEqual(store.token(for: sshOnly.id), "")
    }

    func testARemoteSavedByAnOlderBuildSharesItsName() throws {
        // JSON as an older build wrote it, with no `sharesName` key.
        let old = """
        [{"id":"D1A0E1C8-9B54-4A11-9DA3-2F3B8C1E0001","name":"mini","serverURL":"http://mini:8888","ssh":null}]
        """
        let decoded = try XCTUnwrap(JSONDecoder().decode([Remote].self, from: Data(old.utf8)).first)
        XCTAssertNil(decoded.sharesName)
        XCTAssertTrue(decoded.shares)
        XCTAssertTrue(Remote(name: "mini", serverURL: "http://mini:8888").shares)
        XCTAssertTrue(Remote(name: "mini", serverURL: "http://mini:8888", sharesName: true).shares)
        XCTAssertFalse(Remote(name: "mini", serverURL: "http://mini:8888", sharesName: false).shares)
        // Off round-trips through the store, and is kept across launches.
        var off = Remote(name: "mini", serverURL: "http://mini:8888")
        off.sharesName = false
        try store.save([off], kernels: nil)
        XCTAssertEqual(store.load().remotes, [off])
        XCTAssertFalse(store.load().remotes.first?.shares ?? true)
    }

    func testWhichWindowsGetTheName() {
        let on = Remote(name: "on", serverURL: "http://on:8888")
        let off = Remote(name: "off", serverURL: "http://off:8888", sharesName: false)
        let sshOnly = Remote(name: "ssh", ssh: .init(host: "box"))
        let remotes = [on, off, sshOnly]
        // This device always; a machine by its remote's setting.
        XCTAssertTrue(Remote.sharesName(for: .thisDevice, in: remotes))
        XCTAssertTrue(Remote.sharesName(for: .thisDevice, in: []))
        XCTAssertTrue(Remote.sharesName(for: .machine(on.id.uuidString), in: remotes))
        XCTAssertFalse(Remote.sharesName(for: .machine(off.id.uuidString), in: remotes))
        // A removed or unknown machine, or a remote with no server, never.
        XCTAssertFalse(Remote.sharesName(for: .machine(on.id.uuidString), in: [off]))
        XCTAssertFalse(Remote.sharesName(for: .machine(UUID().uuidString), in: remotes))
        XCTAssertFalse(Remote.sharesName(for: .machine(sshOnly.id.uuidString), in: remotes))
    }

    func testTheEditorsToggleSavesOnAsUnset() {
        XCTAssertNil(Remote.sharesNameSetting(true))
        XCTAssertEqual(Remote.sharesNameSetting(false), false)
    }

    func testARemoteSavedByAnOlderBuildDoesNotUseTheDevice() throws {
        // JSON as an older build wrote it, with no `usesDevice` key (#877):
        // it still decodes, and means off.
        let old = """
        [{"id":"D1A0E1C8-9B54-4A11-9DA3-2F3B8C1E0001","name":"mini","serverURL":"http://mini:8888","ssh":null}]
        """
        let decoded = try XCTUnwrap(JSONDecoder().decode([Remote].self, from: Data(old.utf8)).first)
        XCTAssertNil(decoded.usesDevice)
        XCTAssertFalse(decoded.letsNotebooksUseDevice)
        XCTAssertFalse(Remote(name: "mini", serverURL: "http://mini:8888").letsNotebooksUseDevice)
        // On round-trips through the store, and off is kept as no key.
        var on = Remote(name: "mini", serverURL: "http://mini:8888")
        on.usesDevice = Remote.usesDeviceSetting(true)
        try store.save([on], kernels: nil)
        XCTAssertTrue(try XCTUnwrap(store.load().remotes.first).letsNotebooksUseDevice)
    }

    func testWhichMachinesNotebooksMayUseThisDevice() {
        let on = Remote(name: "on", serverURL: "http://on:8888", usesDevice: true)
        let off = Remote(name: "off", serverURL: "http://off:8888")
        let sshOnly = Remote(name: "ssh", ssh: .init(host: "box"))
        let remotes = [on, off, sshOnly]
        // This device's own notebooks always may; a machine's by its
        // remote's setting.
        XCTAssertTrue(Remote.usesDevice(for: .thisDevice, in: remotes))
        XCTAssertTrue(Remote.usesDevice(for: .thisDevice, in: []))
        XCTAssertTrue(Remote.usesDevice(for: .machine(on.id.uuidString), in: remotes))
        XCTAssertFalse(Remote.usesDevice(for: .machine(off.id.uuidString), in: remotes))
        // A removed or unknown machine, or a remote with no server, never.
        XCTAssertFalse(Remote.usesDevice(for: .machine(on.id.uuidString), in: [off]))
        XCTAssertFalse(Remote.usesDevice(for: .machine(UUID().uuidString), in: remotes))
        XCTAssertFalse(Remote.usesDevice(for: .machine(sshOnly.id.uuidString), in: remotes))
    }

    func testTheDeviceToggleSavesOffAsUnset() {
        XCTAssertEqual(Remote.usesDeviceSetting(true), true)
        XCTAssertNil(Remote.usesDeviceSetting(false))
    }

    func testKernelsOnARemoteWithoutAServerFallBackToThisDevice() throws {
        let sshOnly = Remote(ssh: .init(host: "box"))
        try store.save([sshOnly], kernels: sshOnly.id)
        XCTAssertNil(store.load().kernels)
    }

    func testValidation() {
        XCTAssertFalse(Remote().isValid)
        XCTAssertTrue(Remote(serverURL: "https://host:8888").isValid)
        XCTAssertTrue(Remote(serverURL: "https://host:8888", startFolder: "work/notes").isValid)
        XCTAssertFalse(Remote(serverURL: "https://host:8888", startFolder: "../secret").isValid)
        XCTAssertFalse(Remote(serverURL: "https://host:8888", startFolder: "work/./notes").isValid)
        XCTAssertFalse(Remote(serverURL: "https://host:8888", startFolder: "work\\notes").isValid)
        XCTAssertFalse(Remote(serverURL: "ftp://host").isValid)
        XCTAssertFalse(Remote(serverURL: "not a url").isValid)
        XCTAssertTrue(Remote(ssh: .init(host: "alias")).isValid)
        XCTAssertFalse(Remote(ssh: .init(host: " ")).isValid)
        XCTAssertFalse(Remote(ssh: .init(host: "h", port: 70000)).isValid)
        XCTAssertFalse(Remote(serverURL: "https://host", ssh: .init(host: "")).isValid)
    }

    // MARK: - Per-remote start folder (#827)

    func testARemoteSavedByAnOlderBuildHasNoStartFolderAndRoundTrips() throws {
        // JSON as an older build wrote it, with no `startFolder` key (#827).
        let old = """
        [{"id":"D1A0E1C8-9B54-4A11-9DA3-2F3B8C1E0001","name":"mini","serverURL":"http://mini:8888","ssh":null}]
        """
        let decoded = try XCTUnwrap(JSONDecoder().decode([Remote].self, from: Data(old.utf8)).first)
        XCTAssertNil(decoded.startFolder)
        XCTAssertNil(decoded.resolvedStartFolder)

        var configured = Remote(name: "mini", serverURL: "http://mini:8888", startFolder: "work/projects")
        try store.save([configured], kernels: nil)
        XCTAssertEqual(store.load().remotes, [configured])
        XCTAssertEqual(store.load().remotes.first?.resolvedStartFolder, "work/projects")

        configured.startFolder = nil
        try store.save([configured], kernels: nil)
        XCTAssertNil(store.load().remotes.first?.startFolder)
    }

    func testStartFolderNormalizationValidationAndLookup() {
        XCTAssertNil(Remote.startFolderSetting(""))
        XCTAssertNil(Remote.startFolderSetting("   "))
        XCTAssertNil(Remote.startFolderSetting("/"))
        XCTAssertNil(Remote.startFolderSetting("///"))
        XCTAssertEqual(Remote.startFolderSetting("work"), "work")
        XCTAssertEqual(Remote.startFolderSetting("/work/"), "work")
        XCTAssertEqual(Remote.startFolderSetting("  /work//notes/ "), "work/notes")
        XCTAssertEqual(Remote.startFolderSetting("My Projects/2026"), "My Projects/2026")
        XCTAssertNil(Remote.startFolderSetting("../secret"))
        XCTAssertNil(Remote.startFolderSetting("a/./b"))
        XCTAssertNil(Remote.startFolderSetting("a/%2e%2e/b"))
        XCTAssertNil(Remote.startFolderSetting("a\\b"))

        XCTAssertTrue(Remote.isValidStartFolder(""))
        XCTAssertTrue(Remote.isValidStartFolder("/"))
        XCTAssertTrue(Remote.isValidStartFolder("work/notes"))
        XCTAssertFalse(Remote.isValidStartFolder("."))
        XCTAssertFalse(Remote.isValidStartFolder(".."))
        XCTAssertFalse(Remote.isValidStartFolder("a/../b"))
        XCTAssertFalse(Remote.isValidStartFolder("a/%2E%2E/b"))
        XCTAssertFalse(Remote.isValidStartFolder("a\\b"))

        let withFolder = Remote(name: "mini", serverURL: "http://mini:8888", startFolder: "/projects/sub/")
        let withoutFolder = Remote(name: "lab", serverURL: "http://lab:8888")
        let sshOnly = Remote(name: "box", ssh: .init(host: "box"))
        let remotes = [withFolder, withoutFolder, sshOnly]

        XCTAssertEqual(Remote.startFolder(for: .machine(withFolder.id.uuidString), in: remotes), "projects/sub")
        XCTAssertEqual(Remote.startFolder(for: .thisMac(withFolder.id.uuidString), in: remotes), "projects/sub")
        XCTAssertNil(Remote.startFolder(for: .machine(withoutFolder.id.uuidString), in: remotes))
        XCTAssertNil(Remote.startFolder(for: .machine(sshOnly.id.uuidString), in: remotes))
        XCTAssertNil(Remote.startFolder(for: .thisDevice, in: remotes))
        XCTAssertNil(Remote.startFolder(for: .thisMac(ThisMacServers.backgroundMountID), in: remotes))
        XCTAssertNil(Remote.startFolder(for: .machine(UUID().uuidString), in: remotes))
    }

    // MARK: - Where kernels can run (#473)

    func testKernelLocationsListThisDeviceThenRemotesWithServers() {
        let server = Remote(name: "lab", serverURL: "http://lab:8888")
        let sshOnly = Remote(name: "box", ssh: .init(host: "box"))
        let both = Remote(serverURL: "https://gpu.example:8888", ssh: .init(host: "gpu"))
        let locations = KernelLocations(remotes: [server, sshOnly, both], selected: nil)
        XCTAssertEqual(locations.choices.map(\.id), [nil, server.id, both.id])
        XCTAssertEqual(locations.choices.map(\.title), [KernelLocations.thisDevice, "lab", "gpu.example"])
        XCTAssertNil(locations.selected)
        XCTAssertEqual(locations.title, KernelLocations.thisDevice)
        XCTAssertTrue(locations.hasRemotes)
    }

    func testKernelLocationsNameTheChosenRemote() {
        let server = Remote(name: "lab", serverURL: "http://lab:8888")
        let locations = KernelLocations(remotes: [server], selected: server.id)
        XCTAssertEqual(locations.selected, server.id)
        XCTAssertEqual(locations.title, "lab")
    }

    func testKernelLocationsFallBackToThisDeviceForAnUnknownOrServerlessRemote() {
        let sshOnly = Remote(name: "box", ssh: .init(host: "box"))
        for selected in [sshOnly.id, UUID()] {
            let locations = KernelLocations(remotes: [sshOnly], selected: selected)
            XCTAssertNil(locations.selected)
            XCTAssertEqual(locations.title, KernelLocations.thisDevice)
            XCTAssertFalse(locations.hasRemotes)
        }
    }

    // MARK: - Gateway server config (#851)

    func testGatewayServerConfigIncludesTitleAsGatewayName() {
        let named = Remote(name: " workmbp ", serverURL: "https://workmbp.tail.ts.net:8888")
        let config = Remote.gatewayServerConfig(for: named, token: "secret")
        XCTAssertEqual(config["gateway_url"] as? String, "https://workmbp.tail.ts.net:8888")
        XCTAssertEqual(config["gateway_token"] as? String, "secret")
        XCTAssertEqual(config["gateway_name"] as? String, "workmbp")

        let unnamed = Remote(name: "   ", serverURL: "https://gpu.example:8888")
        let unnamedConfig = Remote.gatewayServerConfig(for: unnamed, token: nil)
        XCTAssertEqual(unnamedConfig["gateway_url"] as? String, "https://gpu.example:8888")
        XCTAssertNil(unnamedConfig["gateway_token"])
        XCTAssertEqual(unnamedConfig["gateway_name"] as? String, "gpu.example")
    }

    func testGatewayServerConfigIsEmptyWhenNoKernelRemoteOrNoServer() {
        XCTAssertTrue(Remote.gatewayServerConfig(for: nil, token: "secret").isEmpty)
        let sshOnly = Remote(name: "box", ssh: .init(host: "box"))
        XCTAssertTrue(Remote.gatewayServerConfig(for: sshOnly, token: "secret").isEmpty)
    }

    // MARK: - Sign-in kind (#706)

    func testARemoteSavedByAnOlderBuildSignsInWithAToken() throws {
        let id = UUID()
        let json = """
        [{"id":"\(id.uuidString)","name":"mini","serverURL":"https://mini:8888"}]
        """
        defaults.set(Data(json.utf8), forKey: "remotes")
        let remote = try XCTUnwrap(store.load().remotes.first)
        XCTAssertNil(remote.signIn)
        XCTAssertEqual(remote.signInKind, .token)
        XCTAssertFalse(remote.usesPassword)
    }

    func testTheSignInKindRoundTripsAndATokenStaysUnsaved() throws {
        var password = Remote(name: "lab", serverURL: "https://lab:8888")
        password.signIn = Remote.signInSetting(.password)
        let token = Remote(name: "mini", serverURL: "https://mini:8888", signIn: Remote.signInSetting(.token))
        try store.save([password, token], kernels: nil)
        try store.setToken("hunter2", for: password.id)
        let loaded = store.load().remotes
        XCTAssertEqual(loaded, [password, token])
        XCTAssertEqual(loaded[0].signInKind, .password)
        XCTAssertTrue(loaded[0].usesPassword)
        XCTAssertEqual(loaded[1].signInKind, .token)
        // The secret stays in the remote's own keychain item, not the list.
        XCTAssertEqual(store.token(for: password.id), "hunter2")
        let saved = try XCTUnwrap(defaults.data(forKey: "remotes"))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("hunter2"))
    }

    func testAPasswordIsForAURLRemoteWithoutATunnelOnly() {
        var remote = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        XCTAssertTrue(remote.usesPassword)
        remote.ssh = .init(host: "lab")
        remote.sshTunnel = Remote.SSHTunnel()
        XCTAssertFalse(remote.usesPassword)
        XCTAssertFalse(Remote(name: "ssh", ssh: .init(host: "x"), signIn: .password).usesPassword)
    }

    // MARK: - Machine mounts and the sign-in kind (#706)

    func testChangingOnlyTheSignInKindRemountsTheMachine() {
        let remote = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        let id = Place(remote: remote)!.machineID!
        let wanted: [String: (url: String, token: String)] = [id: ("https://lab:8888", "secret")]
        let passwords = MachineMounts.passwordMounts(remotes: [remote])
        XCTAssertEqual(passwords, [id])
        let asPassword = MachineMounts.key(url: "https://lab:8888", secret: "secret", password: true)
        let asToken = MachineMounts.key(url: "https://lab:8888", secret: "secret", password: false)
        XCTAssertNotEqual(asPassword, asToken)
        // Mounted as a token, now a password with the same text: mounted again.
        XCTAssertEqual(MachineMounts.changes(mounted: [id: asToken], wanted: wanted, passwords: passwords).remounted, [id])
        // Mounted as a password and still one: left alone.
        XCTAssertEqual(MachineMounts.changes(mounted: [id: asPassword], wanted: wanted, passwords: passwords).remounted, [])
        // And back to a token.
        XCTAssertEqual(MachineMounts.changes(mounted: [id: asPassword], wanted: wanted).remounted, [id])
        XCTAssertEqual(MachineMounts.changes(mounted: [id: asToken], wanted: wanted).remounted, [])
    }

    func testAPasswordRemoteWithoutASecretMountsAsATokenRemoteDoes() {
        XCTAssertEqual(
            MachineMounts.key(url: "https://lab:8888", secret: "", password: true),
            MachineMounts.key(url: "https://lab:8888", secret: "", password: false)
        )
    }

    func testAPasswordRemoteIsNotOfferedToRunKernels() {
        let lab = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        let mini = Remote(name: "mini", serverURL: "http://mini:8888")
        let locations = KernelLocations(remotes: [lab, mini], selected: lab.id)
        XCTAssertEqual(locations.choices.map(\.id), [nil, mini.id])
        XCTAssertNil(locations.selected)
    }

    func testOnlyARemoteThatSignsInByTokenCanRunKernels() {
        let token = Remote(name: "mini", serverURL: "http://mini:8888")
        let password = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        var tunneled = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        tunneled.ssh = .init(host: "lab")
        tunneled.sshTunnel = Remote.SSHTunnel()
        XCTAssertTrue(token.canRunKernels)
        XCTAssertFalse(password.canRunKernels)
        // A tunnel's token is read over SSH, so its stale password setting is no password.
        XCTAssertTrue(tunneled.canRunKernels)
        XCTAssertFalse(Remote(name: "ssh", ssh: .init(host: "x")).canRunKernels)
    }

    func testAPasswordRemoteIsNotKeptAsTheKernelRemoteWhenLoaded() throws {
        let password = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        try store.save([password], kernels: password.id)
        XCTAssertNil(store.load().kernels)
    }

    func testAPasswordIsNeverSentAsATokenAndATokenIs() {
        let token = Remote(name: "mini", serverURL: "http://mini:8888")
        let password = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        XCTAssertEqual(Remote.bearerToken(for: token, secret: "s3cret"), "s3cret")
        XCTAssertEqual(Remote.bearerToken(for: password, secret: "s3cret"), "")
        XCTAssertEqual(Remote.bearerToken(for: nil, secret: "s3cret"), "s3cret")
        // The gateway's config, as the app builds it from the bearer token.
        let config = Remote.gatewayServerConfig(
            for: token, token: Remote.bearerToken(for: token, secret: "s3cret"))
        XCTAssertEqual(config["gateway_token"] as? String, "s3cret")
    }

    // MARK: - A remote's server for terminals (#706)

    func testARemotesServerForTerminals() throws {
        let tunnel = ServerEndpoint(base: URL(string: "http://127.0.0.1:5555/")!, token: "tunnel-token")
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/lab/")!, token: "app")
        let token = Remote(name: "mini", serverURL: "https://mini:8888")
        let password = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        var tunneled = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        tunneled.ssh = .init(host: "lab")
        tunneled.sshTunnel = Remote.SSHTunnel()

        // A token remote: its URL with its token, whatever the mount is.
        XCTAssertEqual(
            Remote.serverEndpoint(for: token, secret: "t", tunnel: nil, mount: mount),
            ServerEndpoint(string: "https://mini:8888", token: "t"))
        // A password remote: the app's mount, which signs in; never its URL or password.
        XCTAssertEqual(Remote.serverEndpoint(for: password, secret: "pw", tunnel: nil, mount: mount), mount)
        // Not mounted yet: nothing, rather than a server that would refuse.
        XCTAssertNil(Remote.serverEndpoint(for: password, secret: "pw", tunnel: nil, mount: nil))
        // An SSH tunnel: the tunnel's endpoint once connected.
        XCTAssertEqual(Remote.serverEndpoint(for: tunneled, secret: "", tunnel: tunnel, mount: mount), tunnel)
        XCTAssertNil(Remote.serverEndpoint(for: tunneled, secret: "", tunnel: nil, mount: mount))
        // No server, no tunnel.
        XCTAssertNil(Remote.serverEndpoint(for: Remote(name: "ssh", ssh: .init(host: "x")), secret: "", tunnel: tunnel, mount: mount))
    }

    func testATunnelRemoteIsNeverAPasswordMount() {
        var remote = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        remote.ssh = .init(host: "lab")
        remote.sshTunnel = Remote.SSHTunnel()
        XCTAssertEqual(MachineMounts.passwordMounts(remotes: [remote]), [])
    }

    // MARK: - Refilling the secret after the kind changes (#706)

    func testASecretIsNotRefilledAcrossServers() {
        let a = Remote(name: "a", serverURL: "https://a:8888")
        // A saved as a token. Edit, pick B (the token clears), switch to Password.
        var typed: [Remote.SignIn: SecretRefill.Typed] = [.token: .init(url: "https://b:8888", secret: "")]
        XCTAssertEqual(
            SecretRefill.secret(
                saved: a, savedSecret: "a-token", currentURL: "https://b:8888", kind: .password, typed: typed),
            "")
        // And back to Token: the saved one is A's, not B's.
        typed[.password] = .init(url: "https://b:8888", secret: "")
        XCTAssertEqual(
            SecretRefill.secret(
                saved: a, savedSecret: "a-token", currentURL: "https://b:8888", kind: .token, typed: typed),
            "")
        // A password typed for A isn't shown for B.
        let typedForA: [Remote.SignIn: SecretRefill.Typed] = [.password: .init(url: "https://a:8888", secret: "pw")]
        XCTAssertEqual(
            SecretRefill.secret(
                saved: nil, savedSecret: "", currentURL: "https://b:8888", kind: .password, typed: typedForA),
            "")
    }

    func testASecretIsRefilledForTheSameServer() {
        let a = Remote(name: "a", serverURL: "https://a:8888")
        // Token, Password, Token again at the same server: the saved token.
        XCTAssertEqual(
            SecretRefill.secret(
                saved: a, savedSecret: "a-token", currentURL: "https://a:8888", kind: .token, typed: [:]),
            "a-token")
        // The address spelled another way is the same server.
        XCTAssertEqual(
            SecretRefill.secret(
                saved: a, savedSecret: "a-token", currentURL: "HTTPS://A:8888/", kind: .token, typed: [:]),
            "a-token")
        // What was typed for the kind wins over the saved one.
        let typed: [Remote.SignIn: SecretRefill.Typed] = [.token: .init(url: "https://a:8888/", secret: "newer")]
        XCTAssertEqual(
            SecretRefill.secret(
                saved: a, savedSecret: "a-token", currentURL: "https://a:8888", kind: .token, typed: typed),
            "newer")
        // A token isn't the password: the saved kind's secret only.
        XCTAssertEqual(
            SecretRefill.secret(
                saved: a, savedSecret: "a-token", currentURL: "https://a:8888", kind: .password, typed: [:]),
            "")
        // A new remote has nothing saved.
        XCTAssertEqual(
            SecretRefill.secret(saved: nil, savedSecret: "", currentURL: "https://a:8888", kind: .token, typed: [:]),
            "")
    }

    // MARK: - How a machine is mounted (#706)

    func testHowEachMachineIsMounted() {
        let password = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        let empty = Remote(name: "bare", serverURL: "https://bare:8888", signIn: .password)
        let token = Remote(name: "mini", serverURL: "https://mini:8888")
        let noToken = Remote(name: "open", serverURL: "https://open:8888")
        var tunneled = Remote(name: "tun", serverURL: "https://tun:8888", signIn: .password)
        tunneled.ssh = .init(host: "tun")
        tunneled.sshTunnel = Remote.SSHTunnel()
        let remotes = [password, empty, token, noToken, tunneled]
        let ids = remotes.map { Place(remote: $0)!.machineID! }
        let wanted: [String: (url: String, token: String)] = [
            ids[0]: ("https://lab:8888", "pw"), ids[1]: ("https://bare:8888", ""),
            ids[2]: ("https://mini:8888", "tok"), ids[3]: ("https://open:8888", ""),
            ids[4]: ("http://127.0.0.1:5555/", "tunnel-token"),
        ]
        let modes = MachineMounts.modes(wanted: wanted, passwords: MachineMounts.passwordMounts(remotes: remotes))
        XCTAssertEqual(modes[ids[0]], .password("pw"))
        // An empty password mounts as a token remote does: nothing sent.
        XCTAssertEqual(modes[ids[1]], .token(nil))
        XCTAssertEqual(modes[ids[2]], .token("tok"))
        XCTAssertEqual(modes[ids[3]], .token(nil))
        // A tunnel's token is sent as one, whatever kind is saved on the remote.
        XCTAssertEqual(modes[ids[4]], .token("tunnel-token"))
        XCTAssertTrue(modes[ids[0]]?.isPassword == true)
        XCTAssertFalse(modes[ids[1]]?.isPassword == true)
        XCTAssertEqual(modes.count, 5)
    }

    // MARK: - Kernels when a remote is saved (#706)

    func testSavingAPasswordRemoteMovesKernelsToThisDevice() {
        let token = Remote(name: "mini", serverURL: "https://mini:8888")
        let password = Remote(name: "mini", serverURL: "https://mini:8888", signIn: .password)
        // Kernels ran here, the editor's toggle is still on, and it became a password remote.
        XCTAssertEqual(Remote.kernelMove(saved: password, runsKernels: true, current: true), .toDevice)
        XCTAssertEqual(Remote.kernelMove(saved: token, runsKernels: true, current: true), .none)
        XCTAssertEqual(Remote.kernelMove(saved: token, runsKernels: false, current: true), .toDevice)
        XCTAssertEqual(Remote.kernelMove(saved: token, runsKernels: true, current: false), .toRemote)
        // A password remote is never moved to, even with the toggle on.
        XCTAssertEqual(Remote.kernelMove(saved: password, runsKernels: true, current: false), .none)
        XCTAssertEqual(Remote.kernelMove(saved: token, runsKernels: false, current: false), .none)
    }

    // MARK: - The sign-in kind in the saved list (#706)

    func testTheSignInKindIsKeptWhileATunnelIsOn() throws {
        var remote = Remote(name: "lab", serverURL: "https://lab:8888", ssh: .init(host: "lab"), signIn: .password)
        remote.sshTunnel = Remote.SSHTunnel()
        try store.save([remote], kernels: nil)
        var loaded = try XCTUnwrap(store.load().remotes.first)
        // The kind is saved, and does nothing while the tunnel is on.
        XCTAssertEqual(loaded.signIn, .password)
        XCTAssertFalse(loaded.usesPassword)
        XCTAssertTrue(loaded.canRunKernels)
        loaded.sshTunnel = nil
        try store.save([loaded], kernels: nil)
        let again = try XCTUnwrap(store.load().remotes.first)
        XCTAssertEqual(again.signIn, .password)
        XCTAssertTrue(again.usesPassword)
    }

    func testAnUnknownSignInKindReadsAsATokenAndKeepsTheList() throws {
        let id = UUID()
        let json = """
        [{"id":"\(id.uuidString)","name":"hub","serverURL":"https://hub:8888","signIn":"oauth"},
         {"id":"\(UUID().uuidString)","name":"lab","serverURL":"https://lab:8888","signIn":"password"}]
        """
        defaults.set(Data(json.utf8), forKey: "remotes")
        let loaded = store.load()
        XCTAssertNil(loaded.problem)
        XCTAssertEqual(loaded.remotes.count, 2)
        XCTAssertEqual(loaded.remotes[0].id, id)
        XCTAssertEqual(loaded.remotes[0].signInKind, .token)
        XCTAssertFalse(loaded.remotes[0].usesPassword)
        XCTAssertEqual(loaded.remotes[1].signInKind, .password)
    }

    /// A machine's connection failure reads as a sentence before the
    /// terminal's Settings hint and in the editor (#1277).
    func testAFailureReadsAsASentence() {
        XCTAssertEqual(
            Remote.failureSentence("Ganymede couldn’t connect to m5: the server has stopped"),
            "Ganymede couldn’t connect to m5: the server has stopped."
        )
        // One that already ends a sentence keeps its own mark, after trimming.
        XCTAssertEqual(Remote.failureSentence("Refused.\n"), "Refused.")
        XCTAssertEqual(Remote.failureSentence("Is it up?"), "Is it up?")
        XCTAssertEqual(Remote.failureSentence("Waiting…"), "Waiting…")
        XCTAssertEqual(Remote.failureSentence("Stopped!"), "Stopped!")
        XCTAssertEqual(Remote.failureSentence(""), "")
        // A sentence end inside a closing quote or bracket gets no period.
        XCTAssertEqual(Remote.failureSentence("It said “Refused.”"), "It said “Refused.”")
        XCTAssertEqual(Remote.failureSentence("(Stopped.)"), "(Stopped.)")
        XCTAssertEqual(Remote.failureSentence("It said “no”"), "It said “no”.")
    }

    /// Edit shows a failed mount's reason, not "yet" for good (#1277).
    func testEditSaysWhyAPasswordMachineIsNotConnected() {
        XCTAssertEqual(
            Remote.passwordConnectionNote(failure: "Ganymede couldn’t connect to m5: the server has stopped"),
            "Ganymede couldn’t connect to m5: the server has stopped."
        )
        XCTAssertEqual(Remote.passwordConnectionNote(failure: nil), "Not connected to this machine yet.")
    }

    /// A terminal on a password machine that isn't mounted says why, then
    /// the hint, with a period between (#1277).
    func testTheTerminalSaysWhyAPasswordMachineIsNotMounted() {
        XCTAssertEqual(
            Remote.notMountedProblem(
                title: "m5", failure: "Ganymede couldn’t connect to m5: the server has stopped",
                hint: "Check Settings (⌘,)."),
            "Ganymede couldn’t connect to m5: the server has stopped. Check Settings (⌘,)."
        )
        XCTAssertEqual(
            Remote.notMountedProblem(title: "m5", failure: nil, hint: "Check Settings (⌘,)."),
            "Not connected to m5 yet."
        )
    }
}
