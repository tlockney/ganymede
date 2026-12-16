import XCTest

/// `ganymede://open?server=…&path=…` (#1385): parsing the server and the
/// API path, and matching the server against the connected machines.
final class RemoteLinkTests: XCTestCase {
    private func key(_ text: String, ignoringUserInfo: Bool = false) -> RemoteServerKey? {
        RemoteServerKey.parse(text, ignoringUserInfo: ignoringUserInfo)
    }

    private func remote(_ name: String, _ url: String) -> Remote {
        Remote(name: name, serverURL: url)
    }

    // MARK: Server keys

    func testDefaultPortsAreFilledIn() {
        XCTAssertEqual(key("http://h")?.port, 80)
        XCTAssertEqual(key("https://h")?.port, 443)
        XCTAssertEqual(key("https://h:443"), key("https://h"))
        XCTAssertEqual(key("http://h:80/"), key("http://h"))
        XCTAssertNotEqual(key("https://h:8443"), key("https://h"))
        XCTAssertNotEqual(key("http://h:443"), key("https://h"))
    }

    func testSchemeAndHostIgnoreCase() {
        XCTAssertEqual(key("HTTPS://Box.Example.COM"), key("https://box.example.com"))
    }

    func testTrailingSlashesAndBasePath() {
        XCTAssertEqual(key("https://h/lab/"), key("https://h/lab"))
        XCTAssertEqual(key("https://h//lab//"), key("https://h/lab"))
        XCTAssertEqual(key("https://h/lab")?.basePath, "lab")
        XCTAssertEqual(key("https://h/")?.basePath, "")
        XCTAssertNotEqual(key("https://h/lab"), key("https://h"))
        // The path's case matters; the host's doesn't.
        XCTAssertNotEqual(key("https://h/Lab"), key("https://h/lab"))
    }

    func testQueryAndFragmentAreIgnored() {
        XCTAssertEqual(key("https://h/?token=abc#x"), key("https://h"))
    }

    func testIPv6Host() {
        XCTAssertEqual(key("http://[::1]:8888")?.port, 8888)
        XCTAssertEqual(key("http://[FE80::1]:8888"), key("http://[fe80::1]:8888/"))
        XCTAssertNotNil(key("http://[::1]"))
        XCTAssertEqual(key("http://[::1]")?.host, key("http://[::1]:80")?.host)
    }

    func testRefusedServers() {
        for text in [
            "", "   ", "ftp://h", "file:///tmp", "javascript:alert(1)", "ganymede://open", "h:8888",
            "//h", "https://", "https:///x", "https://h:0", "https://h:99999", "/lab",
        ] {
            XCTAssertNil(key(text), text)
        }
    }

    func testUserInfoIsRefusedInLinksButIgnoredInSavedMachines() {
        XCTAssertNil(key("https://user:pw@h"))
        XCTAssertNil(key("https://user@h"))
        XCTAssertEqual(key("https://user:pw@h", ignoringUserInfo: true), key("https://h"))
    }

    // MARK: API paths

    func testAPIPath() {
        XCTAssertEqual(RemoteLink.apiPath("a/b.ipynb"), "a/b.ipynb")
        XCTAssertEqual(RemoteLink.apiPath("/a/b.ipynb"), "a/b.ipynb")
        XCTAssertEqual(RemoteLink.apiPath("My Notes/a & b.ipynb"), "My Notes/a & b.ipynb")
        XCTAssertEqual(RemoteLink.apiPath("a..b/c.ipynb"), "a..b/c.ipynb")
    }

    func testRefusedAPIPaths() {
        for text in [
            "", "/", "//", "//a.ipynb", "../a.ipynb", "a/../b.ipynb", "/a/..", "./a.ipynb", "a/./b",
            "a/%2e%2e/b", "%2E%2E/a", "a\\b.ipynb", "a%5Cb", "a/", "a\nb", "a\u{0}b",
        ] {
            XCTAssertNil(RemoteLink.apiPath(text), text)
        }
    }

    // MARK: Links

    func testInitKeepsTheServerAsWrittenTrimmed() throws {
        let link = try RemoteLink(server: " https://Box:8443/lab/ ", path: "/n/a.ipynb")
        XCTAssertEqual(link.server, "https://Box:8443/lab/")
        XCTAssertEqual(link.path, "n/a.ipynb")
        XCTAssertEqual(link.key, key("https://box:8443/lab"))
    }

    func testInitErrors() {
        func fails(_ server: String, _ path: String) -> AppURLError? {
            do { _ = try RemoteLink(server: server, path: path); return nil } catch { return error as? AppURLError }
        }
        XCTAssertEqual(fails("ftp://h", "a.ipynb"), .noMachine("ftp://h"))
        XCTAssertEqual(fails("https://u:p@h", "a.ipynb"), .noMachine("https://u:p@h"))
        XCTAssertEqual(fails("", "a.ipynb"), .badValue("server", ""))
        XCTAssertEqual(fails("https://h", "../a.ipynb"), .badValue("notebook", "../a.ipynb"))
        XCTAssertEqual(fails("https://h", ""), .badValue("notebook", ""))
        XCTAssertEqual(
            AppURLError.noMachine("https://h").errorDescription,
            "No connected machine uses https://h. Add it in Settings › Remotes to open this notebook."
        )
    }

    // MARK: Matching

    func testMatchComparesNormalisedAddresses() throws {
        let box = remote("Box", "HTTPS://Box.example.com/lab/?token=t")
        let other = remote("Other", "https://other.example.com")
        let remotes = [other, box]
        for server in [
            "https://box.example.com/lab", "https://box.example.com:443/lab/", "https://BOX.example.com/lab",
        ] {
            let link = try RemoteLink(server: server, path: "a.ipynb")
            XCTAssertEqual(RemoteLink.match(link, in: remotes)?.id, box.id, server)
        }
    }

    func testNoMatchWhenAnythingDiffers() throws {
        let remotes = [remote("Box", "https://box.example.com/lab")]
        for server in [
            "http://box.example.com/lab", "https://box.example.com", "https://box.example.com/lab/x",
            "https://box.example.com:8443/lab", "https://box2.example.com/lab",
        ] {
            let link = try RemoteLink(server: server, path: "a.ipynb")
            XCTAssertNil(RemoteLink.match(link, in: remotes), server)
        }
    }

    func testFirstMachineInListOrderWins() throws {
        let first = remote("One", "http://h:8888")
        let second = remote("Two", "http://h:8888/")
        let link = try RemoteLink(server: "http://h:8888", path: "a.ipynb")
        XCTAssertEqual(RemoteLink.match(link, in: [first, second])?.id, first.id)
        XCTAssertEqual(RemoteLink.match(link, in: [second, first])?.id, second.id)
    }

    func testRemotesWithoutAServerURLNeverMatch() throws {
        var ssh = Remote(name: "SSH")
        ssh.ssh = Remote.SSH(host: "h")
        let link = try RemoteLink(server: "http://h", path: "a.ipynb")
        XCTAssertNil(RemoteLink.match(link, in: [ssh, remote("Empty", "")]))
        XCTAssertNil(RemoteLink.match(link, in: []))
    }

    func testAStockJupyterServerMatches() throws {
        var jupyter = remote("Jupyter", "http://nas:8888")
        jupyter.signIn = .password
        let link = try RemoteLink(server: "http://nas:8888/", path: "a.ipynb")
        XCTAssertEqual(RemoteLink.match(link, in: [jupyter])?.id, jupyter.id)
    }

    // MARK: Opening: the Mac's window, iPad's tab, iPhone's page

    #if os(macOS)
    func testTheMacOpensTheMatchingMachinesFile() throws {
        let other = remote("Other", "https://other.example.com")
        let box = remote("Box", "https://box.example.com/lab")
        let link = try RemoteLink(server: "https://BOX.example.com:443/lab/", path: "/My Notes/a.ipynb")
        XCTAssertEqual(
            RemoteLink.windowTarget(for: link, in: [other, box]),
            .machineFile(machine: box.id.uuidString, path: "/My Notes/a.ipynb")
        )
        XCTAssertNil(RemoteLink.windowTarget(for: link, in: [other]))
        XCTAssertNil(RemoteLink.windowTarget(for: link, in: []))
    }
    #endif

    func testIPadOpensATabOfTheMachinesPlace() throws {
        let box = remote("Box", "https://box.example.com")
        let opening = try XCTUnwrap(MachineOpening.decide(box, path: "n/a.ipynb", tabbed: true))
        XCTAssertEqual(opening.surface, .tab)
        XCTAssertEqual(opening.place, .machine(box.id.uuidString))
        XCTAssertEqual(opening.machineID, box.id.uuidString)
        XCTAssertEqual(opening.path, "n/a.ipynb")
    }

    func testIPhoneSwitchesToTheMachinesPage() throws {
        let box = remote("Box", "https://box.example.com")
        let opening = try XCTUnwrap(MachineOpening.decide(box, path: "n/a.ipynb", tabbed: false))
        XCTAssertEqual(opening.surface, .page)
        XCTAssertEqual(opening.place, .machine(box.id.uuidString))
        XCTAssertEqual(opening.path, "n/a.ipynb")
    }

    func testNoOpeningForARemoteThatIsNoMachine() {
        XCTAssertNil(MachineOpening.decide(Remote(name: "None"), path: "a.ipynb", tabbed: true))
    }
}
