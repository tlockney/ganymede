import XCTest

/// Connected machines as places (#701): ids and keys, what a machine's
/// window may ask the app for, its target and page, and the switcher.
final class PlaceTests: XCTestCase {
    private let id = "3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB"
    private let server = URL(string: "http://127.0.0.1:8123/?token=abc")!

    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    // MARK: ids and keys

    func testOnlyWellFormedMachineIDsMakeAPlace() {
        XCTAssertEqual(Place(machine: id), .machine(id))
        XCTAssertEqual(Place(machine: "a_b-9"), .machine("a_b-9"))
        XCTAssertNotNil(Place(machine: String(repeating: "x", count: 64)))
        for bad in ["", "..", "a/b", "a b", "../x", "a%2Fb", "é", String(repeating: "x", count: 65)] {
            XCTAssertNil(Place(machine: bad), bad)
        }
    }

    func testAnSSHOnlyRemoteIsNotAPlace() {
        var ssh = Remote()
        ssh.ssh = Remote.SSH(host: "box")
        XCTAssertNil(Place(remote: ssh))
        let withServer = Remote(name: "mini", serverURL: "http://mini:8888")
        XCTAssertEqual(Place(remote: withServer), .machine(withServer.id.uuidString))
    }

    func testAPlaceIsMountedOnTheAppsOwnServer() {
        XCTAssertEqual(Place.thisDevice.mountPath, "/")
        XCTAssertEqual(Place.machine("a").mountPath, "/machines/a/")
    }

    func testAPlaceRoundTripsThroughCodable() throws {
        for place in [Place.thisDevice, .machine(id)] {
            let data = try JSONEncoder().encode(place)
            XCTAssertEqual(try JSONDecoder().decode(Place.self, from: data), place)
        }
    }

    // MARK: what a window of a place gets

    func testThisDeviceGetsEveryCapability() {
        for capability in Place.Capability.allCases {
            XCTAssertTrue(Place.thisDevice.allows(capability), "\(capability)")
        }
    }

    func testAMachineWindowGetsNoBridgeGrantsShortcutsOrAppLinks() {
        let machine = Place.machine(id)
        for capability in [
            Place.Capability.deviceLedger, .deviceRemote, .personName, .appLinks,
        ] {
            XCTAssertFalse(machine.allows(capability), "\(capability)")
        }
        // Only what the machine's own page needs; a new capability must be
        // considered here.
        let allowed = Place.Capability.allCases.filter { machine.allows($0) }
        XCTAssertEqual(Set(allowed.map { "\($0)" }), ["settings", "nativeChrome", "agentKeys", "openFile", "notify"])
    }

    func testEveryPlacesWindowMayNotify() {
        // A tap routes by the window's place, so a machine's journal opens
        // on the machine (#1391).
        XCTAssertTrue(Place.thisDevice.allows(.notify))
        XCTAssertTrue(Place.thisMac(id).allows(.notify))
        XCTAssertTrue(Place.machine(id).allows(.notify))
        XCTAssertTrue(Place.machine(id).handlerNames(PlaceSettings()).contains("notify"))
        XCTAssertTrue(Place.machine(id).handlerNames(PlaceSettings(usesDevice: true)).contains("notify"))
    }

    func testKernelLocationIsThisDevicesOnly() {
        let capability = Place.Capability.kernelLocation
        XCTAssertTrue(Place.thisDevice.allows(capability), "\(capability)")
        XCTAssertFalse(Place.machine(id).allows(capability), "\(capability)")
    }

    func testAMachineGetsThePersonsNameOnlyWhenItsRemoteSaysSo() {
        let machine = Place.machine(id)
        XCTAssertTrue(machine.allows(.personName, PlaceSettings(sharesName: true)))
        XCTAssertFalse(machine.allows(.personName, PlaceSettings(sharesName: false)))
        // Without its setting, a machine still gets no name.
        XCTAssertFalse(machine.allows(.personName))
        // This device always gets it, whatever the setting would say.
        for shares in [true, false] {
            XCTAssertTrue(Place.thisDevice.allows(.personName, PlaceSettings(sharesName: shares)))
        }
        // The setting changes nothing else: with it on, a machine gets
        // `personName` beside what it always did, no more.
        XCTAssertEqual(
            Set(Place.Capability.allCases.filter { machine.allows($0, PlaceSettings(sharesName: true)) }
                .map { "\($0)" }),
            ["settings", "nativeChrome", "agentKeys", "openFile", "personName", "notify"])
        for capability in Place.Capability.allCases where capability != .personName {
            XCTAssertEqual(
                machine.allows(capability, PlaceSettings(sharesName: true)),
                machine.allows(capability),
                "\(capability)")
        }
    }

    /// A machine's notebooks get this device's `device` API only when the
    /// machine's setting says so, and never the ledger beside it (#877).
    func testAMachineGetsDeviceRemoteOnlyWhenItsRemoteSaysSo() {
        let machine = Place.machine(id)
        XCTAssertTrue(machine.allows(.deviceRemote, PlaceSettings(usesDevice: true)))
        XCTAssertFalse(machine.allows(.deviceRemote, PlaceSettings(usesDevice: false)))
        // Off by default: without its settings, a machine gets neither half.
        XCTAssertFalse(machine.allows(.deviceRemote))
        XCTAssertFalse(machine.allows(.deviceLedger))
        // The ledger is this device's alone, whatever the setting says.
        for uses in [true, false] {
            XCTAssertFalse(machine.allows(.deviceLedger, PlaceSettings(usesDevice: uses)))
            XCTAssertTrue(Place.thisDevice.allows(.deviceLedger, PlaceSettings(usesDevice: uses)))
        }
        // This device's windows get both, whatever the setting would say.
        for uses in [true, false] {
            XCTAssertTrue(Place.thisDevice.allows(.deviceRemote, PlaceSettings(usesDevice: uses)))
        }
        // The setting changes nothing else: with it on and the name's off,
        // a machine's window gets `deviceRemote` beside what it always did,
        // no more.
        let onlyDevice = PlaceSettings(sharesName: false, usesDevice: true)
        XCTAssertEqual(
            Set(Place.Capability.allCases.filter { machine.allows($0, onlyDevice) }
                .map { "\($0)" }),
            ["settings", "nativeChrome", "agentKeys", "openFile", "deviceRemote", "notify"])
        for capability in Place.Capability.allCases where capability != .deviceRemote {
            XCTAssertEqual(
                machine.allows(capability, onlyDevice),
                machine.allows(capability),
                "\(capability)")
        }
    }

    /// The page URL a window hands the device bridge before it loads, which
    /// a machine's kernel calls need (#877): this device's windows, and a
    /// machine's only when its setting lets its notebooks use the device.
    func testAWindowTracksItsPageURLWhenItsPageMayUseTheDevice() {
        XCTAssertTrue(Place.thisDevice.tracksPageURL(PlaceSettings(usesDevice: true)))
        XCTAssertTrue(Place.thisDevice.tracksPageURL(PlaceSettings(usesDevice: false)))
        let machine = Place.machine(id)
        XCTAssertTrue(machine.tracksPageURL(PlaceSettings(usesDevice: true)))
        XCTAssertFalse(machine.tracksPageURL(PlaceSettings(usesDevice: false)))
        // Off is a new remote's default: no page URL, so no `device` calls.
        XCTAssertFalse(machine.tracksPageURL(PlaceSettings()))
    }

    func testNewTabOpensOnTheWindowsOwnMachineOrFolder() {
        let root = URL(fileURLWithPath: "/Users/me/notebooks", isDirectory: true)
        let folder = URL(fileURLWithPath: "/Users/me/moons", isDirectory: true)
        // A machine's window: that machine's root, never this device's folder.
        XCTAssertEqual(
            WindowTarget.newTab(place: .machine(id), folder: nil, root: root),
            .machineFolder(machine: id, path: "/"))
        XCTAssertEqual(
            WindowTarget.newTab(place: .machine(id), folder: folder, root: root),
            .machineFolder(machine: id, path: "/"))
        XCTAssertEqual(WindowTarget.newTab(place: .thisDevice, folder: folder, root: root), .folder(folder))
        XCTAssertEqual(WindowTarget.newTab(place: .thisDevice, folder: nil, root: root), .folder(root))
        XCTAssertEqual(WindowTarget.newTab(place: nil, folder: nil, root: root), .folder(root))
        // A machine target keeps its place, so the new window loads that machine.
        XCTAssertEqual(
            WindowTarget.newTab(place: .machine(id), folder: nil, root: root).place, .machine(id))
    }

    func testANewWindowShowsItsValueElseTheRequestElseTheRoot() {
        let root = URL(fileURLWithPath: "/Users/me/notebooks", isDirectory: true)
        let machine = WindowTarget.machineFolder(machine: id, path: "/")
        let file = WindowTarget.file(URL(fileURLWithPath: "/Users/me/a.ipynb"))
        XCTAssertEqual(WindowTarget.opening(nil, requested: machine, root: root), machine)
        XCTAssertEqual(WindowTarget.opening(file, requested: machine, root: root), file)
        XCTAssertEqual(WindowTarget.opening(nil, requested: nil, root: root), .folder(root))
    }

    func testTheWebViewIsMadeFromThePlacesHandlerTable() {
        // Off, a machine's page has no bridge of this device's (#877).
        let off = Place.machine(id).handlerNames(PlaceSettings())
        // The native window reads a machine's page through `state` and `document` (#740).
        // The agent's keys too, from the Keychain (#849), and its files through
        // the app's editor (#855).
        XCTAssertEqual(off.count, 6)
        XCTAssertEqual(Set(off), ["settings", "state", "document", "agentKeys", "openFile", "notify"])
        for name in ["kernelRelay", "deviceRemote"] {
            XCTAssertFalse(off.contains(name), name)
            XCTAssertTrue(Place.thisDevice.handlerNames(PlaceSettings()).contains(name), name)
        }
        // On, the remote handler alone is added: a machine's window never
        // registers the ledger's (#877).
        let on = Place.machine(id).handlerNames(PlaceSettings(usesDevice: true))
        XCTAssertEqual(on.count, 7)
        XCTAssertTrue(on.contains("deviceRemote"))
        XCTAssertFalse(on.contains("kernelRelay"))
        for name in ["openFile", "state", "document", "agentKeys"] {
            XCTAssertTrue(Place.thisDevice.handlerNames(PlaceSettings()).contains(name), name)
        }
        // This device's table is the same with either setting.
        for uses in [true, false] {
            XCTAssertEqual(
                Place.thisDevice.handlerNames(PlaceSettings(usesDevice: uses)),
                ["kernelRelay", "deviceRemote", "openFile", "state", "document", "agentKeys", "settings", "notify"])
        }
    }

    /// A machine's dialogs always say where the cell runs (#877): the
    /// app's name for the machine, or "another computer" when it has none.
    /// This device's windows ask as no machine, so their dialogs are
    /// unchanged.
    func testAMachinesAskerNamesItOrSaysAnotherComputer() {
        XCTAssertEqual(Place.machine(id).asker { _ in "m4mini" }, "m4mini")
        XCTAssertEqual(Place.machine(id).asker { _ in nil }, "another computer")
        // The lookup is asked for this window's machine only.
        XCTAssertEqual(Place.machine(id).asker { asked in asked == id ? "m4mini" : nil }, "m4mini")
        XCTAssertNil(Place.thisDevice.asker { _ in "m4mini" })
    }

    func testAMachinePageOpensWebLinksButNotAppLinks() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com/a"))
        let app = try XCTUnwrap(URL(string: "ganymede://open?path=/a"))
        let file = try XCTUnwrap(URL(string: "file:///etc/hosts"))
        XCTAssertTrue(Place.machine(id).opensExternally(web))
        XCTAssertFalse(Place.machine(id).opensExternally(app))
        XCTAssertFalse(Place.machine(id).opensExternally(file))
        XCTAssertTrue(Place.thisDevice.opensExternally(app))
    }

    // MARK: app links (#868)

    private func link(_ text: String) throws -> URL {
        try XCTUnwrap(URL(string: text), text)
    }

    func testAMachineOpensALinksNotebookOnTheMachine() throws {
        let machine = Place.machine(id)
        XCTAssertEqual(
            machine.machineLink(try link("ganymede://open?path=a/b.ipynb")),
            .open(path: "a/b.ipynb")
        )
        XCTAssertEqual(
            machine.machineLink(try link("ganymede://open?path=notes.ipynb")),
            .open(path: "notes.ipynb")
        )
        // A percent-encoded path is read as the path it spells.
        XCTAssertEqual(
            machine.machineLink(try link("ganymede://open?path=a%2Fb%20c.ipynb")),
            .open(path: "a/b c.ipynb")
        )
    }

    func testAMachineKeepsWebLinksAndThisDevicesAppLinks() throws {
        let machine = Place.machine(id)
        XCTAssertEqual(machine.machineLink(try link("https://example.com/a")), .notApp)
        XCTAssertEqual(machine.machineLink(try link("file:///etc/hosts")), .notApp)
        // Not a machine's link: this device's app links are `AppURL`'s.
        XCTAssertEqual(
            Place.thisDevice.machineLink(try link("ganymede://open?path=a.ipynb")),
            .notApp
        )
    }

    func testAMachineRefusesPathsOutsideItsRoot() throws {
        let machine = Place.machine(id)
        for path in [
            "/a.ipynb", "~/a.ipynb", "~",
            "a/../b.ipynb", "a/./b.ipynb", "a//b.ipynb", "a/",
        ] {
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? path
            XCTAssertEqual(machine.machineLink(try link("ganymede://open?path=" + encoded)), .refused, path)
        }
        // Empty and missing paths name no notebook.
        XCTAssertEqual(machine.machineLink(try link("ganymede://open?path=")), .refused)
        XCTAssertEqual(machine.machineLink(try link("ganymede://open")), .refused)
    }

    func testAMachineHandsAServerLinkToTheSystem() throws {
        // `open?server=&notebook=` names a machine by address, not a file on
        // this one (#1385): the system's handler picks the machine.
        let machine = Place.machine(id)
        let text = "ganymede://open?server=https%3A%2F%2Fbox.example.com&notebook=a.ipynb"
        XCTAssertEqual(machine.machineLink(try link(text)), .openRemote)
        XCTAssertEqual(machine.linkAction(for: try link(text), clicked: true), .openExternally)
        XCTAssertEqual(machine.newWindowAction(for: try link(text)), .openExternally)
        // Only a click follows it.
        XCTAssertEqual(machine.linkAction(for: try link(text), clicked: false), .cancel)
        // A bad one, `path` with `server`, and an x-callback reply stay refused.
        for bad in [
            "ganymede://open?server=https%3A%2F%2Fbox.example.com&path=a.ipynb",
            "ganymede://open?server=ftp%3A%2F%2Fh&notebook=a.ipynb",
            "ganymede://x-callback-url/open?server=http%3A%2F%2Fh&notebook=a.ipynb&x-success=shortcuts://x",
            "ganymede://open?server=http%3A%2F%2Fh&notebook=a.ipynb&x-error=shortcuts://x",
        ] {
            XCTAssertEqual(machine.machineLink(try link(bad)), .refused, bad)
        }
    }

    func testAMachineRefusesAppLinksThatActOnThisDevice() throws {
        let machine = Place.machine(id)
        for text in [
            "ganymede://run?path=a.ipynb",
            "ganymede://new?dir=a",
            "ganymede://open?folder=work&file=a.ipynb",
            "ganymede://x-callback-url/open?path=a.ipynb&x-success=shortcuts://x",
            "ganymede://open?path=a.ipynb&x-success=shortcuts://x",
            "ganymede://device-callback/run?path=a",
            "ganymede://nope",
            "ganymede://",
        ] {
            XCTAssertEqual(machine.machineLink(try link(text)), .refused, text)
        }
    }

    // MARK: what a link in a window does (#868)

    func testAMachinesAppLinkIsFollowedOnlyWhenClicked() throws {
        let machine = Place.machine(id)
        let open = try link("ganymede://open?path=a.ipynb")
        XCTAssertEqual(machine.linkAction(for: open, clicked: true), .openOnMachine(path: "a.ipynb"))
        // A script's navigation, or a frame's: dropped without a word, so
        // an output can't make the window follow it or show the notice.
        XCTAssertEqual(machine.linkAction(for: open, clicked: false), .cancel)
        XCTAssertEqual(
            machine.linkAction(for: try link("ganymede://run?path=a.ipynb"), clicked: true), .refuse)
        XCTAssertEqual(
            machine.linkAction(for: try link("ganymede://run?path=a.ipynb"), clicked: false), .cancel)
        XCTAssertEqual(
            machine.linkAction(for: try link("ganymede://open?path=/etc/hosts"), clicked: true),
            .refuse)
    }

    func testAMachinesOtherLinksAreAsTheyWere() throws {
        let machine = Place.machine(id)
        let web = try link("https://example.com/a")
        // A clicked web link goes to the browser; one nothing clicked is
        // still a navigation the window loads.
        XCTAssertEqual(machine.linkAction(for: web, clicked: true), .openExternally)
        XCTAssertEqual(machine.linkAction(for: web, clicked: false), .allow)
        // A file link is neither, and nothing acts on this Mac.
        XCTAssertEqual(machine.linkAction(for: try link("file:///etc/hosts"), clicked: true), .cancel)
    }

    func testThisDevicesLinksAreUnchanged() throws {
        let device = Place.thisDevice
        for text in ["ganymede://open?path=/a.ipynb", "https://example.com/a"] {
            XCTAssertEqual(device.linkAction(for: try link(text), clicked: true), .openExternally, text)
            // A navigation nothing clicked loads here, as it did.
            XCTAssertEqual(device.linkAction(for: try link(text), clicked: false), .allow, text)
        }
    }

    func testAMachineWindowStaysOnItsMountOrItsOwnPage() throws {
        let machine = Place.machine(id)
        func url(_ path: String) throws -> URL {
            try XCTUnwrap(URL(string: "http://127.0.0.1:8123" + path))
        }
        XCTAssertTrue(machine.allowsFollowing(try url("/machines/\(id)/files/a.png")))
        XCTAssertTrue(machine.allowsFollowing(try url("/machines/\(id)")))
        XCTAssertTrue(machine.allowsFollowing(try url("/?kernels=server&machine=\(id)&open=/a.ipynb")))
        XCTAssertFalse(machine.allowsFollowing(try url("/")))
        XCTAssertFalse(machine.allowsFollowing(try url("/?machine=other")))
        // Only the first `machine=` counts, as the page reads it.
        XCTAssertFalse(machine.allowsFollowing(try url("/?machine=&machine=\(id)")))
        XCTAssertFalse(machine.allowsFollowing(try url("/?machine=bad!&machine=\(id)")))
        XCTAssertTrue(machine.allowsFollowing(try url("/?machine=\(id)&machine=other")))
        XCTAssertFalse(machine.allowsFollowing(try url("/api/contents/")))
        XCTAssertFalse(machine.allowsFollowing(try url("/machines/other/api/status")))
        XCTAssertFalse(machine.allowsFollowing(try url("/files/secret.txt")))
        XCTAssertTrue(Place.thisDevice.allowsFollowing(try url("/api/contents/")))
    }

    func testAWindowLoadsOnlyItsOwnPlacesPages() throws {
        func url(_ path: String) throws -> URL {
            try XCTUnwrap(URL(string: "http://127.0.0.1:8123" + path))
        }
        for path in ["/", "/?open=/a.ipynb", "/api/contents/", "/?machine=bad!"] {
            XCTAssertTrue(Place.thisDevice.allowsLoading(try url(path)), path)
        }
        for path in [
            "/?machine=\(id)", "/index.html?machine=\(id)",
            "/x/y.html?kernels=server&machine=\(id)",
        ] {
            XCTAssertFalse(Place.thisDevice.allowsLoading(try url(path)), path)
        }
        let machine = Place.machine(id)
        for path in ["/?kernels=server&machine=\(id)&open=/a.ipynb", "/machines/\(id)/files/a.png"] {
            XCTAssertTrue(machine.allowsLoading(try url(path)), path)
        }
        for path in [
            "/?machine=other1", "/index.html?machine=other1",
            "/machines/\(id)/index.html?machine=other1", "/", "/files/secret.txt",
        ] {
            XCTAssertFalse(machine.allowsLoading(try url(path)), path)
        }
        // The first `machine=` is the page's, as the page reads it.
        XCTAssertEqual(Place.shown(by: try url("/?machine=\(id)&machine=other1")), .machine(id))
        XCTAssertEqual(Place.shown(by: try url("/index.html?machine=\(id)")), .machine(id))
        XCTAssertEqual(Place.shown(by: try url("/?open=/a.ipynb")), .thisDevice)
        XCTAssertEqual(Place.shown(by: try url("/?machine=bad!")), .thisDevice)
    }

    func testMachineNotebooksStayOutOfNativeRecentsAndSpotlight() {
        XCTAssertTrue(Place.thisDevice.indexesLocally)
        XCTAssertFalse(Place.machine(id).indexesLocally)
        XCTAssertTrue(Place.thisDevice.isThisDevice)
        XCTAssertFalse(Place.machine(id).isThisDevice)
    }

    // MARK: terminals (#858)

    func testAWindowsTerminalStartsInItsNotebooksFolderElseTheWindows() {
        let mini = Remote(name: "mini", serverURL: "http://mini:8888")
        let remotes = [mini]
        let machine = Place.machine(mini.id.uuidString)
        // A machine's window runs its terminal on the machine, in the folder
        // of the notebook it shows, which the machine's server resolves
        // against its root.
        for notebook in ["a/b/nb.ipynb", "/a/b/nb.ipynb"] {
            XCTAssertEqual(
                machine.terminalTarget(notebook: notebook, fallbackFolder: "x", remotes: remotes),
                .server(mini.id, folder: "a/b"), notebook)
        }
        // With no notebook open, the folder the window is on.
        XCTAssertEqual(
            machine.terminalTarget(notebook: nil, fallbackFolder: "x", remotes: remotes),
            .server(mini.id, folder: "x"))
        // A notebook at the machine's root, and a window on the root: the
        // root itself.
        XCTAssertEqual(
            machine.terminalTarget(notebook: "nb.ipynb", fallbackFolder: "x", remotes: remotes),
            .server(mini.id))
        XCTAssertEqual(
            machine.terminalTarget(notebook: nil, fallbackFolder: "", remotes: remotes),
            .server(mini.id))
        // This device's window still has a shell of its own, here and on this
        // Mac's disk, whose paths start at `/`. A window on the root starts
        // there, as before: not in the app's own folder.
        XCTAssertEqual(
            Place.thisDevice.terminalTarget(notebook: "Users/me/nb.ipynb", fallbackFolder: "", remotes: remotes),
            .local(folder: URL(fileURLWithPath: "/Users/me", isDirectory: true)))
        XCTAssertEqual(
            Place.thisDevice.terminalTarget(notebook: nil, fallbackFolder: "Users/me/notes", remotes: remotes),
            .local(folder: URL(fileURLWithPath: "/Users/me/notes", isDirectory: true)))
        XCTAssertEqual(
            Place.thisDevice.terminalTarget(notebook: "nb.ipynb", fallbackFolder: "", remotes: remotes),
            .local(folder: URL(fileURLWithPath: "/", isDirectory: true)))
        XCTAssertEqual(
            Place.thisDevice.terminalTarget(notebook: nil, fallbackFolder: "", remotes: remotes),
            .local(folder: URL(fileURLWithPath: "/", isDirectory: true)))
    }

    func testAMachinesTerminalNeedsItsRemoteAndItsServer() {
        let mini = Remote(name: "mini", serverURL: "http://mini:8888")
        var shell = Remote(name: "shell")
        shell.ssh = Remote.SSH(host: "box")
        // The remote was removed, or saved again with SSH only: there is
        // nowhere on it to run a terminal.
        XCTAssertNil(Place.machine(mini.id.uuidString).terminalTarget(notebook: nil, fallbackFolder: "notes", remotes: []))
        XCTAssertNil(Place.machine(mini.id.uuidString).terminalTarget(notebook: nil, fallbackFolder: "", remotes: [shell]))
        // Another machine's terminal is not this one's, whatever it offers.
        XCTAssertNil(Place.machine(mini.id.uuidString).terminalTarget(
            notebook: nil, fallbackFolder: "", remotes: [shell, Remote(serverURL: "http://other:8888")]))
    }

    func testAMachineSavedAgainWithSSHOnlyHasNoTerminal() {
        var mini = Remote(name: "mini", serverURL: "http://mini:8888")
        let place = Place.machine(mini.id.uuidString)
        XCTAssertEqual(
            place.terminalTarget(notebook: nil, fallbackFolder: "notes", remotes: [mini]),
            .server(mini.id, folder: "notes"))
        // The same remote saved again with SSH only (#1199): no server and no
        // tunnel, so its window's New Terminal is dimmed.
        mini.serverURL = ""
        mini.ssh = Remote.SSH(host: "mini")
        XCTAssertNil(place.terminalTarget(notebook: nil, fallbackFolder: "notes", remotes: [mini]))
        // Its SSH tunnel turned on gives it a server again.
        mini.sshTunnel = Remote.SSHTunnel()
        XCTAssertEqual(
            place.terminalTarget(notebook: nil, fallbackFolder: "notes", remotes: [mini]),
            .server(mini.id, folder: "notes"))
    }

    // MARK: window targets

    func testAMachineTargetRoundTripsThroughSceneStorage() throws {
        let notebook = try XCTUnwrap(WindowTarget.machine(id, path: "notes//a.ipynb", isFolder: false))
        XCTAssertEqual(notebook, .machineFile(machine: id, path: "/notes/a.ipynb"))
        let folder = try XCTUnwrap(WindowTarget.machine(id, path: "", isFolder: true))
        XCTAssertEqual(folder, .machineFolder(machine: id, path: "/"))
        let local = WindowTarget.folder(URL(fileURLWithPath: "/tmp", isDirectory: true))
        for target in [notebook, folder, local] {
            let saved = WindowTarget.saved(target)
            XCTAssertFalse(saved.isEmpty)
            XCTAssertEqual(WindowTarget(saved: saved), target)
        }
        XCTAssertNil(WindowTarget.machine("../x", path: "/", isFolder: true))
    }

    func testAMachineTargetKnowsItsPlace() {
        XCTAssertEqual(WindowTarget.machine(id, path: "/a.ipynb", isFolder: false)?.place, .machine(id))
        XCTAssertEqual(WindowTarget.file(URL(fileURLWithPath: "/a.ipynb")).place, .thisDevice)
        // The same path on this device and on a machine are different targets.
        XCTAssertNotEqual(
            WindowTarget.machine(id, path: "/tmp/a.ipynb", isFolder: false),
            WindowTarget.file(URL(fileURLWithPath: "/tmp/a.ipynb")))
    }

    func testAMachinePageGetsTheMachineAndNativeChrome() throws {
        let target = try XCTUnwrap(WindowTarget.machine(id, path: "/notes/Io & Europa.ipynb", isFolder: false))
        let page = target.pageURL(server: server, kernels: "server", nativeChrome: true, machineName: "m4 mini")
        XCTAssertEqual(page.port, 8123)
        XCTAssertEqual(
            query(page),
            [
                "token": "abc", "kernels": "server", "open": "/notes/Io & Europa.ipynb",
                "machine": id, "machine_name": "m4 mini", "chrome": "native",
            ])
        // Without it the page draws its own chrome.
        XCTAssertNil(query(target.pageURL(server: server, kernels: "server", machineName: "m"))["chrome"])
        // This device's windows draw the native chrome too.
        let local = WindowTarget.folder(URL(fileURLWithPath: "/tmp", isDirectory: true))
        XCTAssertEqual(query(local.pageURL(server: server, kernels: "server", nativeChrome: true))["chrome"], "native")
    }

    func testEveryPlaceDrawsNativeChromeOnTheMacAndWhereTheIOSIdiomDoes() {
        for place in [Place.thisDevice, .machine(id)] {
            XCTAssertTrue(place.drawsNativeChrome(onMac: true, iosDraws: false), "\(place)")
            XCTAssertTrue(place.drawsNativeChrome(onMac: false, iosDraws: true), "\(place) on the iPad or iPhone")
            XCTAssertFalse(place.drawsNativeChrome(onMac: false, iosDraws: false), "\(place)")
        }
    }

    func testAMachineTargetsFolderIsItsLocationNotAFileURL() throws {
        let notebook = try XCTUnwrap(WindowTarget.machine(id, path: "/a b/Io.ipynb", isFolder: false))
        XCTAssertEqual(notebook.folder, FolderEntry.machineURL(id, path: "a b"))
        XCTAssertFalse(notebook.folder.isFileURL)
        let root = try XCTUnwrap(WindowTarget.machine(id, path: "/", isFolder: true))
        XCTAssertEqual(root.folder, FolderEntry.machineURL(id, path: ""))
        let inFolder = try XCTUnwrap(WindowTarget.machine(id, path: "/work/x", isFolder: true))
        XCTAssertEqual(FolderEntry.serverPath(inFolder.folder), "work/x")
        // A malformed id never becomes a location on this device.
        let bad = WindowTarget.machineFolder(machine: "../x", path: "/tmp")
        XCTAssertFalse(bad.folder.isFileURL)
        XCTAssertNil(FolderEntry.machineLocation(bad.folder))
    }

    func testAMachineWindowsSavedStateRoundTripsWithItsSidebar() throws {
        let target = try XCTUnwrap(WindowTarget.machine(id, path: "/a b/Io.ipynb", isFolder: false))
        XCTAssertEqual(WindowTarget(saved: WindowTarget.saved(target)), target)
        let sidebar = try XCTUnwrap(FolderEntry.machineURL(id, path: "a b/c;d"))
        let key = FolderEntry.storageKey(sidebar)
        XCTAssertEqual(FolderEntry.location(storageKey: key), sidebar)
        XCTAssertTrue(FolderEntry.isLocation(sidebar, in: .machine(id)))
        XCTAssertFalse(FolderEntry.isLocation(sidebar, in: .thisDevice))
        XCTAssertFalse(FolderEntry.isLocation(sidebar, in: .machine("other")))
        // Case of the id isn't relied on.
        XCTAssertTrue(FolderEntry.isLocation(sidebar, in: .machine(id.lowercased())))
        // This device keeps what was saved before: a path.
        let local = URL(fileURLWithPath: "/Users/me/notes", isDirectory: true)
        XCTAssertEqual(FolderEntry.storageKey(local), "/Users/me/notes")
        XCTAssertEqual(FolderEntry.location(storageKey: "/Users/me/notes"), local)
        XCTAssertTrue(FolderEntry.isLocation(local, in: .thisDevice))
        XCTAssertFalse(FolderEntry.isLocation(local, in: .machine(id)))
        XCTAssertNil(FolderEntry.location(storageKey: ""))
        XCTAssertNil(FolderEntry.location(storageKey: "ganymede-machine://../x/a"))
    }

    func testTheSameFolderOnThisMacAndAMachineAreExpandedApart() throws {
        let local = URL(fileURLWithPath: "/work", isDirectory: true)
        let remote = try XCTUnwrap(FolderEntry.machineURL(id, path: "work"))
        XCTAssertNotEqual(FolderEntry.storageKey(local), FolderEntry.storageKey(remote))
        let stored = FolderEntry.expandedPaths("", setting: FolderEntry.storageKey(remote), to: true)
        XCTAssertFalse(FolderEntry.expandedPaths(stored).contains(FolderEntry.storageKey(local)))
    }

    func testOpeningAMachinesItemOpensItsTarget() throws {
        let notebook = FolderEntry(url: try XCTUnwrap(FolderEntry.machineURL(id, path: "a b/Io.ipynb")), isDirectory: false)
        XCTAssertEqual(WindowTarget(opening: notebook), .machineFile(machine: id, path: "/a b/Io.ipynb"))
        let folder = FolderEntry(url: try XCTUnwrap(FolderEntry.machineURL(id, path: "work")), isDirectory: true)
        XCTAssertEqual(WindowTarget(opening: folder), .machineFolder(machine: id, path: "/work"))
        // A machine URL with a bad id opens nothing, never a local path.
        let bad = try XCTUnwrap(URL(string: "ganymede-machine://bad!/tmp"))
        XCTAssertNil(WindowTarget(opening: FolderEntry(url: bad, isDirectory: true)))
    }

    func testAMachineTargetNeverHasADotSegment() {
        for bad in ["../x", "a/../../b", "./a", "a/%2e%2E/b", "a\\..\\b"] {
            XCTAssertNil(WindowTarget.machine(id, path: bad, isFolder: false), bad)
            XCTAssertNil(WindowTarget.machine(id, path: bad, isFolder: true), bad)
        }
        XCTAssertNotNil(WindowTarget.machine(id, path: "a/..b/.c", isFolder: false))
    }

    func testThePlaceMenuOpensEachPlacesRoot() {
        let device = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        XCTAssertEqual(WindowTarget.root(of: .thisDevice, device: device), .folder(device))
        XCTAssertEqual(WindowTarget.root(of: .machine(id), device: device), .machineFolder(machine: id, path: "/"))
        XCTAssertNil(WindowTarget.root(of: .machine("../x"), device: device))
    }

    /// The subtitle is the save state alone (#867): where it runs and the
    /// kernel are the toolbar's chip.
    func testAWindowSubtitleIsTheSaveStateOrWhereTheMachineIs() {
        var header = HeaderStatus(
            savedOn: "mini", runsOn: "mini", dirty: false, locked: false,
            kernel: "Python 3", kernelMissing: false, status: "busy")
        XCTAssertEqual(WindowTarget.subtitle(header: header, machineName: "mini"), "Saved on mini")
        header.dirty = true
        XCTAssertEqual(WindowTarget.subtitle(header: header, machineName: "mini"), "Edited")
        header.locked = true
        XCTAssertEqual(
            WindowTarget.subtitle(header: header, machineName: "mini"), "Edited · Locked: changed on disk")
        header.dirty = false
        XCTAssertEqual(
            WindowTarget.subtitle(header: header, machineName: "mini"), "Locked: changed on disk")
        header.locked = false
        header.saving = true
        XCTAssertEqual(WindowTarget.subtitle(header: header, machineName: "mini"), "Saving")
        header.offlineEdits = true
        XCTAssertEqual(WindowTarget.subtitle(header: header, machineName: "mini"), "Offline edits")
        header.offlineEdits = false
        header.saving = false
        header.saveUnconfirmed = true
        XCTAssertEqual(WindowTarget.subtitle(header: header, machineName: "mini"), "Save unconfirmed")
        // Without a notebook, a machine's window says where it is.
        XCTAssertEqual(WindowTarget.subtitle(header: nil, machineName: "mini"), "on mini")
        XCTAssertEqual(WindowTarget.subtitle(header: nil, machineName: ""), "")
        XCTAssertEqual(WindowTarget.subtitle(header: nil, machineName: nil), "")
    }

    func testNotebooksDataAndTextFilesOpenInAMachineWindow() throws {
        let note = FolderEntry(url: try XCTUnwrap(FolderEntry.machineURL(id, path: "a.ipynb")), isDirectory: false)
        let data = FolderEntry(url: try XCTUnwrap(FolderEntry.machineURL(id, path: "a.csv")), isDirectory: false)
        let text = FolderEntry(url: try XCTUnwrap(FolderEntry.machineURL(id, path: "a.py")), isDirectory: false)
        // A machine's text file opens in the app's editor through its mount (#855).
        for entry in [note, data, text] { XCTAssertTrue(entry.canOpen(in: .machine(id))) }
        XCTAssertTrue(text.canOpen(in: .thisDevice))
    }

    func testSearchResultsAreRelativeToTheWindowsFolderOnAMachineToo() throws {
        let root = try XCTUnwrap(FolderEntry.machineURL(id, path: ""))
        let work = try XCTUnwrap(FolderEntry.machineURL(id, path: "work"))
        func item(_ path: String) throws -> URL { try XCTUnwrap(FolderEntry.machineURL(id, path: path)) }
        XCTAssertEqual(FileSearch.relativeFolder(of: try item("a.ipynb"), in: root), "/")
        XCTAssertEqual(FileSearch.relativeFolder(of: try item("work/a.ipynb"), in: work), "work")
        XCTAssertEqual(FileSearch.relativeFolder(of: try item("work/x/y/a.ipynb"), in: work), "work/x/y")
        XCTAssertEqual(FileSearch.relativeFolder(of: try item("other/a.ipynb"), in: work), "/other")
        // This device, as before.
        let base = URL(fileURLWithPath: "/Users/me/work", isDirectory: true)
        XCTAssertEqual(FileSearch.relativeFolder(of: URL(fileURLWithPath: "/Users/me/work/a.ipynb"), in: base), "work")
        XCTAssertEqual(FileSearch.relativeFolder(of: URL(fileURLWithPath: "/Users/me/work/x/a.ipynb"), in: base), "work/x")
        XCTAssertEqual(FileSearch.relativeFolder(of: URL(fileURLWithPath: "/Users/you/a.ipynb"), in: base), "/Users/you")
    }

    func testAMachinesDocumentIsNeverAFileOnThisMac() throws {
        let body: [String: Any] = ["path": "notes/Io.ipynb", "dirty": true]
        let message = try XCTUnwrap(DocumentMessage(body: body, place: .machine(id)))
        XCTAssertEqual(message.file, FolderEntry.machineURL(id, path: "notes/Io.ipynb"))
        XCTAssertEqual(message.file?.isFileURL, false)
        XCTAssertTrue(message.isNotebook)
        XCTAssertEqual(message.file?.deletingPathExtension().lastPathComponent, "Io")
        XCTAssertNil(DocumentMessage(body: ["path": "a.ipynb", "dirty": false], place: .machine("../x"))?.file)
        XCTAssertEqual(DocumentMessage(body: body)?.file, URL(fileURLWithPath: "/notes/Io.ipynb"))
    }

    @MainActor
    func testAMachineTabShowsANotebookBeforeThePageReports() throws {
        let state = PageState()
        func shows(_ target: WindowTarget) -> Bool {
            InspectorController.showsNotebook(state: state, pageReported: false, target: target)
        }
        XCTAssertTrue(shows(.machineFile(machine: id, path: "/a.ipynb")))
        XCTAssertFalse(shows(.machineFile(machine: id, path: "/a.csv")))
        XCTAssertFalse(shows(.machineFolder(machine: id, path: "/")))
    }

    func testAMachinePageURLReadsBackAsTheSameTarget() throws {
        let file = try XCTUnwrap(WindowTarget.machine(id, path: "/a/b c.ipynb", isFolder: false))
        XCTAssertEqual(WindowTarget(page: file.pageURL(server: server, kernels: "server", machineName: "mini")), file)
        let folder = try XCTUnwrap(WindowTarget.machine(id, path: "/a", isFolder: true))
        XCTAssertEqual(WindowTarget(page: folder.pageURL(server: server, kernels: "server")), folder)
        // A machine with no folder yet: its root.
        let root = try XCTUnwrap(URL(string: "http://127.0.0.1:8123/?kernels=server&machine=\(id)"))
        XCTAssertEqual(WindowTarget(page: root), .machineFolder(machine: id, path: "/"))
    }

    func testAMalformedMachineInAPageURLIsNotAMachine() throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8123/?machine=..%2Fx&open=/a.ipynb"))
        XCTAssertEqual(WindowTarget(page: url), .file(URL(fileURLWithPath: "/a.ipynb")))
    }

    func testAMachineWindowTitleNamesTheMachine() throws {
        let notebook = try XCTUnwrap(WindowTarget.machine(id, path: "/a/Orbits.ipynb", isFolder: false))
        XCTAssertEqual(notebook.displayTitle(machineName: "m4mini"), "Orbits · m4mini")
        let root = try XCTUnwrap(WindowTarget.machine(id, path: "/", isFolder: true))
        XCTAssertEqual(root.displayTitle(machineName: "m4mini"), "m4mini")
        let folder = try XCTUnwrap(WindowTarget.machine(id, path: "/work", isFolder: true))
        XCTAssertEqual(folder.displayTitle(machineName: "m4mini"), "work · m4mini")
        let local = WindowTarget.file(URL(fileURLWithPath: "/a/Orbits.ipynb"))
        XCTAssertEqual(local.displayTitle(machineName: "m4mini"), "Orbits")
    }

    // MARK: the switcher

    func testPlacesListThisDeviceThenRemotesWithAServer() {
        let mini = Remote(name: "mini", serverURL: "http://mini:8888")
        var ssh = Remote(name: "shell")
        ssh.ssh = Remote.SSH(host: "box")
        let entries = Places.entries(remotes: [ssh, mini], thisDevice: "This Mac", mounting: true)
        XCTAssertEqual(entries.map(\.title), ["This Mac", "mini"])
        XCTAssertEqual(entries.map(\.place), [.thisDevice, .machine(mini.id.uuidString)])
    }

    func testWithoutAMountThereAreNoMachinePlaces() {
        let mini = Remote(name: "mini", serverURL: "http://mini:8888")
        XCTAssertEqual(Places.entries(remotes: [mini], thisDevice: "This Mac", mounting: false).count, 1)
    }

    // MARK: reachability

    func testReachabilityPollsThenBacksOffTo30Seconds() {
        XCTAssertEqual(ReachabilitySchedule.delay(afterFailures: 0), 15)
        XCTAssertEqual((1...8).map { ReachabilitySchedule.delay(afterFailures: $0) }, [1, 2, 4, 8, 16, 30, 30, 30])
        // A long outage doesn't overflow the shift.
        XCTAssertEqual(ReachabilitySchedule.delay(afterFailures: 10_000), 30)
    }

    /// A machine that answers again after failing sends the check again,
    /// since its mount may be another server's, and whether it is this Mac's
    /// own is the check's to say (#883).
    @MainActor
    func testAMachineAnsweringAgainSendsTheThisMacCheckAgain() {
        let reachability = PlaceReachability()
        var asked: [String] = []
        reachability.onReachable = { asked.append($0) }
        // Offline twice: no answer yet to be an answer again after.
        reachability.recorded(false, for: id)
        reachability.recorded(false, for: id)
        XCTAssertEqual(asked, [])
        // The answer after those: the app is told once.
        reachability.recorded(true, for: id)
        XCTAssertEqual(asked, [id])
        XCTAssertTrue(reachability.isReachable(.machine(id)))
        // Each answer while it answers isn't another time.
        reachability.recorded(true, for: id)
        XCTAssertEqual(asked, [id])
        // Going away isn't one either.
        reachability.recorded(false, for: id)
        XCTAssertEqual(asked, [id])
        XCTAssertFalse(reachability.isReachable(.machine(id)))
        // A machine that answers the first time was never offline.
        let fresh = PlaceReachability()
        var first: [String] = []
        fresh.onReachable = { first.append($0) }
        fresh.recorded(true, for: id)
        XCTAssertEqual(first, [])
    }

    // MARK: server stopped caption (#1427)

    /// The page's rule: stopped after 30 s of the machine being down, and an
    /// answer ends the outage, so the next one has its own 30 s.
    @MainActor
    func testAMachineDownFor30SecondsHasItsServerStopped() {
        let reachability = PlaceReachability()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.recorded(false, for: id, at: t0)
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(29))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(30))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        // It stays stopped while the failures go on.
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(61))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        // An answer clears it, and a new outage starts its own clock.
        reachability.recorded(true, for: id, at: t0.addingTimeInterval(62))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(70))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(99))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(100))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
    }

    @MainActor
    func testAnAnswerInTheMiddleResetsTheClock() {
        let reachability = PlaceReachability()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.recorded(false, for: id, at: t0)
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(20))
        reachability.recorded(true, for: id, at: t0.addingTimeInterval(25))
        // 35 s after the first failure, but only 10 s into this outage.
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(30))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(35))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(60))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
    }

    @MainActor
    func testThisDeviceAndUnknownMachinesAreNeverServerStopped() {
        let reachability = PlaceReachability()
        XCTAssertFalse(reachability.isServerStopped(.thisDevice))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        // Another machine's outage isn't this one's.
        let other = "7A1D9E02-BBBB-4CCC-8DDD-0123456789AB"
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.recorded(false, for: other, at: t0)
        reachability.recorded(false, for: other, at: t0.addingTimeInterval(30))
        XCTAssertTrue(reachability.isServerStopped(.machine(other)))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        XCTAssertFalse(reachability.isServerStopped(.thisDevice))
    }

    /// A machine that is no longer watched forgets its outage, so it isn't
    /// stopped from the start when it is watched again.
    @MainActor
    func testUnwatchingAMachineClearsItsServerStopped() {
        let reachability = PlaceReachability(
            probe: { _, _ in
                // Never answers, so the poll's own records don't race the test.
                try? await Task.sleep(nanoseconds: 100_000_000_000)
                return false
            },
            sleep: { _ in }
        )
        reachability.watch([.machine(id)], on: server)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.recorded(false, for: id, at: t0)
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(30))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        reachability.watch([], on: server)
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        // The old outage's start is gone too: 10 s of a new one isn't 30.
        reachability.watch([.machine(id)], on: server)
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(40))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.watch([], on: nil)
    }

    // MARK: the page's server-stopped state (#1464)

    /// A reachability that watches `id` with a probe that never answers, so
    /// the poll's own records don't race the test.
    @MainActor
    private func watchingReachability() -> PlaceReachability {
        let reachability = PlaceReachability(
            probe: { _, _ in
                try? await Task.sleep(nanoseconds: 100_000_000_000)
                return false
            },
            sleep: { _ in }
        )
        reachability.watch([.machine(id)], on: server)
        return reachability
    }

    @MainActor
    func testThePageReportingItsServerStoppedMarksAWatchedMachineAtOnce() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.pageReported(serverStopped: true, for: id, at: t0)
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        XCTAssertFalse(reachability.isReachable(.machine(id)))
        // A poll that answers clears it, as before.
        reachability.recorded(true, for: id, at: t0.addingTimeInterval(1))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        XCTAssertTrue(reachability.isReachable(.machine(id)))
    }

    @MainActor
    func testThePageReportingItsServerBackClearsItAndTheClock() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.pageReported(serverStopped: true, for: id, at: t0)
        reachability.pageReported(serverStopped: false, for: id, at: t0.addingTimeInterval(5))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        // The stale clock (started at t0) is gone: a failed poll at t0+20
        // starts a new outage instead of marking it stopped, and that outage
        // counts its own 30 s (t0+50).
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(20))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(49))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(50))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
    }

    /// Failed polls after the page said stopped keep the mark: the outage's
    /// clock the page started isn't restarted by them.
    @MainActor
    func testAFailedPollWhileThePageSaysStoppedKeepsTheClock() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.pageReported(serverStopped: true, for: id, at: t0)
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(5))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(20))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
    }

    /// A last failure from before polling paused (#1474) doesn't make the
    /// next failed poll after the page said stopped start a new outage and
    /// drop the mark: the page's mark holds across the gap.
    @MainActor
    func testThePageReportingStoppedAfterAPollingGapKeepsTheMark() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let gap = ReachabilitySchedule.maxPollGapSeconds
        reachability.recorded(false, for: id, at: t0)
        let reported = t0.addingTimeInterval(gap + 60)
        reachability.pageReported(serverStopped: true, for: id, at: reported)
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: reported.addingTimeInterval(1))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        XCTAssertFalse(reachability.isReachable(.machine(id)))
    }

    /// The page says stopped at `t0`, then polling pauses twice and a poll
    /// fails after each pause (ganymede-ui#1493). Returns the last one's time.
    @MainActor
    private func reportStoppedThenFailAfterGaps(
        _ reachability: PlaceReachability, from t0: Date
    ) -> Date {
        let gap = ReachabilitySchedule.maxPollGapSeconds
        reachability.pageReported(serverStopped: true, for: id, at: t0)
        let first = t0.addingTimeInterval(gap + 60)
        reachability.recorded(false, for: id, at: first)
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        XCTAssertFalse(reachability.isReachable(.machine(id)))
        let second = first.addingTimeInterval(gap + 60)
        reachability.recorded(false, for: id, at: second)
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        return second
    }

    /// A failed poll, then another past the polling gap: a new outage, which
    /// isn't marked unless the page's mark still holds.
    @MainActor
    private func assertAGapStartsANewOutage(_ reachability: PlaceReachability, from start: Date) {
        reachability.recorded(false, for: id, at: start)
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        let later = start.addingTimeInterval(ReachabilitySchedule.maxPollGapSeconds + 60)
        reachability.recorded(false, for: id, at: later)
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
    }

    @MainActor
    func testThePagesMarkHoldsAcrossLaterPollingGaps() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        _ = reportStoppedThenFailAfterGaps(reachability, from: Date(timeIntervalSince1970: 1_000_000))
    }

    @MainActor
    func testAnAnsweringPollClearsThePagesMark() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let last = reportStoppedThenFailAfterGaps(reachability, from: Date(timeIntervalSince1970: 1_000_000))
        reachability.recorded(true, for: id, at: last.addingTimeInterval(1))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        assertAGapStartsANewOutage(reachability, from: last.addingTimeInterval(2))
    }

    @MainActor
    func testThePageReportingItsServerBackClearsThePagesMark() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let last = reportStoppedThenFailAfterGaps(reachability, from: Date(timeIntervalSince1970: 1_000_000))
        reachability.pageReported(serverStopped: false, for: id, at: last.addingTimeInterval(1))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        assertAGapStartsANewOutage(reachability, from: last.addingTimeInterval(2))
    }

    @MainActor
    func testUnwatchingAMachineForgetsThePagesMark() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let last = reportStoppedThenFailAfterGaps(reachability, from: Date(timeIntervalSince1970: 1_000_000))
        reachability.watch([], on: server)
        reachability.watch([.machine(id)], on: server)
        assertAGapStartsANewOutage(reachability, from: last.addingTimeInterval(1))
    }

    @MainActor
    func testAServerChangeForgetsThePagesMark() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let last = reportStoppedThenFailAfterGaps(reachability, from: Date(timeIntervalSince1970: 1_000_000))
        reachability.watch([.machine(id)], on: URL(string: "http://127.0.0.1:8124/?token=def")!)
        assertAGapStartsANewOutage(reachability, from: last.addingTimeInterval(1))
    }

    @MainActor
    func testThePageReportingIgnoresUnwatchedMachines() {
        let reachability = watchingReachability()
        defer { reachability.watch([], on: nil) }
        let other = "7A1D9E02-BBBB-4CCC-8DDD-0123456789AB"
        reachability.pageReported(serverStopped: true, for: other)
        XCTAssertFalse(reachability.isServerStopped(.machine(other)))
        XCTAssertNil(reachability.reachable[other])
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        // Nothing watched at all, as before the app's server is up.
        let idle = PlaceReachability()
        idle.pageReported(serverStopped: true, for: id)
        XCTAssertFalse(idle.isServerStopped(.machine(id)))
    }

    /// Polling that stopped (asleep, suspended, no server) isn't outage time:
    /// a failure after a longer gap starts a new outage.
    @MainActor
    func testAGapInPollingStartsANewOutage() {
        let reachability = PlaceReachability()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.recorded(false, for: id, at: t0)
        // 300 s later, the first failure after a resume: not 300 s down.
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(300))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        // Polls every 35 s or less keep the new outage going and flip it at 30 s.
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(329))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(330))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        // A gap after the flip clears it and starts over.
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(1_000))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
    }

    /// Another server's outage isn't this one's: a server change clears the
    /// clocks and flags of machines that are still watched.
    @MainActor
    func testAServerChangeClearsTheOutage() {
        let reachability = PlaceReachability(
            probe: { _, _ in
                try? await Task.sleep(nanoseconds: 100_000_000_000)
                return false
            },
            sleep: { _ in }
        )
        reachability.watch([.machine(id)], on: server)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.recorded(false, for: id, at: t0)
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(30))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        let other = URL(string: "http://127.0.0.1:8124/?token=def")!
        reachability.watch([.machine(id)], on: other)
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        // The clock is gone too: 10 s after the old start isn't 30.
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(40))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        reachability.watch([], on: nil)
    }

    /// A machine with a clock but no poll task (a tunnel drop records a
    /// failure for any machine) is cleared when `watch` doesn't list it.
    @MainActor
    func testAClockWithoutATaskIsClearedByWatch() {
        let reachability = PlaceReachability(
            probe: { _, _ in false },
            sleep: { _ in }
        )
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        reachability.recorded(false, for: id, at: t0)
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(30))
        XCTAssertTrue(reachability.isServerStopped(.machine(id)))
        reachability.watch([], on: nil)
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
        XCTAssertNil(reachability.reachable[id])
        // The clock is gone: a failure 10 s later starts a new outage.
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(40))
        reachability.recorded(false, for: id, at: t0.addingTimeInterval(69))
        XCTAssertFalse(reachability.isServerStopped(.machine(id)))
    }

    func testTheCaptionSaysReconnectingThenTheServerIsntRunning() {
        XCTAssertEqual(
            MachineOfflineCaption.text(machineName: "mini", serverStopped: false),
            "“mini” is offline. Reconnecting…")
        XCTAssertEqual(
            MachineOfflineCaption.text(machineName: nil, serverStopped: false),
            "The machine is offline. Reconnecting…")
        XCTAssertEqual(
            MachineOfflineCaption.text(machineName: "mini", serverStopped: true),
            "“mini”’s server isn't running.")
        XCTAssertEqual(
            MachineOfflineCaption.text(machineName: nil, serverStopped: true),
            "The server isn't running.")
    }

    /// The page's rule is `SERVER_STOPPED_AFTER_MS` in `src/lib/room-stopped.ts`
    /// (#1383); the sidebar waits as long.
    func testTheServerStoppedWaitMatchesThePages() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../web/src/lib/room-stopped.ts")
            .standardizedFileURL
        let source = try String(contentsOf: file, encoding: .utf8)
        let line = try XCTUnwrap(
            source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix("export const SERVER_STOPPED_AFTER_MS") },
            "SERVER_STOPPED_AFTER_MS not found in room-stopped.ts")
        let value = try XCTUnwrap(line.split(separator: "=").last)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ;"))
            .replacingOccurrences(of: "_", with: "")
        let ms = try XCTUnwrap(Double(value), "not a number: \(line)")
        XCTAssertEqual(ReachabilitySchedule.serverStoppedAfterSeconds, ms / 1000)
    }

    func testStatusIsAskedThroughTheMount() throws {
        let url = try XCTUnwrap(PlaceReachability.statusURL(id, server: server))
        XCTAssertEqual(url.path, "/machines/\(id)/api/status")
        XCTAssertEqual(url.port, 8123)
        // The app's token rides along, as the page's first load has it.
        XCTAssertEqual(query(url)["token"], "abc")
        XCTAssertNil(PlaceReachability.statusURL("../x", server: server))
    }

    // MARK: this Mac's own server (#883)

    func testThisMacsOwnServerIsThisDevicesPlaceThroughItsMount() {
        let here = Place.thisMac(id)
        XCTAssertTrue(here.isThisMac)
        XCTAssertTrue(here.isMachine)
        XCTAssertFalse(here.isThisDevice)
        XCTAssertEqual(here.machineID, id)
        XCTAssertEqual(here.mountPath, "/machines/\(id)/")
        XCTAssertTrue(here.indexesLocally)
        XCTAssertFalse(Place.machine(id).isThisMac)
        XCTAssertFalse(Place.thisDevice.isThisMac)
    }

    func testThisMacsWindowGetsWhatALocalWindowGetsButTheKernelLocation() {
        let here = Place.thisMac(id)
        for capability in Place.Capability.allCases {
            XCTAssertEqual(here.allows(capability), capability != .kernelLocation, "\(capability)")
            // The machine's settings change nothing for this Mac's own.
            for settings in [
                PlaceSettings(sharesName: true), PlaceSettings(sharesName: false),
                PlaceSettings(sharesName: false, usesDevice: true),
            ] {
                XCTAssertEqual(here.allows(capability, settings), here.allows(capability), "\(capability)")
            }
        }
        // The same handlers as this device's window.
        XCTAssertTrue(here.allows(.deviceLedger))
        XCTAssertTrue(here.allows(.deviceRemote))
        XCTAssertTrue(here.allows(.appLinks))
        XCTAssertEqual(here.handlerNames(PlaceSettings()), Place.thisDevice.handlerNames(PlaceSettings()))
        XCTAssertEqual(
            here.handlerNames(PlaceSettings(usesDevice: false)),
            Place.thisDevice.handlerNames(PlaceSettings(usesDevice: false)))
        XCTAssertTrue(here.tracksPageURL(PlaceSettings()))
        // Its dialogs are this device's: nothing in them names a machine.
        XCTAssertNil(here.asker { _ in "mini" })
        XCTAssertEqual(Place.machine(id).asker { _ in "mini" }, "mini")
    }

    /// A window's place is its remote's, and this Mac's own for the ids a
    /// check verified: the one production path a window, the place switcher
    /// and a menu read (#883). What a remote must name to be verified is
    /// `ThisMacVerifier`'s and `ThisMacServers`' (`ThisMacServersTests`).
    func testARemoteMakesThisMacsPlaceOnlyWhenTheCheckVerifiedIt() {
        let remote = Remote(name: "here", serverURL: "http://127.0.0.1:8888")
        XCTAssertEqual(
            Place(remote: remote, verified: [remote.id.uuidString]), .thisMac(remote.id.uuidString))
        XCTAssertEqual(Place(remote: remote, verified: []), .machine(remote.id.uuidString))
        XCTAssertEqual(Place(remote: remote), .machine(remote.id.uuidString))
        // A remote with no server is no place at all: it is for shells.
        XCTAssertNil(Place(remote: Remote(name: "box"), verified: []))
    }

    func testThisMacsTerminalsRunOnItAsAMachinesDo() {
        let remote = Remote(name: "here", serverURL: "http://127.0.0.1:8888")
        let here = Place.thisMac(remote.id.uuidString)
        XCTAssertEqual(
            here.terminalTarget(notebook: "a/nb.ipynb", fallbackFolder: "x", remotes: [remote]),
            .server(remote.id, folder: "a"))
        XCTAssertEqual(
            here.terminalTarget(notebook: nil, fallbackFolder: "x", remotes: [remote]),
            .server(remote.id, folder: "x"))
        // Its remote gone: nowhere to run one.
        XCTAssertNil(here.terminalTarget(notebook: nil, fallbackFolder: "x", remotes: []))
    }

    /// A relative app link opens against its server's root, as a machine's
    /// window's does, since the page's paths are from it (#883); an
    /// absolute one, `~`, `run`, `new` and x-callback answers are this
    /// device's, which the system's `AppURLHandler` resolves here.
    func testThisMacsRelativeOpenLinksOpenAgainstItsRoot() throws {
        let here = Place.thisMac(id)
        let open = try XCTUnwrap(URL(string: "ganymede://open?path=notes/a.ipynb"))
        XCTAssertEqual(here.machineLink(open), .notApp)
        XCTAssertTrue(here.opensExternally(open))
        XCTAssertEqual(here.linkAction(for: open, clicked: true), .openOnMachine(path: "notes/a.ipynb"))
        // The machine it would otherwise have been reads the same link as
        // its own, and so does this Mac's own server's: one relative path.
        XCTAssertEqual(Place.machine(id).linkAction(for: open, clicked: true), .openOnMachine(path: "notes/a.ipynb"))
        // The rest are this device's: the system opens the notebook as a
        // file on this Mac, and runs what was asked.
        for link in [
            "ganymede://open?path=/Users/me/a.ipynb",
            "ganymede://open?path=~/a.ipynb",
            "ganymede://open?path=../a.ipynb",
            "ganymede://run?path=a.ipynb",
            "ganymede://x-callback-url/run?path=a.ipynb&x-success=other%3A%2F%2Fx",
            "ganymede://open?path=a.ipynb&x-success=other%3A%2F%2Fx",
        ] {
            let url = try XCTUnwrap(URL(string: link))
            XCTAssertEqual(here.linkAction(for: url, clicked: true), .openExternally, link)
        }
        // A navigation nothing clicked loads here, as this device's does; a
        // machine's window drops it without a word (#868).
        XCTAssertEqual(here.linkAction(for: open, clicked: false), .allow)
        XCTAssertEqual(Place.machine(id).linkAction(for: open, clicked: false), .cancel)
    }

    /// A relative `open` link is read the same way for a machine's window
    /// and this Mac's own: nothing that would act on this device, or climb
    /// above the server's root, is opened there (#868, #883).
    func testRelativeOpenPathsThatClimbAreNoOnes() throws {
        for link in [
            "ganymede://open?path=/Users/me/a.ipynb",
            "ganymede://open?path=~/a.ipynb",
            "ganymede://open?path=../a.ipynb",
            "ganymede://open?path=a/../../b.ipynb",
            "ganymede://open?path=",
            "ganymede://open",
            "ganymede://run?path=a.ipynb",
            "ganymede://new?dir=a&name=b",
        ] {
            let url = try XCTUnwrap(URL(string: link))
            XCTAssertNil(Place.relativeOpenPath(url), link)
            XCTAssertEqual(Place.machine(id).machineLink(url), .refused, link)
            XCTAssertEqual(Place.machine(id).linkAction(for: url, clicked: true), .refuse, link)
        }
        XCTAssertEqual(
            Place.relativeOpenPath(try XCTUnwrap(URL(string: "ganymede://open?path=notes/a.ipynb"))),
            "notes/a.ipynb")
    }

    func testThisMacStaysOnItsMountAsAMachineDoes() throws {
        let here = Place.thisMac(id)
        func url(_ path: String) throws -> URL {
            try XCTUnwrap(URL(string: "http://127.0.0.1:8123" + path))
        }
        XCTAssertTrue(here.allowsFollowing(try url("/machines/\(id)/files/a.png")))
        XCTAssertTrue(here.allowsLoading(try url("/?kernels=server&machine=\(id)&open=/a.ipynb")))
        XCTAssertTrue(here.allowsLoading(try url("/machines/\(id)/files/a.png")))
        XCTAssertFalse(here.allowsLoading(try url("/?machine=other1")))
        XCTAssertFalse(here.allowsLoading(try url("/files/secret.txt")))
    }

    /// Its notebooks are this Mac's, under the server's `root_dir`: a
    /// notebook's path is joined to it, so Recents and Spotlight keep it
    /// (#883).
    func testThisMacsNotebooksAreFilesOnThisMac() throws {
        let root = URL(fileURLWithPath: "/Users/me/work", isDirectory: true)
        let body: [String: Any] = ["path": "notes/Io.ipynb", "dirty": false]
        let message = try XCTUnwrap(DocumentMessage(body: body, root: root, place: .thisMac(id)))
        XCTAssertEqual(message.file, URL(fileURLWithPath: "/Users/me/work/notes/Io.ipynb"))
        XCTAssertEqual(message.file?.isFileURL, true)
        XCTAssertEqual(DocumentEffects.of(message, previousFile: nil, wasDirty: false, in: .thisMac(id)).noteRecent, message.file)
        XCTAssertEqual(DocumentEffects.representedURL(for: message.file, in: .thisMac(id)), message.file)
        // A machine's file still isn't one.
        XCTAssertEqual(
            DocumentMessage(body: body, root: root, place: .machine(id))?.file,
            FolderEntry.machineURL(id, path: "notes/Io.ipynb"))
    }

    func testAFolderRestoredIsOneOfThisMacsOwn() throws {
        let url = try XCTUnwrap(FolderEntry.machineURL(id, path: "work"))
        XCTAssertTrue(FolderEntry.isLocation(url, in: .thisMac(id)))
        XCTAssertFalse(FolderEntry.isLocation(url, in: .thisMac("other2")))
    }

    func testTheSwitcherListsAVerifiedMachineAsThisMacs() {
        let mini = Remote(name: "mini", serverURL: "http://127.0.0.1:8888")
        let entries = Places.entries(
            remotes: [mini], thisDevice: "This Mac", mounting: true, verified: [mini.id.uuidString])
        XCTAssertEqual(entries.map(\.place), [.thisDevice, .thisMac(mini.id.uuidString)])
        // Its name stays its remote's: the badge says the rest.
        XCTAssertEqual(entries.map(\.title), ["This Mac", "mini"])
        // Unverified, it is a machine as before.
        XCTAssertEqual(
            Places.entries(remotes: [mini], thisDevice: "This Mac", mounting: true).map(\.place),
            [.thisDevice, .machine(mini.id.uuidString)])
    }

    func testAThisMacPlaceRoundTripsThroughCodable() throws {
        let data = try JSONEncoder().encode(Place.thisMac(id))
        XCTAssertEqual(try JSONDecoder().decode(Place.self, from: data), .thisMac(id))
    }

    /// A window opens this Mac's own server's root as it opens a machine's
    /// (#883).
    func testAThisMacWindowOpensItsRoot() {
        XCTAssertEqual(
            WindowTarget.root(of: .thisMac(id), device: URL(fileURLWithPath: "/Users/me")),
            WindowTarget.machine(id, path: "/", isFolder: true))
    }

    /// A window's place follows the check without the page being loaded
    /// under it (#883): an upgrade to this Mac's own server waits for the
    /// window's next load, and a downgrade applies at once, since the
    /// handlers the page was given must not outlive the verified server. A
    /// downgrade taken that way is held: a check that verifies the server
    /// again waits for the next load too.
    func testAWindowsPlaceUpgradesOnItsNextLoadAndDowngradesAtOnce() {
        let here = Place.thisMac(id)
        let machine = Place.machine(id)
        // The page loaded as a machine's, and the check now verifies it: the
        // window stays a machine's until it loads again, and is no machine's
        // once it does.
        XCTAssertEqual(Place.window(loaded: machine, current: here), machine)
        // This Mac's own server is gone: the window is a machine's now.
        XCTAssertEqual(Place.window(loaded: here, current: machine), machine)
        // The downgrade it took is held, as a machine's place now is: a check
        // that verifies the server again waits for the next load.
        let held = Place.window(loaded: here, current: machine)
        XCTAssertEqual(Place.window(loaded: held, current: here), held)
        // A page loaded at a place the app still finds: unchanged.
        XCTAssertEqual(Place.window(loaded: here, current: here), here)
        XCTAssertEqual(Place.window(loaded: .thisDevice, current: .thisDevice), .thisDevice)
        // Before a window's page is loaded at all, its place is the one the
        // app finds.
        XCTAssertEqual(Place.window(loaded: nil, current: machine), machine)
    }

    /// A link the page opens in a new window (`target="_blank"`,
    /// `window.open`) is read as a click's (#883): in this Mac's own server's
    /// window a relative `open` shows the notebook there, where the system
    /// would otherwise resolve it as a file on this Mac, and a machine's
    /// window still refuses one that names this device's files.
    func testANewWindowsLinkIsReadAsAClick() throws {
        let here = Place.thisMac(id)
        let open = try XCTUnwrap(URL(string: "ganymede://open?path=notes/a.ipynb"))
        XCTAssertEqual(here.newWindowAction(for: open), .openOnMachine(path: "notes/a.ipynb"))
        XCTAssertEqual(
            Place.machine(id).newWindowAction(for: open), .openOnMachine(path: "notes/a.ipynb"))
        // The rest go to the system in this Mac's own server's window, as
        // this device's do: an absolute path is a file on this Mac.
        for link in [
            "ganymede://open?path=/Users/me/a.ipynb",
            "ganymede://open?path=~/a.ipynb",
            "ganymede://open?path=../a.ipynb",
            "ganymede://run?path=a.ipynb",
        ] {
            let url = try XCTUnwrap(URL(string: link))
            XCTAssertEqual(here.newWindowAction(for: url), .openExternally, link)
            XCTAssertEqual(Place.thisDevice.newWindowAction(for: url), .openExternally, link)
        }
        // A machine's refuses one, with the notice, as a click does.
        XCTAssertEqual(
            Place.machine(id).newWindowAction(
                for: try XCTUnwrap(URL(string: "ganymede://open?path=/Users/me/a.ipynb"))),
            .refuse)
        // A web link opens in the browser, as a click's does, in either.
        let web = try XCTUnwrap(URL(string: "https://example.com/x"))
        XCTAssertEqual(here.newWindowAction(for: web), .openExternally)
        XCTAssertEqual(Place.machine(id).newWindowAction(for: web), .openExternally)
    }

    /// A window's page paths are from its own server's root (#883): this
    /// Mac's own server's `root_dir`, and the app server's root for every
    /// other place, so a recent console, a save and the page's recents name
    /// the same folders.
    /// Only a downgrade is taken by the web view a window has (#883), so
    /// the page keeps its unsaved edits; an upgrade, even back to the place
    /// it was downgraded from, waits for another web view on a load.
    func testOnlyADowngradeIsTakenInPlace() {
        XCTAssertTrue(Place.thisMac(id).takesInPlace(.machine(id)))
        XCTAssertFalse(Place.machine(id).takesInPlace(.thisMac(id)))
        XCTAssertFalse(Place.thisDevice.takesInPlace(.machine(id)))
        XCTAssertFalse(Place.machine(id).takesInPlace(.thisDevice))
    }

    /// A remote saved with another address or token is mounted again, and
    /// a remote that is gone is unmounted: each loses its this-Mac trust
    /// first (#883). One saved as it was keeps its mount and its trust.
    func testARemoteEditedOrRemovedIsTheOneWhoseTrustGoes() {
        let mounted = ["same": "http://127.0.0.1:8888|t", "moved": "http://127.0.0.1:8888|t",
                       "rekeyed": "http://127.0.0.1:8888|t", "gone": "http://127.0.0.1:8888|t"]
        let wanted: [String: (url: String, token: String)] = [
            "same": ("http://127.0.0.1:8888", "t"), "moved": ("http://127.0.0.1:9999", "t"),
            "rekeyed": ("http://127.0.0.1:8888", "u"), "new": ("http://127.0.0.1:8888", "t"),
        ]
        let changes = MachineMounts.changes(mounted: mounted, wanted: wanted)
        XCTAssertEqual(changes.removed, ["gone"])
        XCTAssertEqual(changes.remounted, ["moved", "new", "rekeyed"])
    }

    func testAPagePathIsUnderTheWindowsOwnRoot() {
        let server = URL(fileURLWithPath: "/", isDirectory: true)
        let work = URL(fileURLWithPath: "/Users/me/work", isDirectory: true)
        let here = Place.thisMac(id)
        XCTAssertEqual(here.pageRoot(thisMac: work, server: server), PageRoot(url: work))
        // Every other place's page is the app server's, whose root is this
        // Mac's, whatever a this-Mac server is rooted at.
        XCTAssertEqual(Place.machine(id).pageRoot(thisMac: work, server: server), PageRoot(url: server))
        XCTAssertEqual(Place.thisDevice.pageRoot(thisMac: work, server: server), PageRoot(url: server))
        // The check that verified it is gone: the app's own root, which is
        // what a window of no this-Mac place has.
        XCTAssertEqual(here.pageRoot(thisMac: nil, server: server), PageRoot(url: server))
        let root = here.pageRoot(thisMac: work, server: server)
        XCTAssertEqual(root.file("notes/Io.ipynb"), work.appendingPathComponent("notes/Io.ipynb"))
        // The window's `document` message is read against the same root as
        // the ledger's notebook paths (`received(document:)`).
        XCTAssertEqual(
            DocumentMessage(body: ["path": "notes/Io.ipynb", "dirty": false], root: root.url, place: here)?.file,
            work.appendingPathComponent("notes/Io.ipynb"))
        XCTAssertEqual(
            root.files(["a.ipynb", "notes/b.ipynb"]),
            [work.appendingPathComponent("a.ipynb"), work.appendingPathComponent("notes/b.ipynb")])
        // File › Open Recent Console opens a recent console's folder there:
        // the page named it from its own server's root.
        let session = UUID()
        XCTAssertEqual(
            TabRequest.duckdbConsole(folder: "notes", session: session).target(root: root.url),
            .console(folder: work.appendingPathComponent("notes", isDirectory: true), id: session))
    }
}
