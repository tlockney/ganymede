#if os(macOS)
import Darwin
import Foundation
import XCTest

/// Unit tests for multi-server Ganymede discovery, file-hygiene checks,
/// loopback socket verification, and LaunchAgent vs Other Servers
/// disambiguation (#1091).
final class MenuBarDiscoveryTests: XCTestCase {
    private let team = "ABCDE12345"
    private let helper = BackgroundServer.helperIdentifier
    private let helperPath = "/Applications/Ganymede.app/Contents/Helpers/ganymede"
    private let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("menubar-discovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private struct FakeProbe: ThisMacProbe {
        var teamIdentifier: String? = "ABCDE12345"
        var helperIdentifier: String? = BackgroundServer.helperIdentifier
        var helperPath: String? = "/Applications/Ganymede.app/Contents/Helpers/ganymede"
        var bundledVersion: String? = "0.18.0"
        var running: Set<Int32> = []
        var paths: [Int32: String] = [:]
        var signatures: [Int32: (team: String, identifier: String)] = [:]
        var listeners: [Int32: [(host: String, port: Int)]] = [:]
        var parentPIDs: [Int32: Int32] = [:]

        func infoFiles(in directory: URL) -> [URL] { AppMCP.serverInfoFiles(in: directory) }
        func isRunning(_ pid: Int32) -> Bool { running.contains(pid) }
        func executablePath(of pid: Int32) -> String? { paths[pid] }

        func hasSignature(pid: Int32, team: String, identifier: String) -> Bool {
            guard let sig = signatures[pid] else { return false }
            return sig.team == team && sig.identifier == identifier
        }

        func isListening(pid: Int32, port: Int, host: String) -> Bool {
            (listeners[pid] ?? []).contains { $0.port == port && $0.host == host }
        }

        func isListeningOnWildcard(pid: Int32, port: Int) -> Bool {
            (listeners[pid] ?? []).contains {
                $0.port == port && ThisMacServer.isWildcardAddress($0.host)
            }
        }

        func parentPID(of pid: Int32) -> Int32? { parentPIDs[pid] }
    }

    @discardableResult
    private func writeInfo(
        pid: Int32,
        port: Int = 8888,
        url: String? = nil,
        hostname: String = "127.0.0.1",
        rootDir: String = "/Users/me",
        token: String = "tok",
        version: String? = "0.18.0",
        role: String? = nil,
        extra: [String: Any] = [:],
        permissions: Int = 0o600,
        name: String? = nil
    ) throws -> URL {
        var fields: [String: Any] = [
            "url": url ?? "http://127.0.0.1:\(port)/",
            "hostname": hostname,
            "port": port,
            "sock": "",
            "secure": false,
            "base_url": "/",
            "token": token,
            "root_dir": rootDir,
            "password": false,
            "pid": Int(pid),
            "version": "2.21.1",
        ]
        if let version { fields["ganymede_version"] = version }
        if let role { fields["role"] = role }
        for (key, value) in extra { fields[key] = value }

        let file = directory.appendingPathComponent(name ?? "jpserver-\(pid).json")
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        try data.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
        return file
    }

    // MARK: File hygiene rejections

    func testFileHygieneRejectsSymlinksBadPermissionsOversizeAndWrongOwner() throws {
        // 1. Symlink to a valid 0600 info file -> rejected with .symlink.
        let realTarget = directory.appendingPathComponent("real-target.json")
        let validData = try JSONSerialization.data(withJSONObject: [
            "url": "http://127.0.0.1:8888/", "hostname": "127.0.0.1", "port": 8888,
            "token": "t", "root_dir": "/Users/me", "pid": 1001, "ganymede_version": "0.18.0",
        ])
        try validData.write(to: realTarget)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: realTarget.path)
        let symlinkFile = directory.appendingPathComponent("jpserver-1001.json")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: realTarget)

        // 2. Group/world-readable permissions (0644, 0640) -> .insecurePermissions.
        let worldReadable = try writeInfo(pid: 1002, port: 8889, permissions: 0o644)
        let groupReadable = try writeInfo(pid: 1003, port: 8890, permissions: 0o640)

        // 3. Oversize file (> 64 KiB) -> .fileTooLarge.
        let oversize = directory.appendingPathComponent("jpserver-1004.json")
        let largeData = Data(repeating: UInt8(ascii: " "), count: Int(MenuBarServerDiscovery.maxInfoFileBytes) + 1)
        try largeData.write(to: oversize)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: oversize.path)

        // 4. Directory masquerading as jpserver-*.json -> .notRegularFile.
        let dirAsFile = directory.appendingPathComponent("jpserver-1005.json")
        try FileManager.default.createDirectory(
            at: dirAsFile, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var probe = FakeProbe()
        probe.running = [1001, 1002, 1003, 1004, 1005]
        probe.listeners = [
            1001: [("127.0.0.1", 8888)],
            1002: [("127.0.0.1", 8889)],
            1003: [("127.0.0.1", 8890)],
        ]

        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe()).scan(in: directory, homeDirectory: home)
        XCTAssertNil(result.primaryBackground)
        XCTAssertEqual(result.otherServers, [])

        let reasonsByName = Dictionary(uniqueKeysWithValues: result.rejected.map {
            ($0.file.lastPathComponent, $0.reason)
        })
        XCTAssertEqual(reasonsByName[symlinkFile.lastPathComponent], .symlink)
        XCTAssertEqual(reasonsByName[worldReadable.lastPathComponent], .insecurePermissions)
        XCTAssertEqual(reasonsByName[groupReadable.lastPathComponent], .insecurePermissions)
        XCTAssertEqual(reasonsByName[oversize.lastPathComponent], .fileTooLarge)
        XCTAssertEqual(reasonsByName[dirAsFile.lastPathComponent], .notRegularFile)

        // 5. Wrong owner UID check via SystemMenuBarFileSystem(expectedUID:).
        let ownedFile = try writeInfo(pid: 1006, port: 8891, permissions: 0o600)
        let wrongOwnerFS = SystemMenuBarFileSystem(expectedUID: getuid() &+ 1)
        if case .failure(let reason) = wrongOwnerFS.readPrivateInfoFile(at: ownedFile) {
            XCTAssertEqual(reason, .wrongOwner)
        } else {
            XCTFail("expected .wrongOwner rejection")
        }
    }

    // MARK: Non-Ganymede, embedded app, dead PID, wildcard, non-loopback, and socket mismatch

    func testDiscoveryRejectsNonGanymedeEmbeddedDeadWildcardNonLoopbackAndUnbound() throws {
        // Plain jupyter_server (no ganymede_version) -> .notGanymede.
        let jupyter = try writeInfo(pid: 2001, port: 8881, version: nil)
        // Ganymede.app embedded server -> .appEmbeddedServer.
        let embedded = try writeInfo(pid: 2002, port: 8882, extra: [AppMCP.appMarker: true])
        // Dead PID -> .deadProcess.
        let dead = try writeInfo(pid: 2003, port: 8883)
        // Wildcard hostname even when URL and listening socket are 127.0.0.1 -> .wildcardBind
        // (proves the hostname/url wildcard pre-check independently of socket inspection).
        let wildcardHost = try writeInfo(pid: 2004, port: 8884, url: "http://127.0.0.1:8884/", hostname: "0.0.0.0")
        // Wildcard listening socket -> .wildcardBind.
        let wildcardSocket = try writeInfo(pid: 2005, port: 8885)
        // Non-loopback IP -> .nonLoopbackAddress.
        let nonLoopback = try writeInfo(pid: 2006, port: 8886, url: "http://192.168.1.10:8886/", hostname: "192.168.1.10")
        // Socket-owner mismatch -> .notListening.
        let notListening = try writeInfo(pid: 2007, port: 8887)
        // URL carrying userinfo -> .incompleteServerInfo.
        let userinfo = try writeInfo(pid: 2008, port: 8888, url: "http://user:pass@127.0.0.1:8888/")
        // URL omitting explicit port -> .incompleteServerInfo.
        let missingURLPort = try writeInfo(pid: 2009, port: 8889, url: "http://127.0.0.1/")
        // Non-wildcard `localhost` name (must be literal 127.0.0.1 or ::1) -> .nonLoopbackAddress.
        let localhostNonWildcard = try writeInfo(pid: 2010, port: 8890, url: "http://localhost:8890/", hostname: "localhost")
        // JSON boolean `pid: true` must not coerce to pid 1 -> .incompleteServerInfo.
        let booleanPID = try writeInfo(pid: 2011, port: 8891, extra: ["pid": true], name: "jpserver-2011.json")
        // Declared `port` mismatching URL port -> .incompleteServerInfo.
        let portMismatch = try writeInfo(
            pid: 2012, port: 8892, url: "http://127.0.0.1:8892/",
            extra: ["port": 9999], name: "jpserver-2012.json"
        )
        // JSON boolean `port: true` must not coerce to integer port 1 -> .incompleteServerInfo.
        let booleanPort = try writeInfo(
            pid: 2013, port: 1, url: "http://127.0.0.1:1/",
            extra: ["port": true], name: "jpserver-2013.json"
        )

        var probe = FakeProbe()
        probe.running = [1, 2001, 2002, 2004, 2005, 2006, 2007, 2008, 2009, 2010, 2012, 2013]
        probe.listeners = [
            1: [("127.0.0.1", 8891)],
            2001: [("127.0.0.1", 8881)],
            2002: [("127.0.0.1", 8882)],
            2004: [("127.0.0.1", 8884)],
            2005: [("0.0.0.0", 8885)],
            2006: [("192.168.1.10", 8886)],
            2007: [("127.0.0.1", 9999)],
            2008: [("127.0.0.1", 8888)],
            2009: [("127.0.0.1", 8889)],
            2010: [("127.0.0.1", 8890)],
            2012: [("127.0.0.1", 8892)],
            2013: [("127.0.0.1", 1)],
        ]

        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe()).scan(in: directory, homeDirectory: home)
        XCTAssertNil(result.primaryBackground)
        XCTAssertEqual(result.otherServers, [])

        let reasons = Dictionary(uniqueKeysWithValues: result.rejected.map {
            ($0.file.lastPathComponent, $0.reason)
        })
        XCTAssertEqual(reasons[jupyter.lastPathComponent], .notGanymede)
        XCTAssertEqual(reasons[embedded.lastPathComponent], .appEmbeddedServer)
        XCTAssertEqual(reasons[dead.lastPathComponent], .deadProcess)
        XCTAssertEqual(reasons[wildcardHost.lastPathComponent], .wildcardBind)
        XCTAssertEqual(reasons[wildcardSocket.lastPathComponent], .wildcardBind)
        XCTAssertEqual(reasons[nonLoopback.lastPathComponent], .nonLoopbackAddress)
        XCTAssertEqual(reasons[notListening.lastPathComponent], .notListening)
        XCTAssertEqual(reasons[userinfo.lastPathComponent], .incompleteServerInfo)
        XCTAssertEqual(reasons[missingURLPort.lastPathComponent], .incompleteServerInfo)
        XCTAssertEqual(reasons[localhostNonWildcard.lastPathComponent], .nonLoopbackAddress)
        XCTAssertEqual(reasons[booleanPID.lastPathComponent], .incompleteServerInfo)
        XCTAssertEqual(reasons[portMismatch.lastPathComponent], .incompleteServerInfo)
        XCTAssertEqual(reasons[booleanPort.lastPathComponent], .incompleteServerInfo)
    }

    // MARK: Primary LaunchAgent vs Other Servers disambiguation

    func testExplicitBackgroundRoleWinsOverManualBundledServer() throws {
        try writeInfo(pid: 3001, port: 8888, rootDir: "/Users/me", role: "background")
        try writeInfo(pid: 3002, port: 8891, rootDir: "/Users/me/src/fremont")

        var probe = FakeProbe()
        probe.running = [3001, 3002]
        probe.paths = [3001: helperPath, 3002: helperPath]
        probe.signatures = [3001: (team, helper), 3002: (team, helper)]
        probe.listeners = [
            3001: [("127.0.0.1", 8888)],
            3002: [("127.0.0.1", 8891)],
        ]
        probe.parentPIDs = [3001: 1, 3002: 500]

        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe()).scan(
            in: directory, preferredRoot: URL(fileURLWithPath: "/Users/me/src/fremont"), homeDirectory: home
        )
        XCTAssertEqual(result.primaryBackground?.pid, 3001)
        XCTAssertEqual(result.primaryBackground?.kind, .primaryBackground)
        XCTAssertEqual(result.primaryBackground?.isVerifiedBundled, true)
        XCTAssertEqual(result.otherServers.map(\.pid), [3002])
        XCTAssertEqual(result.otherServers.first?.kind, .otherLocal)
        XCTAssertEqual(result.otherServers.first?.menuTitle(homeDirectory: home), "fremont (:8891)")
        XCTAssertEqual(result.otherServers.first?.subtitle(homeDirectory: home), "~/src/fremont · v0.18.0")
    }

    func testLaunchdParentPIDDisambiguatesPrimaryFromManualBundledAndExternalServers() throws {
        // 4001: LaunchAgent bundled helper (PPID 1, no explicit role yet)
        try writeInfo(pid: 4001, port: 8888, rootDir: "/Users/me", version: "0.18.0")
        // 4002: Manually started ~/.local/bin/ganymede (same bundled helper, shell PPID 500)
        try writeInfo(pid: 4002, port: 8891, rootDir: "/Users/me/src/fremont", version: "0.18.0")
        // 4003: Homebrew / cargo ganymede serve (different path & unsigned/other signature)
        try writeInfo(pid: 4003, port: 8892, rootDir: "/Users/me/src/alpha", version: "0.17.5")
        // 4004: Outdated bundled helper (version mismatch)
        try writeInfo(pid: 4004, port: 8893, rootDir: "/Users/me/src/legacy", version: "0.17.0")

        // Valid 0600 companion open.html for 4002; insecure 0644 companion for 4003.
        let goodOpen = directory.appendingPathComponent("jpserver-4002-open.html")
        try Data("<html>ok</html>".utf8).write(to: goodOpen)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: goodOpen.path)

        let badOpen = directory.appendingPathComponent("jpserver-4003-open.html")
        try Data("<html>world-readable</html>".utf8).write(to: badOpen)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: badOpen.path)

        var probe = FakeProbe()
        probe.running = [4001, 4002, 4003, 4004]
        probe.paths = [
            4001: helperPath,
            4002: helperPath,
            4003: "/opt/homebrew/bin/ganymede",
            4004: helperPath,
        ]
        probe.signatures = [
            4001: (team, helper),
            4002: (team, helper),
            4004: (team, helper),
        ]
        probe.listeners = [
            4001: [("127.0.0.1", 8888)],
            4002: [("127.0.0.1", 8891)],
            4003: [("127.0.0.1", 8892)],
            4004: [("127.0.0.1", 8893)],
        ]
        probe.parentPIDs = [4001: 1, 4002: 500, 4003: 500, 4004: 1]

        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe()).scan(in: directory, homeDirectory: home)

        XCTAssertEqual(result.primaryBackground?.pid, 4001)
        XCTAssertEqual(result.mismatchedBundled.map(\.pid), [4004])

        // Other servers are sorted alphabetically by displayName: alpha, fremont, legacy.
        XCTAssertEqual(result.otherServers.map(\.pid), [4003, 4002, 4004])

        let alpha = result.otherServers[0]
        XCTAssertFalse(alpha.isVerifiedBundled)
        XCTAssertFalse(alpha.isVersionMismatched)
        XCTAssertNil(alpha.openHTMLURL) // 0644 companion rejected

        let fremont = result.otherServers[1]
        XCTAssertTrue(fremont.isVerifiedBundled)
        XCTAssertFalse(fremont.isVersionMismatched)
        XCTAssertEqual(fremont.openHTMLURL?.resolvingSymlinksInPath(), goodOpen.resolvingSymlinksInPath())

        let legacy = result.otherServers[2]
        XCTAssertFalse(legacy.isVerifiedBundled)
        XCTAssertTrue(legacy.isVersionMismatched)
        XCTAssertEqual(
            legacy.subtitle(homeDirectory: home, bundledVersion: "0.18.0"),
            "~/src/legacy · v0.17.0 (app v0.18.0)"
        )
    }

    func testManualBundledServerAloneWithShellPPIDStaysInOtherServers() throws {
        try writeInfo(pid: 5001, port: 8891, rootDir: "/Users/me/src/fremont")

        var probe = FakeProbe()
        probe.running = [5001]
        probe.paths = [5001: helperPath]
        probe.signatures = [5001: (team, helper)]
        probe.listeners = [5001: [("127.0.0.1", 8891)]]
        probe.parentPIDs = [5001: 777] // User shell, not launchd (1)

        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe()).scan(in: directory, homeDirectory: home)
        XCTAssertNil(result.primaryBackground)
        XCTAssertEqual(result.otherServers.map(\.pid), [5001])
    }

    func testNilParentPIDFallsBackToPrimaryServerSelection() throws {
        try writeInfo(pid: 6001, port: 8888, rootDir: "/Users/me")

        var probe = FakeProbe()
        probe.running = [6001]
        probe.paths = [6001: helperPath]
        probe.signatures = [6001: (team, helper)]
        probe.listeners = [6001: [("127.0.0.1", 8888)]]
        // parentPIDs left empty -> returns nil

        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe()).scan(in: directory, homeDirectory: home)
        XCTAssertEqual(result.primaryBackground?.pid, 6001)
        XCTAssertEqual(result.otherServers, [])
    }

    func testIPv6LoopbackOtherServerIsAccepted() throws {
        try writeInfo(
            pid: 7001, port: 8895,
            url: "http://[::1]:8895/", hostname: "::1",
            rootDir: "/Users/me/src/ipv6", token: ""
        )

        var probe = FakeProbe()
        probe.running = [7001]
        probe.listeners = [7001: [("::1", 8895)]]

        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe()).scan(in: directory, homeDirectory: home)
        XCTAssertNil(result.primaryBackground)
        XCTAssertEqual(result.otherServers.map(\.pid), [7001])
        XCTAssertEqual(result.otherServers.first?.endpoint.token, "")
    }

    // MARK: System probe helpers

    func testSystemProbeParentPIDMatchesCurrentProcessParent() {
        let probe = SystemThisMacProbe(bundledTool: nil)
        XCTAssertEqual(probe.parentPID(of: getpid()), getppid())
        XCTAssertNil(probe.parentPID(of: 0))
    }

    func testEnclosingAppBundledToolResolvesFromMainAppAndNestedHelper() throws {
        let appRoot = directory.appendingPathComponent("Ganymede.app", isDirectory: true)
        let helpersDir = appRoot.appendingPathComponent("Contents/Helpers", isDirectory: true)
        let helperApp = helpersDir.appendingPathComponent("GanymedeMenuBar.app", isDirectory: true)
        try FileManager.default.createDirectory(at: helperApp, withIntermediateDirectories: true)

        let cli = helpersDir.appendingPathComponent("ganymede")
        try Data("#!/bin/sh\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

        XCTAssertEqual(SystemThisMacProbe.enclosingAppBundledTool(for: appRoot), cli.standardizedFileURL)
        XCTAssertEqual(SystemThisMacProbe.enclosingAppBundledTool(for: helperApp), cli.standardizedFileURL)
        XCTAssertNil(SystemThisMacProbe.enclosingAppBundledTool(for: directory))
    }

    func testSystemProbeBundledVersionCachesPerToolPathAndReturnsNilForMissingTool() throws {
        let toolA = directory.appendingPathComponent("ganymede-a")
        let toolB = directory.appendingPathComponent("ganymede-b")
        try Data("#!/bin/sh\necho 'ganymede 0.18.1'\n".utf8).write(to: toolA)
        try Data("#!/bin/sh\necho 'ganymede 0.19.2'\n".utf8).write(to: toolB)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolA.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolB.path)

        XCTAssertEqual(SystemThisMacProbe(bundledTool: toolA).bundledVersion, "0.18.1")
        XCTAssertEqual(SystemThisMacProbe(bundledTool: toolB).bundledVersion, "0.19.2")
        XCTAssertNil(SystemThisMacProbe(bundledTool: nil).bundledVersion)
    }

    func testThisMacVerifierReadAndScanPreserveRole() throws {
        let file = try writeInfo(pid: 7501, port: 8896, rootDir: "/Users/me", role: "background")
        XCTAssertEqual(ThisMacVerifier.read(file)?.role, "background")

        var probe = FakeProbe()
        probe.running = [7501]
        probe.paths = [7501: helperPath]
        probe.signatures = [7501: (team, helper)]
        probe.listeners = [7501: [("127.0.0.1", 8896)]]
        let scan = ThisMacVerifier(probe: probe).scan(in: directory)
        XCTAssertEqual(scan.verified.first?.role, "background")
    }

    func testThisMacVerifierRejectsBooleanPIDAndNonIntPort() throws {
        // JSON `"pid": true` must not coerce to PID 1 in `ThisMacVerifier.read` or `scan`.
        let boolPIDFile = try writeInfo(
            pid: 7501, port: 8896, url: "http://127.0.0.1:8896/",
            extra: ["pid": true], name: "jpserver-7501.json"
        )
        XCTAssertNil(ThisMacVerifier.read(boolPIDFile))

        // JSON `"port": true` (and float `"port": 8897.5`) when the URL omits a port
        // must not coerce to integer port 1 or 8897.
        try writeInfo(
            pid: 7502, port: 1, url: "http://127.0.0.1/",
            extra: ["port": true], name: "jpserver-7502.json"
        )
        try writeInfo(
            pid: 7503, port: 8897, url: "http://127.0.0.1/",
            extra: ["port": 8897.5], name: "jpserver-7503.json"
        )

        var probe = FakeProbe()
        probe.running = [1, 7502, 7503]
        probe.paths = [1: helperPath, 7502: helperPath, 7503: helperPath]
        probe.signatures = [1: (team, helper), 7502: (team, helper), 7503: (team, helper)]
        probe.listeners = [
            1: [("127.0.0.1", 8896)],
            7502: [("127.0.0.1", 1)],
            7503: [("127.0.0.1", 8897)],
        ]

        let scan = ThisMacVerifier(probe: probe).scan(in: directory)
        XCTAssertEqual(scan.verified, [])
        // boolPIDFile was skipped completely; 7502 and 7503 failed with port == 0 (.notListening).
        XCTAssertEqual(scan.entries.count, 2)
        XCTAssertEqual(scan.entries.map(\.port), [0, 0])
        XCTAssertTrue(scan.entries.allSatisfy { $0.failure == .notListening })
    }

    private struct InMemoryFileSystem: MenuBarFileSystem {
        var files: [URL: Result<Data, MenuBarInfoFileRejection>]
        var companions: [URL: URL] = [:]

        func readPrivateInfoFile(at url: URL) -> Result<Data, MenuBarInfoFileRejection> {
            files[url] ?? .failure(.unreadable)
        }

        func privateCompanionFile(at url: URL) -> URL? {
            companions[url]
        }
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.withLock { _count } }
        func increment() { lock.withLock { _count += 1 } }
    }

    private struct VirtualFilesProbe: ThisMacProbe {
        var listedFiles: [URL]
        var base: FakeProbe
        var infoFilesCounter = CallCounter()

        func infoFiles(in directory: URL) -> [URL] {
            infoFilesCounter.increment()
            return listedFiles
        }
        var teamIdentifier: String? { base.teamIdentifier }
        var helperIdentifier: String? { base.helperIdentifier }
        var helperPath: String? { base.helperPath }
        var bundledVersion: String? { base.bundledVersion }
        func isRunning(_ pid: Int32) -> Bool { base.isRunning(pid) }
        func executablePath(of pid: Int32) -> String? { base.executablePath(of: pid) }
        func hasSignature(pid: Int32, team: String, identifier: String) -> Bool {
            base.hasSignature(pid: pid, team: team, identifier: identifier)
        }
        func isListening(pid: Int32, port: Int, host: String) -> Bool {
            base.isListening(pid: pid, port: port, host: host)
        }
        func isListeningOnWildcard(pid: Int32, port: Int) -> Bool {
            base.isListeningOnWildcard(pid: pid, port: port)
        }
        func parentPID(of pid: Int32) -> Int32? { base.parentPID(of: pid) }
    }

    /// Proves `MenuBarServerDiscovery` passes already-validated bytes into
    /// `ThisMacVerifier.scan(in:readFile:)` (never re-reading from disk) and
    /// reuses `FilteredInfoFilesProbe` so `probe.infoFiles(in:)` is scanned once.
    func testDiscoveryWithInMemoryFileSystemVerifiesPrimaryWithoutDiskReadsAndFiltersRejectedFiles() throws {
        // Real 0644 file on disk that MUST be rejected by hygiene and never
        // reach `ThisMacVerifier.scan`.
        let rejectedDiskFile = try writeInfo(pid: 8002, port: 8899, rootDir: "/Users/me", permissions: 0o644)

        // Purely virtual URL (does not exist on disk) served by InMemoryFileSystem.
        let virtualDir = URL(fileURLWithPath: "/nonexistent-virtual-runtime-\(UUID().uuidString)", isDirectory: true)
        let virtualPrimaryFile = virtualDir.appendingPathComponent("jpserver-8001.json")
        let primaryJSON = try JSONSerialization.data(withJSONObject: [
            "url": "http://127.0.0.1:8898/",
            "hostname": "127.0.0.1",
            "port": 8898,
            "token": "in-mem-token",
            "root_dir": "/Users/me",
            "pid": 8001,
            "ganymede_version": "0.18.0",
            "role": "background",
            "ganymede_app": 1, // numeric 1 is not JSON boolean true
        ])

        let fakeFS = InMemoryFileSystem(files: [
            virtualPrimaryFile: .success(primaryJSON),
            rejectedDiskFile: .failure(.insecurePermissions),
        ])
        var base = FakeProbe()
        base.running = [8001, 8002]
        base.paths = [8001: helperPath, 8002: helperPath]
        base.signatures = [8001: (team, helper), 8002: (team, helper)]
        base.listeners = [
            8001: [("127.0.0.1", 8898)],
            8002: [("127.0.0.1", 8899)],
        ]
        base.parentPIDs = [8001: 1, 8002: 1]

        let counter = CallCounter()
        let probe = VirtualFilesProbe(
            listedFiles: [virtualPrimaryFile, rejectedDiskFile],
            base: base,
            infoFilesCounter: counter
        )
        let result = MenuBarServerDiscovery(probe: probe, fileSystem: fakeFS, jobProbe: FakeJobProbe())
            .scan(in: virtualDir, homeDirectory: home)

        XCTAssertEqual(result.primaryBackground?.pid, 8001)
        XCTAssertEqual(result.primaryBackground?.isVerifiedBundled, true)
        XCTAssertEqual(result.otherServers, [])
        // `FilteredInfoFilesProbe` avoids re-scanning `probe.infoFiles(in:)`.
        XCTAssertEqual(counter.count, 1)
        // Only the hygiene-passing file was evaluated by ThisMacVerifier.
        XCTAssertEqual(result.thisMacScan.entries.count, 1)
        XCTAssertEqual(result.thisMacScan.verified.map(\.pid), [8001])
        XCTAssertEqual(result.rejected, [
            MenuBarDiscoveryRejection(file: rejectedDiskFile, reason: .insecurePermissions),
        ])
    }

    func testPrivateCompanionFileRejectsSymlinkDirectoryWrongOwnerEmptyAndOversize() throws {
        let fs = SystemMenuBarFileSystem()

        // Valid 0600 companion file -> accepted.
        let valid = directory.appendingPathComponent("valid-open.html")
        try Data("<html>ok</html>".utf8).write(to: valid)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: valid.path)
        XCTAssertEqual(fs.privateCompanionFile(at: valid), valid)

        // Symlink to valid 0600 companion -> rejected.
        let symlink = directory.appendingPathComponent("symlink-open.html")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: valid)
        XCTAssertNil(fs.privateCompanionFile(at: symlink))

        // Directory with 0700 permissions -> rejected (`S_IFREG` check).
        let dir = directory.appendingPathComponent("dir-open.html")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        XCTAssertNil(fs.privateCompanionFile(at: dir))

        // Empty (0-byte) 0600 file -> rejected (`st_size > 0` check).
        let empty = directory.appendingPathComponent("empty-open.html")
        try Data().write(to: empty)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: empty.path)
        XCTAssertNil(fs.privateCompanionFile(at: empty))

        // Oversize (>64 KiB) 0600 file -> rejected (`st_size <= maxBytes` check).
        let oversize = directory.appendingPathComponent("oversize-open.html")
        try Data(repeating: UInt8(ascii: "a"), count: Int(MenuBarServerDiscovery.maxInfoFileBytes) + 1)
            .write(to: oversize)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: oversize.path)
        XCTAssertNil(fs.privateCompanionFile(at: oversize))

        // Wrong owner UID -> rejected (`st_uid == expectedUID` check).
        let wrongOwnerFS = SystemMenuBarFileSystem(expectedUID: getuid() &+ 1)
        XCTAssertNil(wrongOwnerFS.privateCompanionFile(at: valid))
    }

    // MARK: A background server left over from before an update (#1424)

    /// Answers a job state (not running by default) and the paths its process runs, and
    /// counts how often it was asked, so the tests that must not run
    /// `launchctl` don't, and say when the job was asked for. By default the
    /// process was launched from this app's helper and still runs it.
    private final class FakeJobProbe: BackgroundServerJobProbe, @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        let state: BackgroundServerJobState
        let launched: String?
        let live: String?

        init(
            state: BackgroundServerJobState = .notRunning,
            launched: String? = "/Applications/Ganymede.app/Contents/Helpers/ganymede",
            live: String? = "/Applications/Ganymede.app/Contents/Helpers/ganymede"
        ) {
            self.state = state
            self.launched = launched
            self.live = live
        }

        /// How many times `jobState()` was called.
        var jobCalls: Int {
            lock.lock()
            defer { lock.unlock() }
            return asked
        }

        func jobState() -> BackgroundServerJobState {
            lock.lock()
            asked += 1
            lock.unlock()
            return state
        }
        func launchedPath(of pid: Int32) -> String? { launched }
        func livePath(of pid: Int32) -> String? { live }
    }

    /// Job 5001 runs v0.20.0 and fails the path and signature checks, as an
    /// old process does once the app's bundle was replaced; the bundled tool
    /// is v0.21.0. 5002 is another live server.
    private func staleSetup(jobPID: Int32?, jobVersion: String = "0.20.0") throws -> (FakeProbe, FakeJobProbe) {
        try writeInfo(pid: 5001, port: 62026, rootDir: "/Users/me", token: "old", version: jobVersion)
        try writeInfo(pid: 5002, port: 8891, rootDir: "/Users/me/src/fremont", version: jobVersion)
        var probe = FakeProbe()
        probe.bundledVersion = "0.21.0"
        probe.running = [5001, 5002]
        probe.paths = [5001: "/Users/me/.Trash/Ganymede.app/Contents/Helpers/ganymede", 5002: "/opt/homebrew/bin/ganymede"]
        probe.listeners = [5001: [("127.0.0.1", 62026)], 5002: [("127.0.0.1", 8891)]]
        probe.parentPIDs = [5001: 1, 5002: 500]
        return (probe, FakeJobProbe(state: jobPID.map { .running(pid: $0) } ?? .notRunning))
    }

    func testTheJobsStaleServerIsThePrimaryBackgroundServerNotAnOtherServer() throws {
        let (probe, job) = try staleSetup(jobPID: 5001)
        let result = MenuBarServerDiscovery(probe: probe, jobProbe: job)
            .scan(in: directory, homeDirectory: home)

        let primary = try XCTUnwrap(result.primaryBackground)
        XCTAssertEqual(primary.pid, 5001)
        XCTAssertEqual(primary.kind, .primaryBackground)
        XCTAssertFalse(primary.isVerifiedBundled)
        XCTAssertTrue(primary.isVersionMismatched)
        XCTAssertEqual(primary.token, "old")
        XCTAssertEqual(primary.stale?.reason, .versionChanged)
        XCTAssertEqual(primary.stale?.runningVersion, "0.20.0")
        XCTAssertEqual(primary.stale?.bundledVersion, "0.21.0")
        // Only the other server stays in Other Servers.
        XCTAssertEqual(result.otherServers.map(\.pid), [5002])
        XCTAssertNil(result.otherServers.first?.stale)
        XCTAssertEqual(result.allServers.map(\.pid), [5001, 5002])
    }

    func testAJobLaunchedFromAnotherPathOrAnUnsignedAppStaysInOtherServers() throws {
        let (probe, _) = try staleSetup(jobPID: nil)
        // The job was launched from a Homebrew build, not this app's helper.
        let elsewhere = FakeJobProbe(state: .running(pid: 5001), launched: "/opt/homebrew/bin/ganymede")
        let other = MenuBarServerDiscovery(probe: probe, jobProbe: elsewhere)
            .scan(in: directory, homeDirectory: home)
        XCTAssertNil(other.primaryBackground)
        XCTAssertEqual(Set(other.otherServers.map(\.pid)), [5001, 5002])
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: probe, jobProbe: elsewhere).staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .notStale(jobPID: 5001))

        // An unsigned or ad-hoc build of the app never acts.
        var unsigned = probe
        unsigned.teamIdentifier = nil
        let job = FakeJobProbe(state: .running(pid: 5001), live: nil)
        let none = MenuBarServerDiscovery(probe: unsigned, jobProbe: job)
            .scan(in: directory, homeDirectory: home)
        XCTAssertNil(none.primaryBackground)
        XCTAssertEqual(Set(none.otherServers.map(\.pid)), [5001, 5002])
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: unsigned, jobProbe: job).staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .notStale(jobPID: nil))
        // And never runs `launchctl`.
        XCTAssertEqual(job.jobCalls, 0)
    }

    func testAServerThatIsNotTheJobsStaysInOtherServers() throws {
        let (probe, _) = try staleSetup(jobPID: nil)
        // The job runs a process with no info file here.
        let result = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe(state: .running(pid: 9999)))
            .scan(in: directory, homeDirectory: home)
        XCTAssertNil(result.primaryBackground)
        XCTAssertEqual(Set(result.otherServers.map(\.pid)), [5001, 5002])

        // No job at all.
        let none = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe(state: .notRunning))
            .scan(in: directory, homeDirectory: home)
        XCTAssertNil(none.primaryBackground)
        XCTAssertEqual(none.otherServers.count, 2)
    }

    func testTheJobsServerOfTheCurrentVersionStaysInOtherServers() throws {
        let (probe, job) = try staleSetup(jobPID: 5001, jobVersion: "0.21.0")
        let result = MenuBarServerDiscovery(probe: probe, jobProbe: job)
            .scan(in: directory, homeDirectory: home)
        XCTAssertNil(result.primaryBackground)
        XCTAssertEqual(result.otherServers.count, 2)
    }

    func testASameVersionRebuildIsStaleWhenTheProcessNoLongerRunsTheHelpersFile() throws {
        let (probe, _) = try staleSetup(jobPID: 5001, jobVersion: "0.21.0")
        // The update moved the old binary aside.
        let job = FakeJobProbe(state: .running(pid: 5001), live: "/private/var/folders/x/T/Ganymede.app/Contents/Helpers/ganymede")
        let result = MenuBarServerDiscovery(probe: probe, jobProbe: job)
            .scan(in: directory, homeDirectory: home)
        XCTAssertEqual(result.primaryBackground?.pid, 5001)
        XCTAssertEqual(result.primaryBackground?.stale?.reason, .helperReplaced)

        // Still running the file at the helper's path: current.
        let current = MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe(state: .running(pid: 5001)))
            .scan(in: directory, homeDirectory: home)
        XCTAssertNil(current.primaryBackground)
    }

    func testAVerifiedPrimaryLeavesTheJobUnasked() throws {
        // The job probe answers a stale pid, but a verified primary exists.
        try writeInfo(pid: 5003, port: 8888, rootDir: "/Users/me", version: "0.21.0")
        var probe = FakeProbe()
        probe.bundledVersion = "0.21.0"
        probe.running = [5003]
        probe.paths = [5003: helperPath]
        probe.signatures = [5003: (team, helper)]
        probe.listeners = [5003: [("127.0.0.1", 8888)]]
        probe.parentPIDs = [5003: 1]
        // A live path that would make it `.helperReplaced` if the job were asked.
        let job = FakeJobProbe(state: .running(pid: 5003), live: nil)
        let result = MenuBarServerDiscovery(probe: probe, jobProbe: job)
            .scan(in: directory, homeDirectory: home)
        XCTAssertEqual(job.jobCalls, 0)
        XCTAssertEqual(result.primaryBackground?.pid, 5003)
        XCTAssertTrue(result.primaryBackground?.isVerifiedBundled == true)
        XCTAssertNil(result.primaryBackground?.stale)
    }

    func testTheMainAppsLookupReadsOnlyTheJobsInfoFile() throws {
        let (probe, job) = try staleSetup(jobPID: 5001)
        let check = MenuBarServerDiscovery(probe: probe, jobProbe: job).staleBackgroundServer(in: directory, wantsKernelProviders: false)
        let found = try XCTUnwrap(check.stale)
        XCTAssertEqual(found.pid, 5001)
        XCTAssertEqual(found.token, "old")
        XCTAssertEqual(found.url.absoluteString, "http://127.0.0.1:62026/")

        // A job whose server isn't listening on a loopback address: couldn't tell.
        var notListening = probe
        notListening.listeners = [:]
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: notListening, jobProbe: job).staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .unknown)
        // A job that isn't running: a completed check, nothing to forget but everything.
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: probe, jobProbe: FakeJobProbe(state: .notRunning))
                .staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .notStale(jobPID: nil))
        // A job whose info file is group-readable: couldn't tell.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: directory.appendingPathComponent("jpserver-5001.json").path)
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: probe, jobProbe: job).staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .unknown)
    }

    /// The job's info file says whether it has a provider socket
    /// (ganymede#1302); an empty string is none, as `ThisMacVerifier` reads it.
    func testTheLookupReadsTheKernelProvidersSocket() throws {
        let (probe, job) = try staleSetup(jobPID: 5001, jobVersion: "0.21.0")
        let discovery = MenuBarServerDiscovery(probe: probe, jobProbe: job)
        func check() -> StaleBackgroundServerCheck {
            discovery.staleBackgroundServer(in: directory, wantsKernelProviders: true)
        }
        XCTAssertEqual(check().stale?.reason, .kernelProvidersOff)

        try writeInfo(
            pid: 5001, port: 62026, rootDir: "/Users/me", token: "old", version: "0.21.0",
            extra: ["kernel_providers_socket": ""])
        XCTAssertEqual(check().stale?.reason, .kernelProvidersOff)

        try writeInfo(
            pid: 5001, port: 62026, rootDir: "/Users/me", token: "old", version: "0.21.0",
            extra: ["kernel_providers_socket": "/tmp/ganymede-kernels-5001.sock"])
        XCTAssertEqual(check(), .notStale(jobPID: 5001, hasKernelProvidersSocket: true))

        // The menu bar's scan never asks for the providers.
        try writeInfo(pid: 5001, port: 62026, rootDir: "/Users/me", token: "old", version: "0.21.0")
        let result = MenuBarServerDiscovery(probe: probe, jobProbe: job)
            .scan(in: directory, homeDirectory: home)
        XCTAssertNil(result.primaryBackground)
    }

    /// The app's own world asks discovery what the checks asked it
    /// (ganymede#1302).
    @MainActor
    func testTheSystemWorldPassesWantsKernelProvidersToDiscovery() async throws {
        let (probe, job) = try staleSetup(jobPID: 5001, jobVersion: "0.21.0")
        let world = SystemThisMacCheckWorld(
            directory: directory, service: DisabledBackgroundServerService(),
            discovery: MenuBarServerDiscovery(probe: probe, jobProbe: job))
        let wanted = await world.staleBackgroundServer(wantsKernelProviders: true)
        XCTAssertEqual(wanted.stale?.reason, .kernelProvidersOff)
        let unwanted = await world.staleBackgroundServer(wantsKernelProviders: false)
        XCTAssertEqual(unwanted, .notStale(jobPID: 5001))
    }

    func testALookupThatCouldntAskLaunchdIsUnknownNotNotStale() throws {
        let (probe, _) = try staleSetup(jobPID: 5001)
        let job = FakeJobProbe(state: .unknown)
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: probe, jobProbe: job).staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .unknown)
        XCTAssertEqual(job.jobCalls, 1)
    }

    func testALookupWithNoInfoFileForTheJobsPIDIsUnknown() throws {
        let (probe, _) = try staleSetup(jobPID: 5001)
        let job = FakeJobProbe(state: .running(pid: 7000))
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: probe, jobProbe: job).staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .unknown)
    }

    func testALookupOfAJobThatIsCurrentNamesItsPID() throws {
        let (probe, job) = try staleSetup(jobPID: 5001, jobVersion: "0.21.0")
        XCTAssertEqual(
            MenuBarServerDiscovery(probe: probe, jobProbe: job).staleBackgroundServer(in: directory, wantsKernelProviders: false),
            .notStale(jobPID: 5001))
    }

    func testLaunchctlOutputMapsToAJobState() {
        XCTAssertEqual(
            BackgroundServerJobState(launchctlOutput: "gui/501/x = {\n\tstate = running\n\tpid = 4242\n}"),
            .running(pid: 4242))
        XCTAssertEqual(
            BackgroundServerJobState(launchctlOutput: "gui/501/x = {\n\tstate = not running\n}"),
            .notRunning)
        XCTAssertEqual(
            BackgroundServerJobState(launchctlOutput: "Could not find service \"x\" in domain for user gui: 501"),
            .notRunning)
        XCTAssertEqual(BackgroundServerJobState(launchctlOutput: ""), .notRunning)
    }
}
#endif
