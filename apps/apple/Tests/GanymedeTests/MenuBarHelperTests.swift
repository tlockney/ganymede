#if os(macOS)
import Foundation
import ServiceManagement
import XCTest

/// Unit tests for the Phase 2 persistent menu bar helper primitives (#1092):
/// - Headless `Ganymede --service-control` CLI parsing, execution, and JSON codec
/// - `ServiceControlLocator` enclosing app resolution
/// - `MenuBarAgentController` Settings › General toggle, first-launch
///   auto-registration, `-UITesting` isolation, and post-update helper restart
/// - `MenuBarMenuBuilder` menu tree construction across every state
///
/// All system interactions run behind injectable protocols/fakes so nothing
/// ever touches real `launchd`, Login Items, running apps, or
/// `DistributedNotificationCenter`.
final class MenuBarHelperTests: XCTestCase {
    private var directory: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("menubar-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaultsSuiteName = "com.ganymede-server.tests.menubar.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }

    override func tearDownWithError() throws {
        if let defaultsSuiteName {
            defaults?.removePersistentDomain(forName: defaultsSuiteName)
        }
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Fakes

    private struct FakeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private final class FakeBackend: ServiceControlBackend, @unchecked Sendable {
        enum Op: Equatable {
            case register(ServiceAgentKind)
            case unregister(ServiceAgentKind)
        }

        private let lock = NSLock()
        private var statuses: [ServiceAgentKind: SMAppService.Status] = [
            .server: .notRegistered,
            .menubar: .notRegistered,
        ]
        var ops: [Op] = []
        var registerError: [ServiceAgentKind: Error] = [:]
        var unregisterError: [ServiceAgentKind: Error] = [:]
        var nextRegisterStatus: [ServiceAgentKind: SMAppService.Status] = [
            .server: .enabled,
            .menubar: .enabled,
        ]
        var nextUnregisterStatus: [ServiceAgentKind: SMAppService.Status] = [
            .server: .notRegistered,
            .menubar: .notRegistered,
        ]

        func setStatus(_ status: SMAppService.Status, for agent: ServiceAgentKind) {
            lock.withLock { statuses[agent] = status }
        }

        func status(for agent: ServiceAgentKind) -> SMAppService.Status {
            lock.withLock { statuses[agent] ?? .notRegistered }
        }

        func register(_ agent: ServiceAgentKind) throws {
            try lock.withLock {
                ops.append(.register(agent))
                if let err = registerError[agent] { throw err }
                statuses[agent] = nextRegisterStatus[agent] ?? .enabled
            }
        }

        func unregister(_ agent: ServiceAgentKind) throws {
            try lock.withLock {
                ops.append(.unregister(agent))
                if let err = unregisterError[agent] { throw err }
                statuses[agent] = nextUnregisterStatus[agent] ?? .notRegistered
            }
        }
    }

    private final class FakeService: BackgroundServerService, @unchecked Sendable {
        var status: SMAppService.Status = .notRegistered
        var registerCalls = 0
        var unregisterCalls = 0
        var openSettingsCalls = 0
        var nextRegisterStatus: SMAppService.Status = .enabled
        var nextUnregisterStatus: SMAppService.Status = .notRegistered
        var registerError: Error?
        var unregisterError: Error?

        func register() throws {
            registerCalls += 1
            if let registerError {
                status = nextRegisterStatus
                throw registerError
            }
            status = nextRegisterStatus
        }

        func unregister() throws {
            unregisterCalls += 1
            if let unregisterError {
                status = nextUnregisterStatus
                throw unregisterError
            }
            status = nextUnregisterStatus
        }

        func openLoginItemsSettings() {
            openSettingsCalls += 1
        }
    }

    // MARK: ServiceControlCLI parsing & execution

    func testServiceControlCLIParseNormalValidAndInvalidArguments() {
        // Normal GUI launches return nil.
        XCTAssertNil(ServiceControlCLI.parse(arguments: ["Ganymede"]))
        XCTAssertNil(ServiceControlCLI.parse(arguments: ["Ganymede", "-UITesting"]))
        XCTAssertNil(ServiceControlCLI.parse(arguments: ["Ganymede", "--other", "status"]))

        // Every valid action parses cleanly.
        for action in ServiceControlAction.allCases {
            XCTAssertEqual(
                ServiceControlCLI.parse(arguments: ["Ganymede", "--service-control", action.rawValue]),
                .action(action)
            )
        }

        // Missing, unknown, or trailing extra arguments fail closed as .invalid.
        if case .invalid = ServiceControlCLI.parse(arguments: ["Ganymede", "--service-control"]) {
        } else {
            XCTFail("missing action must return .invalid")
        }
        if case .invalid(let msg) = ServiceControlCLI.parse(
            arguments: ["Ganymede", "--service-control", "arbitrary-plist"]
        ) {
            XCTAssertTrue(msg.contains("arbitrary-plist"))
        } else {
            XCTFail("unknown action must return .invalid")
        }
        if case .invalid = ServiceControlCLI.parse(
            arguments: ["Ganymede", "--service-control", "status", "--extra"]
        ) {
        } else {
            XCTFail("extra arguments must return .invalid")
        }
    }

    func testServiceControlCLIExecutesActionsNotifyOptOutAndErrors() throws {
        let backend = FakeBackend()
        backend.setStatus(.requiresApproval, for: .server)
        backend.setStatus(.notFound, for: .menubar)

        var notifyCalls = 0
        var optOutCalls = 0

        // Invalid parse result exits 2 without mutating or notifying.
        let invalid = ServiceControlCLI.execute(
            .invalid("bad arg"),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(invalid.exitCode, 2)
        XCTAssertFalse(invalid.response.ok)
        XCTAssertEqual(invalid.response.error, "bad arg")
        XCTAssertEqual(backend.ops, [])
        XCTAssertEqual(notifyCalls, 0)

        // `status` reads both agents without mutating or notifying.
        let status = ServiceControlCLI.execute(
            .action(.status),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertTrue(status.response.ok)
        XCTAssertEqual(status.response.server, .requiresApproval)
        XCTAssertEqual(status.response.menubar, .notFound)
        XCTAssertNil(status.response.error)
        XCTAssertEqual(notifyCalls, 0)

        // JSON encode/decode round-trip.
        let encoded = ServiceControlCLI.encode(status.response)
        XCTAssertEqual(ServiceControlCLI.decode(encoded), status.response)

        // `start-server` registers only .server and notifies once.
        let started = ServiceControlCLI.execute(
            .action(.startServer),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(started.exitCode, 0)
        XCTAssertEqual(started.response.server, .enabled)
        XCTAssertEqual(backend.ops, [.register(.server)])
        XCTAssertEqual(notifyCalls, 1)

        // `restart-server` while enabled unregisters BEFORE re-registering.
        backend.ops = []
        let restarted = ServiceControlCLI.execute(
            .action(.restartServer),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(restarted.exitCode, 0)
        XCTAssertEqual(restarted.response.server, .enabled)
        XCTAssertEqual(backend.ops, [.unregister(.server), .register(.server)])
        XCTAssertEqual(notifyCalls, 2)

        // `stop-menubar` records explicit opt-out and unregisters ONLY .menubar (leaving .server enabled).
        backend.ops = []
        backend.setStatus(.enabled, for: .menubar)
        let stoppedBar = ServiceControlCLI.execute(
            .action(.stopMenuBar),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(stoppedBar.exitCode, 0)
        XCTAssertEqual(stoppedBar.response.server, .enabled)
        XCTAssertEqual(stoppedBar.response.menubar, .notRegistered)
        XCTAssertEqual(backend.ops, [.unregister(.menubar)])
        XCTAssertEqual(optOutCalls, 1)
        XCTAssertEqual(notifyCalls, 3)

        // `restart-server` when stopped registers directly without calling unregister.
        backend.setStatus(.notRegistered, for: .server)
        backend.ops = []
        let restartedFromStopped = ServiceControlCLI.execute(
            .action(.restartServer),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(restartedFromStopped.exitCode, 0)
        XCTAssertEqual(backend.ops, [.register(.server)])
        XCTAssertEqual(notifyCalls, 4)

        // Failure on unregister during restart aborts before register and does not notify.
        backend.ops = []
        backend.unregisterError[.server] = FakeError(message: "BTM refused")
        let failedRestart = ServiceControlCLI.execute(
            .action(.restartServer),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(failedRestart.exitCode, 1)
        XCTAssertFalse(failedRestart.response.ok)
        XCTAssertEqual(failedRestart.response.error, "BTM refused")
        XCTAssertEqual(backend.ops, [.unregister(.server)])
        XCTAssertEqual(notifyCalls, 4)

        // Failure on stop-menubar must NOT persist opt-out or notify.
        backend.ops = []
        backend.unregisterError[.menubar] = FakeError(message: "BTM refused menubar")
        let failedStopBar = ServiceControlCLI.execute(
            .action(.stopMenuBar),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(failedStopBar.exitCode, 1)
        XCTAssertFalse(failedStopBar.response.ok)
        XCTAssertEqual(optOutCalls, 1)
        XCTAssertEqual(notifyCalls, 4)

        // Cover remaining actions: stop-server, start-menubar, restart-menubar.
        backend.unregisterError = [:]
        backend.setStatus(.enabled, for: .server)
        backend.ops = []
        let stoppedServer = ServiceControlCLI.execute(
            .action(.stopServer),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(stoppedServer.exitCode, 0)
        XCTAssertEqual(stoppedServer.response.server, .notRegistered)
        XCTAssertEqual(backend.ops, [.unregister(.server)])
        XCTAssertEqual(notifyCalls, 5)

        backend.setStatus(.notRegistered, for: .menubar)
        backend.ops = []
        let startedBar = ServiceControlCLI.execute(
            .action(.startMenuBar),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(startedBar.exitCode, 0)
        XCTAssertEqual(startedBar.response.menubar, .enabled)
        XCTAssertEqual(backend.ops, [.register(.menubar)])
        XCTAssertEqual(notifyCalls, 6)

        backend.ops = []
        let restartedBar = ServiceControlCLI.execute(
            .action(.restartMenuBar),
            backend: backend,
            notify: { notifyCalls += 1 },
            recordMenuBarOptOut: { optOutCalls += 1 }
        )
        XCTAssertEqual(restartedBar.exitCode, 0)
        XCTAssertEqual(restartedBar.response.menubar, .enabled)
        XCTAssertEqual(backend.ops, [.unregister(.menubar), .register(.menubar)])
        XCTAssertEqual(notifyCalls, 7)

        // CachedBackgroundServerService & ServiceControlStatus round-trips.
        let cached = CachedBackgroundServerService(initialStatus: .notFound)
        XCTAssertEqual(cached.status, .notFound)
        cached.updateStatus(ServiceControlStatus.requiresApproval.smStatus)
        XCTAssertEqual(cached.status, .requiresApproval)
        XCTAssertEqual(ServiceControlStatus(.enabled).smStatus, .enabled)
        XCTAssertEqual(ServiceControlStatus(.notRegistered).smStatus, .notRegistered)
        XCTAssertEqual(ServiceControlStatus.unknown.smStatus, .notRegistered)
        XCTAssertEqual(
            BackgroundServer.defaultLogFileURL(home: URL(fileURLWithPath: "/Users/me", isDirectory: true)).path,
            "/Users/me/Library/Logs/Ganymede/server.log"
        )
    }

    func testSubprocessServiceControlParseResponseHandlesSuccessJSONErrorAndStderr() throws {
        let ok = ServiceControlResponse(action: "status", ok: true, server: .enabled, menubar: .enabled)
        let parsed = try SubprocessServiceControl.parseResponse(
            stdout: ServiceControlCLI.encode(ok), stderr: Data(), exitCode: 0
        )
        XCTAssertEqual(parsed, ok)

        let errResp = ServiceControlResponse(
            action: "start-server", ok: false, server: .notRegistered, menubar: .enabled,
            error: "Operation not permitted"
        )
        XCTAssertThrowsError(try SubprocessServiceControl.parseResponse(
            stdout: ServiceControlCLI.encode(errResp), stderr: Data(), exitCode: 1
        )) { error in
            XCTAssertEqual(
                error as? SubprocessServiceControl.ClientError,
                .commandFailed("Operation not permitted")
            )
        }

        // JSON with ok == false fails even when exitCode == 0.
        let okFalse = ServiceControlResponse(
            action: "start-server", ok: false, server: .notRegistered, menubar: .enabled, error: nil
        )
        XCTAssertThrowsError(try SubprocessServiceControl.parseResponse(
            stdout: ServiceControlCLI.encode(okFalse), stderr: Data(), exitCode: 0
        )) { error in
            XCTAssertEqual(
                error as? SubprocessServiceControl.ClientError,
                .commandFailed("Service control exited with status 0.")
            )
        }

        // Non-JSON failure falls back to stderr, else stdout.
        XCTAssertThrowsError(try SubprocessServiceControl.parseResponse(
            stdout: Data(), stderr: Data("dyld error\n".utf8), exitCode: 134
        )) { error in
            XCTAssertEqual(
                error as? SubprocessServiceControl.ClientError,
                .commandFailed("Service control failed: dyld error")
            )
        }
        XCTAssertThrowsError(try SubprocessServiceControl.parseResponse(
            stdout: Data("plain stdout error\n".utf8), stderr: Data(), exitCode: 1
        )) { error in
            XCTAssertEqual(
                error as? SubprocessServiceControl.ClientError,
                .commandFailed("Service control failed: plain stdout error")
            )
        }
    }

    func testServiceControlLocatorFindsEnclosingMainAppAndExecutable() throws {
        let appURL = directory.appendingPathComponent("Ganymede.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let helperApp = appURL.appendingPathComponent("Contents/Helpers/GanymedeMenuBar.app", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helperApp, withIntermediateDirectories: true)

        // Without executable Contents/MacOS/Ganymede -> returns nil.
        XCTAssertNil(ServiceControlLocator.enclosingMainAppURL(from: helperApp))
        XCTAssertNil(ServiceControlLocator.enclosingMainAppExecutableURL(from: helperApp))

        let exe = macOSDir.appendingPathComponent("Ganymede")
        try Data("#!/bin/sh\n".utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)

        XCTAssertEqual(
            ServiceControlLocator.enclosingMainAppURL(from: helperApp)?.resolvingSymlinksInPath(),
            appURL.resolvingSymlinksInPath()
        )
        XCTAssertEqual(
            ServiceControlLocator.enclosingMainAppExecutableURL(from: helperApp)?.resolvingSymlinksInPath(),
            exe.resolvingSymlinksInPath()
        )
        XCTAssertEqual(
            ServiceControlLocator.enclosingMainAppURL(from: appURL)?.resolvingSymlinksInPath(),
            appURL.resolvingSymlinksInPath()
        )
        XCTAssertNil(ServiceControlLocator.enclosingMainAppURL(from: directory))
    }

    // MARK: MenuBarAgentController & ExpectedMenuBarHelper

    func testExpectedMenuBarHelperReadAndMatchingWithSymlinksAndInPlaceUpdate() throws {
        let appURL = directory.appendingPathComponent("Ganymede.app", isDirectory: true)
        let helperURL = appURL.appendingPathComponent("Contents/Helpers/GanymedeMenuBar.app", isDirectory: true)
        let helperContents = helperURL.appendingPathComponent("Contents", isDirectory: true)
        let helperMacOS = helperContents.appendingPathComponent("MacOS", isDirectory: true)
        let launchAgents = appURL.appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: helperMacOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)

        let exeURL = helperMacOS.appendingPathComponent("GanymedeMenuBar")
        try Data("#!/bin/sh\n".utf8).write(to: exeURL)

        // Write Info.plist without LaunchAgent plist first -> hasLaunchAgentPlist == false.
        let infoURL = helperContents.appendingPathComponent("Info.plist")
        let plistDict: NSDictionary = [
            "CFBundleExecutable": "GanymedeMenuBar",
            "CFBundleShortVersionString": "0.19.0",
            "CFBundleVersion": "42",
        ]
        XCTAssertTrue(plistDict.write(to: infoURL, atomically: true))
        let withoutAgent = try XCTUnwrap(ExpectedMenuBarHelper.read(from: appURL))
        XCTAssertFalse(withoutAgent.hasLaunchAgentPlist)
        XCTAssertNotNil(withoutAgent.bundleUpdatedAt)

        // Add LaunchAgent plist -> hasLaunchAgentPlist == true.
        try Data("<plist/>".utf8).write(to: launchAgents.appendingPathComponent(MenuBarAgent.plistName))
        let installedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let expected = try XCTUnwrap(ExpectedMenuBarHelper.read(
            from: appURL,
            fileTimestamp: { _ in installedAt }
        ))
        XCTAssertTrue(expected.hasLaunchAgentPlist)
        XCTAssertEqual(expected.shortVersion, "0.19.0")
        XCTAssertEqual(expected.buildVersion, "42")
        XCTAssertEqual(expected.bundleUpdatedAt, installedAt)

        // Matches through a symlinked bundle path when launched after install.
        let alias = directory.appendingPathComponent("HelperAlias.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: helperURL)
        XCTAssertTrue(expected.matches(RunningMenuBarHelper(
            pid: 100, bundleURL: alias, launchDate: installedAt.addingTimeInterval(5)
        )))
        XCTAssertTrue(expected.matches(RunningMenuBarHelper(
            pid: 100, bundleURL: helperURL, launchDate: installedAt
        )))

        // In-place update (same path, helper launched BEFORE bundle was updated) -> mismatch.
        XCTAssertFalse(expected.matches(RunningMenuBarHelper(
            pid: 100, bundleURL: helperURL, launchDate: installedAt.addingTimeInterval(-1)
        )))
        // Missing launchDate fails closed when bundleUpdatedAt is known.
        XCTAssertFalse(expected.matches(RunningMenuBarHelper(
            pid: 100, bundleURL: helperURL, launchDate: nil
        )))
        // Different bundle path (moved app) -> mismatch even with newer launchDate.
        XCTAssertFalse(expected.matches(RunningMenuBarHelper(
            pid: 100, bundleURL: directory, launchDate: installedAt.addingTimeInterval(100)
        )))

        // ExpectedMenuBarHelper.read takes max(exeURL, infoURL) in both orders.
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_000_500)
        let exeNewer = try XCTUnwrap(ExpectedMenuBarHelper.read(from: appURL) { url in
            url.lastPathComponent == "GanymedeMenuBar" ? newer : older
        })
        XCTAssertEqual(exeNewer.bundleUpdatedAt, newer)
        let infoNewer = try XCTUnwrap(ExpectedMenuBarHelper.read(from: appURL) { url in
            url.lastPathComponent == "Info.plist" ? newer : older
        })
        XCTAssertEqual(infoNewer.bundleUpdatedAt, newer)

        // defaultFileUpdatedAt takes max(mtime, ctime): backdating mtime leaves ctime
        // at now, proving archive-extracted files with old mtime still look updated.
        let backdated = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes([.modificationDate: backdated], ofItemAtPath: exeURL.path)
        let updatedAt = try XCTUnwrap(ExpectedMenuBarHelper.defaultFileUpdatedAt(exeURL))
        XCTAssertGreaterThan(updatedAt, backdated.addingTimeInterval(1800))

        // Kernel processStartDate works for live processes (including launchd agents
        // whose NSRunningApplication.launchDate is nil) and rejects invalid PIDs.
        let selfStart = try XCTUnwrap(
            MenuBarAgentController.processStartDate(pid: ProcessInfo.processInfo.processIdentifier)
        )
        XCTAssertLessThanOrEqual(selfStart, Date().addingTimeInterval(1))
        XCTAssertGreaterThan(selfStart, Date().addingTimeInterval(-86400))
        XCTAssertNil(MenuBarAgentController.processStartDate(pid: 0))
        XCTAssertNil(MenuBarAgentController.processStartDate(pid: -1))
    }

    func testMenuBarBundleIdentityDetectsInPlaceReplacementOnDisk() throws {
        let helperURL = directory.appendingPathComponent("GanymedeMenuBar.app", isDirectory: true)
        let contentsURL = helperURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let infoURL = contentsURL.appendingPathComponent("Info.plist")
        let exeURL = macOSURL.appendingPathComponent("GanymedeMenuBar")
        let v1Plist: NSDictionary = [
            "CFBundleExecutable": "GanymedeMenuBar",
            "CFBundleShortVersionString": "0.20.0",
            "CFBundleVersion": "20",
        ]
        XCTAssertTrue(v1Plist.write(to: infoURL, atomically: true))
        try Data("binary-v1".utf8).write(to: exeURL)

        let launched = try XCTUnwrap(MenuBarBundleIdentity.read(from: helperURL))
        XCTAssertEqual(launched.shortVersion, "0.20.0")
        XCTAssertEqual(launched.buildVersion, "20")
        XCTAssertNotNil(launched.executableInode)
        XCTAssertFalse(launched.hasChangedOnDisk(at: helperURL))

        // Atomic in-place executable replacement (same version, new inode) -> detected.
        let replacementExe = directory.appendingPathComponent("GanymedeMenuBar-new")
        try Data("binary-v2".utf8).write(to: replacementExe)
        _ = try FileManager.default.replaceItemAt(exeURL, withItemAt: replacementExe)
        XCTAssertTrue(launched.hasChangedOnDisk(at: helperURL))

        // Recapture after relaunch, then bump Info.plist version in place -> detected.
        let relaunched = try XCTUnwrap(MenuBarBundleIdentity.read(from: helperURL))
        XCTAssertFalse(relaunched.hasChangedOnDisk(at: helperURL))
        let v2Plist: NSDictionary = [
            "CFBundleExecutable": "GanymedeMenuBar",
            "CFBundleShortVersionString": "0.21.0",
            "CFBundleVersion": "21",
        ]
        XCTAssertTrue(v2Plist.write(to: infoURL, atomically: true))
        XCTAssertTrue(relaunched.hasChangedOnDisk(at: helperURL))

        // Temporarily missing bundle mid-swap returns false rather than crashing/exiting prematurely.
        try FileManager.default.removeItem(at: helperURL)
        XCTAssertFalse(relaunched.hasChangedOnDisk(at: helperURL))
    }

    @MainActor
    func testMenuBarAgentControllerToggleNotFoundApprovalAndErrors() {
        let expected = ExpectedMenuBarHelper(
            bundleURL: URL(fileURLWithPath: "/Applications/Ganymede.app/Contents/Helpers/GanymedeMenuBar.app"),
            shortVersion: "0.19.0", buildVersion: "42", hasLaunchAgentPlist: true
        )
        let service = FakeService()
        service.status = .notFound // macOS BTM initial status before first register
        var notifyCalls = 0

        let controller = MenuBarAgentController(
            service: service,
            defaults: defaults,
            expectedHelper: { expected },
            runningHelpers: { [] },
            restartHelper: {},
            notifyStatusChanged: { notifyCalls += 1 },
            isUITesting: false
        )

        // When plist is present in bundle, pre-first-register `.notFound` is off (not an error).
        XCTAssertTrue(controller.isAvailable)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertNil(controller.statusText)

        // Turning on registers, marks explicit choice, and notifies.
        service.nextRegisterStatus = .requiresApproval
        controller.setEnabled(true)
        XCTAssertEqual(service.registerCalls, 1)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(controller.needsApproval)
        XCTAssertEqual(controller.statusText, "Needs approval in System Settings › Login Items")
        XCTAssertTrue(defaults.bool(forKey: MenuBarAgent.didAutoRegisterKey))
        XCTAssertEqual(notifyCalls, 1)

        controller.openLoginItemsSettings()
        XCTAssertEqual(service.openSettingsCalls, 1)

        // Approving in System Settings updates status on refresh.
        service.status = .enabled
        controller.refresh()
        XCTAssertFalse(controller.needsApproval)
        XCTAssertEqual(
            controller.statusText,
            "Enabled — stays in the menu bar after you quit Ganymede"
        )

        // Unregister failure surfaces error without notifying.
        service.nextUnregisterStatus = .enabled
        service.unregisterError = FakeError(message: "launchd busy")
        controller.setEnabled(false)
        XCTAssertEqual(controller.error, "launchd busy")
        XCTAssertEqual(notifyCalls, 1)

        // Unregister success clears error and notifies.
        service.unregisterError = nil
        service.nextUnregisterStatus = .notRegistered
        controller.setEnabled(false)
        XCTAssertNil(controller.error)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(notifyCalls, 2)

        // When bundle lacks the plist, `.notFound` reports missing configuration.
        service.status = .notFound
        let unavailable = MenuBarAgentController(
            service: service,
            defaults: defaults,
            expectedHelper: { nil },
            runningHelpers: { [] },
            restartHelper: {},
            notifyStatusChanged: {},
            isUITesting: false
        )
        XCTAssertFalse(unavailable.isAvailable)
        XCTAssertEqual(
            unavailable.statusText,
            "Menu bar helper configuration was not found in the app bundle."
        )
    }

    @MainActor
    func testMenuBarAgentReconcileOnLaunchFirstLaunchOptOutUpdateAndUITesting() throws {
        let appURL = directory.appendingPathComponent("Ganymede.app", isDirectory: true)
        let helperURL = appURL.appendingPathComponent("Contents/Helpers/GanymedeMenuBar.app", isDirectory: true)
        let helperContents = helperURL.appendingPathComponent("Contents", isDirectory: true)
        let helperMacOS = helperContents.appendingPathComponent("MacOS", isDirectory: true)
        let launchAgents = appURL.appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: helperMacOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: helperMacOS.appendingPathComponent("GanymedeMenuBar"))
        try Data("<plist/>".utf8).write(to: launchAgents.appendingPathComponent(MenuBarAgent.plistName))
        let v1Info: NSDictionary = [
            "CFBundleExecutable": "GanymedeMenuBar",
            "CFBundleShortVersionString": "0.20.0",
            "CFBundleVersion": "20",
        ]
        XCTAssertTrue(v1Info.write(to: helperContents.appendingPathComponent("Info.plist"), atomically: true))

        var bundleTimestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let readExpected: () -> ExpectedMenuBarHelper? = {
            ExpectedMenuBarHelper.read(from: appURL, fileTimestamp: { _ in bundleTimestamp })
        }

        // 1. Under -UITesting: skipped completely without touching service or defaults.
        let uiTestService = FakeService()
        let uiTestController = MenuBarAgentController(
            service: uiTestService,
            defaults: defaults,
            expectedHelper: readExpected,
            runningHelpers: { [] },
            restartHelper: { XCTFail("must not restart under -UITesting") },
            notifyStatusChanged: { XCTFail("must not notify under -UITesting") },
            isUITesting: true
        )
        XCTAssertEqual(uiTestController.reconcileOnLaunch(), .skipped)
        XCTAssertEqual(uiTestService.registerCalls, 0)
        XCTAssertFalse(defaults.bool(forKey: MenuBarAgent.didAutoRegisterKey))

        // 2. First launch failure (e.g. unsigned build): does NOT lock out didAutoRegisterKey.
        let unsignedService = FakeService()
        unsignedService.status = .notFound
        unsignedService.nextRegisterStatus = .notFound
        unsignedService.registerError = FakeError(message: "Operation not permitted")
        let unsignedController = MenuBarAgentController(
            service: unsignedService,
            defaults: defaults,
            expectedHelper: readExpected,
            runningHelpers: { [] },
            restartHelper: {},
            notifyStatusChanged: {},
            isUITesting: false
        )
        XCTAssertEqual(
            unsignedController.reconcileOnLaunch(),
            .registrationFailed("Operation not permitted")
        )
        XCTAssertFalse(defaults.bool(forKey: MenuBarAgent.didAutoRegisterKey))

        // 3. First launch on signed build: auto-registers once and sets didAutoRegisterKey.
        let service = FakeService()
        service.status = .notFound
        service.nextRegisterStatus = .enabled
        var running: [RunningMenuBarHelper] = []
        var restartCalls = 0
        var notifyCalls = 0
        var restartError: Error?

        let controller = MenuBarAgentController(
            service: service,
            defaults: defaults,
            expectedHelper: readExpected,
            runningHelpers: { running },
            restartHelper: {
                restartCalls += 1
                if let restartError { throw restartError }
            },
            notifyStatusChanged: { notifyCalls += 1 },
            isUITesting: false
        )
        XCTAssertEqual(controller.reconcileOnLaunch(), .registeredOnFirstLaunch)
        XCTAssertEqual(service.registerCalls, 1)
        XCTAssertTrue(defaults.bool(forKey: MenuBarAgent.didAutoRegisterKey))
        XCTAssertEqual(notifyCalls, 1)

        // 4. After user quits menu bar (.notRegistered), subsequent launch respects opt-out.
        service.status = .notRegistered
        XCTAssertEqual(controller.reconcileOnLaunch(), .noChange)
        XCTAssertEqual(service.registerCalls, 1)

        // 5. Enabled with running helper launched AFTER bundle install -> no restart.
        let helperLaunchDate = bundleTimestamp.addingTimeInterval(30)
        service.status = .enabled
        running = [RunningMenuBarHelper(pid: 500, bundleURL: helperURL, launchDate: helperLaunchDate)]
        XCTAssertEqual(controller.reconcileOnLaunch(), .noChange)
        XCTAssertEqual(restartCalls, 0)

        // 6. Simulate an in-place Sparkle update at the EXACT SAME PATH (0.20 -> 0.21):
        // the old helper's bundleURL is unchanged and its launchDate stays at helperLaunchDate,
        // while the on-disk bundle is updated at helperLaunchDate + 120s.
        let v2Info: NSDictionary = [
            "CFBundleExecutable": "GanymedeMenuBar",
            "CFBundleShortVersionString": "0.21.0",
            "CFBundleVersion": "21",
        ]
        XCTAssertTrue(v2Info.write(to: helperContents.appendingPathComponent("Info.plist"), atomically: true))
        bundleTimestamp = helperLaunchDate.addingTimeInterval(120)
        XCTAssertEqual(controller.reconcileOnLaunch(), .restartedForUpdate)
        XCTAssertEqual(restartCalls, 1)
        XCTAssertEqual(notifyCalls, 2)

        // 7. Outdated helper restart failure surfaces cleanly.
        restartError = FakeError(message: "unregister timed out")
        XCTAssertEqual(controller.reconcileOnLaunch(), .updateRestartFailed("unregister timed out"))
        XCTAssertEqual(controller.error, "unregister timed out")
    }

    // MARK: MenuBarMenuBuilder

    func testMenuBuilderStoppedStateWithoutMainApp() {
        let snapshot = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: false,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        let items = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: snapshot,
            primaryServer: nil,
            isMainAppRunning: false,
            isServerTransitioning: false
        ))

        XCTAssertEqual(items[0], .action(title: "Open Ganymede", action: .openApp))
        XCTAssertEqual(items[1], .action(title: "Settings…", action: .openSettings))
        XCTAssertTrue(items.contains(.header("Background Server · Stopped")))
        XCTAssertTrue(items.contains(.action(title: "Start Server", action: .startBackgroundServer)))
        XCTAssertTrue(items.contains(.action(title: "View Server Log", action: .viewServerLog)))
        XCTAssertFalse(items.contains(.action(title: "Restart Server", action: .restartBackgroundServer)))
        XCTAssertFalse(items.contains(.action(title: "Stop Server", action: .stopBackgroundServer)))
        XCTAssertFalse(items.contains(.header("Recent Executions")))
        XCTAssertFalse(items.contains(.action(title: "Quit Ganymede", action: .quitMainApp)))
        XCTAssertEqual(items.last, .action(title: "Quit Menu Bar", action: .quitMenuBar))
    }

    func testMenuBuilderOffersARestartToUpdateForAStaleBackgroundServer() throws {
        let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        let stale = StaleBackgroundServer(
            pid: 1001, url: URL(string: "http://127.0.0.1:8888/")!, token: "bg-tok", root: home,
            runningVersion: "0.20.0", bundledVersion: "0.21.0", reason: .versionChanged)
        let primary = MenuBarDiscoveredServer(
            pid: 1001, url: stale.url, token: "bg-tok",
            root: home, version: "0.20.0", role: nil, kind: .primaryBackground,
            isVerifiedBundled: false, isVersionMismatched: true, openHTMLURL: nil,
            stale: stale
        )
        let kernel = MenuBarKernel(
            id: "k1", name: "python3", notebook: "orbits",
            sessionPath: "notes/orbits.ipynb", state: "idle", endpoint: primary.endpoint
        )
        func snapshot(updateReady: Bool, running: Bool = true) -> MenuBarSnapshot {
            MenuBarSnapshot.make(
                backgroundStatus: .enabled,
                backgroundRunning: running,
                embeddedRunning: false,
                embeddedError: nil,
                mcpMode: .full,
                tailnetShare: false,
                tailnetURL: nil,
                tailnetError: nil,
                kernels: [kernel],
                isUpdateReady: updateReady
            )
        }

        let items = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: snapshot(updateReady: true), primaryServer: primary, homeDirectory: home))
        XCTAssertTrue(items.contains(.header("Background Server · Update Ready")))
        XCTAssertFalse(items.contains(.header("Background Server · Running")))
        XCTAssertTrue(items.contains(.action(
            title: "Restart to Update (v0.20.0 → v0.21.0)", action: .restartBackgroundServer)))
        XCTAssertFalse(items.contains(.action(title: "Restart Server", action: .restartBackgroundServer)))
        XCTAssertTrue(items.contains(.action(title: "Stop Server", action: .stopBackgroundServer)))
        XCTAssertTrue(items.contains(.action(title: "View Server Log", action: .viewServerLog)))
        // It is the header's first item, and the old server's kernels are listed.
        let header = try XCTUnwrap(items.firstIndex(of: .header("Background Server · Update Ready")))
        XCTAssertEqual(
            items[header + 1],
            .action(title: "Restart to Update (v0.20.0 → v0.21.0)", action: .restartBackgroundServer))
        XCTAssertTrue(items.contains(.header("Running Kernels (1)")))

        // A same-version rebuild has no versions to show.
        var rebuilt = stale
        rebuilt.reason = .helperReplaced
        var rebuiltPrimary = primary
        rebuiltPrimary.stale = rebuilt
        let rebuiltItems = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: snapshot(updateReady: true), primaryServer: rebuiltPrimary, homeDirectory: home))
        XCTAssertTrue(rebuiltItems.contains(.action(title: "Restart to Update", action: .restartBackgroundServer)))

        // Not stale: the plain header and item.
        var current = primary
        current.stale = nil
        let plain = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: snapshot(updateReady: false), primaryServer: current, homeDirectory: home))
        XCTAssertTrue(plain.contains(.header("Background Server · Running")))
        XCTAssertTrue(plain.contains(.action(title: "Restart Server", action: .restartBackgroundServer)))

        // A transition still reads Updating….
        let transitioning = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: snapshot(updateReady: true), primaryServer: primary,
            isServerTransitioning: true, homeDirectory: home))
        XCTAssertTrue(transitioning.contains(.header("Background Server · Updating…")))

        // The tooltip and VoiceOver value say an update is ready.
        XCTAssertEqual(snapshot(updateReady: true).accessibilityValue, "Background server update ready · 1 kernel")
        XCTAssertEqual(snapshot(updateReady: false).accessibilityValue, "Background server running · 1 kernel")
        XCTAssertTrue(snapshot(updateReady: true).statusTooltip.contains("update ready"))
        // Not running: nothing is ready.
        XCTAssertFalse(snapshot(updateReady: true, running: false).isUpdateReady)
    }

    func testMenuBuilderRunningWithKernelsExecutionsOtherServersAndMainApp() throws {
        let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        let primary = MenuBarDiscoveredServer(
            pid: 1001, url: URL(string: "http://127.0.0.1:8888/")!, token: "bg-tok",
            root: home, version: "0.19.0", role: "background", kind: .primaryBackground,
            isVerifiedBundled: true, isVersionMismatched: false, openHTMLURL: nil
        )
        let otherWithHTML = MenuBarDiscoveredServer(
            pid: 2001, url: URL(string: "http://127.0.0.1:8891/")!, token: "o1",
            root: URL(fileURLWithPath: "/Users/me/src/fremont", isDirectory: true),
            version: "0.18.0", role: nil, kind: .otherLocal,
            isVerifiedBundled: false, isVersionMismatched: false,
            openHTMLURL: URL(fileURLWithPath: "/tmp/jpserver-2001-open.html")
        )
        let otherNoStop = MenuBarDiscoveredServer(
            pid: 2002, url: URL(string: "http://127.0.0.1:8892/")!, token: "o2",
            root: URL(fileURLWithPath: "/Users/me/src/legacy", isDirectory: true),
            version: "0.17.0", role: nil, kind: .otherLocal,
            isVerifiedBundled: false, isVersionMismatched: true,
            openHTMLURL: nil
        )

        let kNotebook = MenuBarKernel(
            id: "k1", name: "python3", notebook: "orbits",
            sessionPath: "notes/orbits.ipynb", state: "busy", endpoint: primary.endpoint
        )
        let kStandalone = MenuBarKernel(
            id: "k2", name: "cdp-node", notebook: nil,
            sessionPath: nil, state: "idle", endpoint: primary.endpoint
        )
        let kOther = MenuBarKernel(
            id: "ok1", name: "python3", notebook: "bridge",
            sessionPath: "bridge.ipynb", state: "idle", endpoint: otherWithHTML.endpoint
        )
        let execution = MenuBarExecution(
            executionID: "e1",
            kernelID: "k1",
            notebook: "orbits.ipynb",
            cellID: nil,
            runBy: "claude",
            startedAt: "2026-12-01T10:00:00Z",
            finishedAt: "2026-12-01T10:00:01.2Z",
            status: .ok
        )

        let snapshot = MenuBarSnapshot.make(
            backgroundStatus: .enabled,
            backgroundRunning: true,
            embeddedRunning: false,
            embeddedError: nil,
            mcpMode: .full,
            tailnetShare: true,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: [kNotebook, kStandalone],
            executions: [execution],
            otherServers: [
                MenuBarServerInstance(server: otherWithHTML, kernels: [kOther], canStop: true),
                MenuBarServerInstance(server: otherNoStop, kernels: [], canStop: false),
            ]
        )

        let items = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: snapshot,
            primaryServer: primary,
            isMainAppRunning: true,
            isServerTransitioning: false,
            homeDirectory: home,
            bundledVersion: "0.19.0"
        ))

        XCTAssertTrue(items.contains(.header("Background Server · Running")))
        XCTAssertTrue(items.contains(.action(title: "Restart Server", action: .restartBackgroundServer)))
        XCTAssertTrue(items.contains(.action(title: "Stop Server", action: .stopBackgroundServer)))
        XCTAssertTrue(items.contains(.info("MCP: Edit and run")))
        XCTAssertTrue(items.contains(.info("Tailnet: Background server (ganymede.toml)")))
        XCTAssertTrue(items.contains(.header("Running Kernels (2)")))

        // Primary notebook kernel submenu includes Open Notebook + controls.
        let expectedNotebookURL = try XCTUnwrap(kNotebook.openNotebookURL(serverRoot: home))
        let expectedNotebookSubmenu: MenuBarMenuItem = .submenu(title: kNotebook.label, items: [
            .action(title: "Open Notebook", action: .openNotebook(expectedNotebookURL)),
            .separator,
            .action(title: "Interrupt", action: .kernelAction(.interrupt, kNotebook)),
            .action(title: "Restart", action: .kernelAction(.restart, kNotebook)),
            .separator,
            .action(title: "Shut Down", action: .kernelAction(.shutDown, kNotebook)),
        ])
        XCTAssertTrue(items.contains(expectedNotebookSubmenu))

        // Standalone primary kernel omits Open Notebook.
        let expectedStandaloneSubmenu: MenuBarMenuItem = .submenu(title: kStandalone.label, items: [
            .action(title: "Interrupt", action: .kernelAction(.interrupt, kStandalone)),
            .action(title: "Restart", action: .kernelAction(.restart, kStandalone)),
            .separator,
            .action(title: "Shut Down", action: .kernelAction(.shutDown, kStandalone)),
        ])
        XCTAssertTrue(items.contains(expectedStandaloneSubmenu))

        // Recent Executions & Other Servers (2) present.
        XCTAssertTrue(items.contains(.header("Recent Executions")))
        XCTAssertTrue(items.contains(.info(execution.label())))
        XCTAssertTrue(items.contains(.header("Other Servers (2)")))

        // First Other Server includes openHTMLURL, kernel submenu, and Stop Server.
        let other1Menu = items.first {
            if case .submenu(let title, _) = $0 { return title == "fremont (:8891) · 1 kernel" }
            return false
        }
        guard case .submenu(_, let other1Items) = other1Menu else {
            return XCTFail("missing fremont Other Server submenu")
        }
        XCTAssertTrue(other1Items.contains(.info("~/src/fremont · v0.18.0")))
        XCTAssertTrue(other1Items.contains(.action(
            title: "Open in Browser",
            action: .openServerInBrowser(URL(fileURLWithPath: "/tmp/jpserver-2001-open.html"))
        )))
        XCTAssertTrue(other1Items.contains(.action(
            title: "Stop Server",
            action: .stopOtherServer(otherWithHTML)
        )))

        // Second Other Server shows version-mismatch subtitle, falls back to server URL, and omits Stop Server when canStop == false.
        let other2Menu = items.first {
            if case .submenu(let title, _) = $0 { return title == "legacy (:8892)" }
            return false
        }
        guard case .submenu(_, let other2Items) = other2Menu else {
            return XCTFail("missing legacy Other Server submenu")
        }
        XCTAssertTrue(other2Items.contains(.info("~/src/legacy · v0.17.0 (app v0.19.0)")))
        XCTAssertTrue(other2Items.contains(.action(
            title: "Open in Browser",
            action: .openServerInBrowser(otherNoStop.url)
        )))
        XCTAssertFalse(other2Items.contains(.action(
            title: "Stop Server",
            action: .stopOtherServer(otherNoStop)
        )))

        // Quit Ganymede shown above Quit Menu Bar when main app is running.
        XCTAssertEqual(items[items.count - 2], .action(title: "Quit Ganymede", action: .quitMainApp))
        XCTAssertEqual(items.last, .action(title: "Quit Menu Bar", action: .quitMenuBar))
    }

    func testMenuBuilderApprovalTransitioningAndServiceErrorStates() {
        let approvalSnapshot = MenuBarSnapshot.make(
            backgroundStatus: .requiresApproval,
            backgroundRunning: false,
            embeddedRunning: false,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        let approvalItems = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: approvalSnapshot, isMainAppRunning: false, isServerTransitioning: false
        ))
        XCTAssertTrue(approvalItems.contains(.header("Background Server · Needs Approval")))
        XCTAssertTrue(approvalItems.contains(.action(title: "Open Login Items…", action: .openLoginItems)))
        XCTAssertTrue(approvalItems.contains(.action(title: "Stop Server", action: .stopBackgroundServer)))

        let transitioningItems = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: MenuBarSnapshot.make(
                backgroundStatus: .enabled, backgroundRunning: true, embeddedRunning: false,
                embeddedError: nil, mcpMode: .off, tailnetShare: false, tailnetURL: nil,
                tailnetError: nil, kernels: []
            ),
            isMainAppRunning: false,
            isServerTransitioning: true
        ))
        XCTAssertTrue(transitioningItems.contains(.header("Background Server · Updating…")))
        XCTAssertTrue(transitioningItems.contains(.action(
            title: "Restart Server", action: .restartBackgroundServer, isEnabled: false
        )))
        XCTAssertTrue(transitioningItems.contains(.action(
            title: "Stop Server", action: .stopBackgroundServer, isEnabled: false
        )))

        let errorItems = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: MenuBarSnapshot.make(
                backgroundStatus: .notRegistered, backgroundRunning: false, embeddedRunning: false,
                embeddedError: "Service control failed", mcpMode: .off, tailnetShare: false,
                tailnetURL: nil, tailnetError: nil, kernels: []
            ),
            isMainAppRunning: false,
            isServerTransitioning: false,
            serviceError: "Service control failed"
        ))
        XCTAssertTrue(errorItems.contains(.header("Background Server · Error")))
        XCTAssertTrue(errorItems.contains(.info("Service control failed")))

        // Starting (enabled but not yet verified), embedded-only, actionError,
        // empty executions, and Other Server kernelsError.
        let other = MenuBarDiscoveredServer(
            pid: 9001, url: URL(string: "http://127.0.0.1:8895/")!, token: "t",
            root: URL(fileURLWithPath: "/Users/me/src/broken", isDirectory: true),
            version: "0.19.0", role: nil, kind: .otherLocal,
            isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
        )
        let startingItems = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: MenuBarSnapshot.make(
                backgroundStatus: .enabled, backgroundRunning: false, embeddedRunning: false,
                embeddedError: nil, mcpMode: .off, tailnetShare: false, tailnetURL: nil,
                tailnetError: nil, kernels: [], actionError: "Couldn’t restart k1",
                executions: [],
                otherServers: [MenuBarServerInstance(server: other, kernels: [], kernelsError: "timeout")]
            ),
            isMainAppRunning: false,
            isServerTransitioning: false
        ))
        XCTAssertTrue(startingItems.contains(.header("Background Server · Starting…")))
        XCTAssertTrue(startingItems.contains(.info("Couldn’t restart k1")))
        XCTAssertTrue(startingItems.contains(.header("Recent Executions")))
        XCTAssertTrue(startingItems.contains(.info("No recent executions")))
        if case .submenu(_, let otherItems) = startingItems.first(where: {
            if case .submenu(let title, _) = $0 { return title == "broken (:8895)" }
            return false
        }) {
            XCTAssertTrue(otherItems.contains(.info("Couldn’t load kernels: timeout")))
        } else {
            XCTFail("expected broken Other Server submenu")
        }
    }

    // MARK: Shared Config MCP Mode, Refresh Coalescer & Shared Validators

    private final class FakeConfigStore: GanymedeConfigStore, @unchecked Sendable {
        var config: [String: Any]
        var readError: Error?
        var setCalls = 0
        var patches: [[String: Any]] = []
        var setError: Error?
        init(_ config: [String: Any]) { self.config = config }
        func read() throws -> [String: Any] {
            if let readError { throw readError }
            return config
        }
        func set(_ patch: [String: Any]) throws {
            setCalls += 1
            if let setError { throw setError }
            patches.append(patch)
        }
    }

    func testServiceControlStatusReadsMigratedMCPModeFromGanymedeConfig() throws {
        // Simulate a migrated install (#995): UserDefaults has NO AppMCP.modeKey
        // and migratedKey == true, while ganymede.toml has mcp_enabled = true.
        defaults.set(true, forKey: SharedConfig.migratedKey)
        defaults.removeObject(forKey: AppMCP.modeKey)
        defaults.set(true, forKey: AppTailnet.shareKey)

        let store = FakeConfigStore(["mcp_enabled": true])
        let backend = FakeBackend()
        backend.setStatus(.enabled, for: .server)
        backend.setStatus(.enabled, for: .menubar)

        let result = ServiceControlCLI.execute(
            .action(.status),
            backend: backend,
            notify: {},
            recordMenuBarOptOut: {},
            readConfig: {
                let settings = SharedConfig.readOnlySettings(defaults: self.defaults, store: store)
                return ServiceControlConfigSummary(
                    mcpMode: settings.mcpMode,
                    tailnetShare: self.defaults.bool(forKey: AppTailnet.shareKey)
                )
            }
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(store.setCalls, 0, "readOnlySettings must never write ganymede.toml")
        XCTAssertEqual(result.response.mcpMode, .full)
        XCTAssertEqual(result.response.tailnetShare, true)

        // Round-trip through JSON codec and MenuBarMenuBuilder.
        let decoded = try XCTUnwrap(ServiceControlCLI.decode(ServiceControlCLI.encode(result.response)))
        XCTAssertEqual(decoded.mcpMode, .full)
        let snapshot = MenuBarSnapshot.make(
            backgroundStatus: decoded.server.smStatus,
            backgroundRunning: true,
            embeddedRunning: false,
            embeddedError: nil,
            mcpMode: decoded.mcpMode ?? .off,
            tailnetShare: decoded.tailnetShare ?? false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        let items = MenuBarMenuBuilder.build(from: MenuBarPresentation(snapshot: snapshot))
        XCTAssertTrue(items.contains(.info("MCP: Edit and run")))

        // Read-only and edit-only modes map cleanly too.
        store.config = ["mcp_enabled": true, "mcp_read_only": true]
        XCTAssertEqual(SharedConfig.readOnlySettings(defaults: defaults, store: store).mcpMode, .readOnly)
        store.config = ["mcp_enabled": true, "mcp_no_execute": true]
        XCTAssertEqual(SharedConfig.readOnlySettings(defaults: defaults, store: store).mcpMode, .editOnly)
        store.config = ["mcp_enabled": false]
        XCTAssertEqual(SharedConfig.readOnlySettings(defaults: defaults, store: store).mcpMode, .off)

        // No mcp_* keys: nobody chose, so Edit and run (the bundled ganymede
        // serves MCP in the background by default once #1114 is in GANYMEDE_REF).
        store.config = [:]
        XCTAssertEqual(SharedConfig.readOnlySettings(defaults: defaults, store: store).mcpMode, .full)

        // Unmigrated fallback reads UserDefaults when ganymede.toml has no mcp_* keys.
        defaults.set(false, forKey: SharedConfig.migratedKey)
        defaults.set(MCPMode.editOnly.rawValue, forKey: AppMCP.modeKey)
        store.config = [:]
        XCTAssertEqual(SharedConfig.readOnlySettings(defaults: defaults, store: store).mcpMode, .editOnly)

        // Throwing store falls back to UserDefaults when unmigrated, and returns
        // .off (with zero writes) when already migrated.
        store.readError = FakeError(message: "corrupt toml")
        XCTAssertEqual(SharedConfig.readOnlySettings(defaults: defaults, store: store).mcpMode, .editOnly)
        defaults.set(true, forKey: SharedConfig.migratedKey)
        XCTAssertEqual(SharedConfig.readOnlySettings(defaults: defaults, store: store).mcpMode, .off)
        XCTAssertEqual(store.setCalls, 0)
    }

    func testRefreshTriggerCoalescerAndPollPolicy() {
        // Periodic timer and app-lifecycle notifications never spawn
        // Ganymede --service-control or re-scan ~/Library/Jupyter/runtime/.
        XCTAssertFalse(MenuBarRefreshTrigger.timer.queriesServiceControl)
        XCTAssertFalse(MenuBarRefreshTrigger.timer.scansDiscovery)
        XCTAssertFalse(MenuBarRefreshTrigger.appLifecycle.queriesServiceControl)
        XCTAssertFalse(MenuBarRefreshTrigger.appLifecycle.scansDiscovery)

        // Every lifecycle/user trigger queries service control and scans discovery.
        let fullTriggers: [MenuBarRefreshTrigger] = [
            .launch, .menuOpen, .statusNotification, .runtimeDirectoryChange, .processExit, .postAction,
        ]
        for trigger in fullTriggers {
            XCTAssertTrue(trigger.queriesServiceControl, "\(trigger) must query service control")
            XCTAssertTrue(trigger.scansDiscovery, "\(trigger) must scan discovery")
        }

        // Coalescer upgrades pending .timer -> .appLifecycle -> .menuOpen and
        // never downgrades higher-priority pending triggers.
        var coalescer = MenuBarRefreshCoalescer()
        XCTAssertEqual(coalescer.request(.launch), .launch)
        XCTAssertTrue(coalescer.isRefreshing)
        XCTAssertNil(coalescer.request(.timer))
        XCTAssertEqual(coalescer.pending, .timer)
        XCTAssertNil(coalescer.request(.appLifecycle))
        XCTAssertEqual(coalescer.pending, .appLifecycle)
        XCTAssertNil(coalescer.request(.timer))
        XCTAssertEqual(coalescer.pending, .appLifecycle)
        XCTAssertNil(coalescer.request(.menuOpen))
        XCTAssertEqual(coalescer.pending, .menuOpen)
        XCTAssertNil(coalescer.request(.appLifecycle))
        XCTAssertEqual(coalescer.pending, .menuOpen)
        XCTAssertNil(coalescer.request(.timer))
        XCTAssertEqual(coalescer.pending, .menuOpen)
        XCTAssertEqual(coalescer.finishCurrent(), .menuOpen)
        XCTAssertNil(coalescer.pending)
        XCTAssertTrue(coalescer.isRefreshing)
        XCTAssertNil(coalescer.finishCurrent())
        XCTAssertFalse(coalescer.isRefreshing)

        // Adaptive HTTP poll intervals.
        XCTAssertEqual(
            MenuBarRefreshPolicy.pollInterval(menuIsOpen: true, hasRunningServers: false, hasActiveKernels: false),
            .seconds(2)
        )
        XCTAssertEqual(
            MenuBarRefreshPolicy.pollInterval(menuIsOpen: false, hasRunningServers: true, hasActiveKernels: true),
            .seconds(5)
        )
        XCTAssertEqual(
            MenuBarRefreshPolicy.pollInterval(menuIsOpen: false, hasRunningServers: true, hasActiveKernels: false),
            .seconds(15)
        )
        XCTAssertEqual(
            MenuBarRefreshPolicy.pollInterval(menuIsOpen: false, hasRunningServers: false, hasActiveKernels: false),
            .seconds(30)
        )

        // Live refresh policy skips idle timer ticks when nothing is running,
        // but always runs when a stale Other Server (e.g. embedded app) remains,
        // when Ganymede.app is running, or on .appLifecycle / discovery triggers.
        XCTAssertFalse(MenuBarRefreshPolicy.shouldRefreshLiveState(
            hasDiscoveredServers: false,
            isMainAppRunning: false,
            hasOtherServers: false,
            trigger: .timer
        ))
        XCTAssertTrue(MenuBarRefreshPolicy.shouldRefreshLiveState(
            hasDiscoveredServers: false,
            isMainAppRunning: false,
            hasOtherServers: true,
            trigger: .timer
        ))
        XCTAssertTrue(MenuBarRefreshPolicy.shouldRefreshLiveState(
            hasDiscoveredServers: false,
            isMainAppRunning: false,
            hasOtherServers: false,
            trigger: .appLifecycle
        ))
        XCTAssertTrue(MenuBarRefreshPolicy.shouldRefreshLiveState(
            hasDiscoveredServers: true,
            isMainAppRunning: false,
            hasOtherServers: false,
            trigger: .timer
        ))
        XCTAssertTrue(MenuBarRefreshPolicy.shouldRefreshLiveState(
            hasDiscoveredServers: false,
            isMainAppRunning: true,
            hasOtherServers: false,
            trigger: .timer
        ))
        XCTAssertTrue(MenuBarRefreshPolicy.shouldRefreshLiveState(
            hasDiscoveredServers: false,
            isMainAppRunning: false,
            hasOtherServers: false,
            trigger: .menuOpen
        ))
    }

    func testSharedValidatorsMatchAcrossAppAndHelperTargets() throws {
        for sample in ["valid_id-1", "a", "", "../escape", "bad/slash", String(repeating: "x", count: 65)] {
            XCTAssertEqual(Place.isValidMachineID(sample), ServerEndpoint.isValidMachineID(sample))
        }
        let target = directory.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = directory.appendingPathComponent("link-dir")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let missingChild = link.appendingPathComponent("future.ipynb")
        XCTAssertEqual(
            AppURL.resolvedURL(missingChild).path,
            BackgroundServer.resolvedFileURL(missingChild).path
        )
    }

    // MARK: MCP changes restart the background server (#1297)

    @MainActor
    private func makeMCPController(
        recorded: Bool, store: FakeConfigStore, backend: FakeBackend
    ) -> MCPSettingsController {
        MCPSettingsController(
            choiceRecorded: recorded,
            store: store,
            backgroundStatus: { backend.status(for: .server) },
            backend: backend
        )
    }

    @MainActor
    func testPickingShownDefaultWithNothingRecordedWritesAndMarksRecorded() throws {
        let store = FakeConfigStore([:])
        let controller = makeMCPController(recorded: false, store: store, backend: FakeBackend())
        XCTAssertTrue(try controller.record(mode: .full, images: false, current: .full, currentImages: false))
        XCTAssertEqual(store.patches.count, 1)
        XCTAssertEqual(
            NSDictionary(dictionary: store.patches[0]),
            NSDictionary(dictionary: SharedConfig.mcpPatch(mode: .full, images: false))
        )
        XCTAssertTrue(controller.choiceRecorded)
        // Recorded now: picking it again writes nothing more.
        XCTAssertFalse(try controller.record(mode: .full, images: false, current: .full, currentImages: false))
        XCTAssertEqual(store.patches.count, 1)
    }

    @MainActor
    func testSameModeWhenRecordedWritesNothing() throws {
        let store = FakeConfigStore([:])
        let controller = makeMCPController(recorded: true, store: store, backend: FakeBackend())
        XCTAssertFalse(try controller.record(mode: .editOnly, images: true, current: .editOnly, currentImages: true))
        XCTAssertEqual(store.setCalls, 0)
        XCTAssertTrue(controller.choiceRecorded)
    }

    @MainActor
    func testFailedWriteLeavesChoiceUnrecorded() {
        let store = FakeConfigStore([:])
        store.setError = FakeError(message: "disk full")
        let controller = makeMCPController(recorded: false, store: store, backend: FakeBackend())
        XCTAssertThrowsError(
            try controller.record(mode: .full, images: false, current: .full, currentImages: false)
        ) { XCTAssertEqual($0.localizedDescription, "disk full") }
        XCTAssertFalse(controller.choiceRecorded)
    }

    @MainActor
    func testMCPChangeRestartsEnabledBackgroundServerOnce() async throws {
        let backend = FakeBackend()
        backend.setStatus(.enabled, for: .server)
        let controller = makeMCPController(recorded: true, store: FakeConfigStore([:]), backend: backend)
        XCTAssertTrue(try controller.record(mode: .off, images: false, current: .full, currentImages: false))
        var finished: [Bool] = []
        controller.restartBackgroundServer { finished.append($0) }
        // A second change while the first restart waits is covered by it.
        controller.restartBackgroundServer { finished.append($0) }
        await controller.waitForRestarts()
        XCTAssertEqual(backend.ops, [.unregister(.server), .register(.server)])
        XCTAssertEqual(finished, [true])
        XCTAssertNil(controller.restartError)
    }

    @MainActor
    func testMCPChangeDoesNotRestartBackgroundServerThatIsOffOrAwaitingApproval() async throws {
        for status in [SMAppService.Status.notRegistered, .requiresApproval, .notFound] {
            let backend = FakeBackend()
            backend.setStatus(status, for: .server)
            let controller = makeMCPController(recorded: true, store: FakeConfigStore([:]), backend: backend)
            XCTAssertTrue(try controller.record(mode: .off, images: false, current: .full, currentImages: false))
            var finished: [Bool] = []
            controller.restartBackgroundServer { finished.append($0) }
            await controller.waitForRestarts()
            XCTAssertEqual(backend.ops, [], "status \(status)")
            XCTAssertEqual(finished, [], "status \(status)")
        }
    }

    // MARK: Restarting a stale background server (#1424)

    @MainActor
    func testRestartForUpdateRestartsAnEnabledServerOnceWhenStillNeeded() async {
        let backend = FakeBackend()
        backend.setStatus(.enabled, for: .server)
        let controller = makeMCPController(recorded: true, store: FakeConfigStore([:]), backend: backend)
        var asked = 0
        var finished: [Bool] = []
        let restarted = await controller.restartForUpdate(
            stillNeeded: { asked += 1; return true },
            finished: { finished.append($0) })
        XCTAssertTrue(restarted)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(finished, [true])
        XCTAssertEqual(backend.ops, [.unregister(.server), .register(.server)])
        XCTAssertNil(controller.restartError)
    }

    @MainActor
    func testRestartForUpdateDoesNothingWhenTheServerIsNotEnabled() async {
        for status in [SMAppService.Status.notRegistered, .requiresApproval, .notFound] {
            let backend = FakeBackend()
            backend.setStatus(status, for: .server)
            let controller = makeMCPController(recorded: true, store: FakeConfigStore([:]), backend: backend)
            var asked = 0
            let restarted = await controller.restartForUpdate(stillNeeded: { asked += 1; return true })
            XCTAssertFalse(restarted, "status \(status)")
            XCTAssertEqual(asked, 0, "status \(status)")
            XCTAssertEqual(backend.ops, [], "status \(status)")
        }
    }

    @MainActor
    func testRestartForUpdateReturnsFalseWhenARestartIsAlreadyWaiting() async {
        let backend = FakeBackend()
        backend.setStatus(.enabled, for: .server)
        let controller = makeMCPController(recorded: true, store: FakeConfigStore([:]), backend: backend)
        // The MCP settings' restart is queued and has not started.
        XCTAssertTrue(controller.restartBackgroundServer())
        var asked = 0
        let restarted = await controller.restartForUpdate(stillNeeded: { asked += 1; return true })
        XCTAssertFalse(restarted)
        XCTAssertEqual(asked, 0)
        await controller.waitForRestarts()
        // The waiting restart ran, and it covers this one.
        XCTAssertEqual(backend.ops, [.unregister(.server), .register(.server)])
    }

    @MainActor
    func testRestartForUpdateSkipsTheRestartWhenNoLongerNeeded() async {
        let backend = FakeBackend()
        backend.setStatus(.enabled, for: .server)
        let controller = makeMCPController(recorded: true, store: FakeConfigStore([:]), backend: backend)
        var finished: [Bool] = []
        let restarted = await controller.restartForUpdate(
            stillNeeded: { false }, finished: { finished.append($0) })
        XCTAssertFalse(restarted)
        XCTAssertEqual(finished, [])
        XCTAssertEqual(backend.ops, [])
        // The gate is free again: the next restart queues.
        XCTAssertTrue(controller.restartBackgroundServer())
        await controller.waitForRestarts()
        XCTAssertEqual(backend.ops, [.unregister(.server), .register(.server)])
    }

    @MainActor
    func testRestartErrorIsKeptThenClearedWhenTheNextChangeStarts() async throws {
        let backend = FakeBackend()
        backend.setStatus(.enabled, for: .server)
        backend.registerError[.server] = FakeError(message: "register failed")
        let controller = makeMCPController(recorded: true, store: FakeConfigStore([:]), backend: backend)
        XCTAssertTrue(try controller.record(mode: .off, images: false, current: .full, currentImages: false))
        var finished: [Bool] = []
        controller.restartBackgroundServer { finished.append($0) }
        await controller.waitForRestarts()
        XCTAssertEqual(finished, [true])
        XCTAssertEqual(controller.restartError, "register failed")

        XCTAssertTrue(try controller.record(mode: .full, images: false, current: .off, currentImages: false))
        XCTAssertNil(controller.restartError)
    }

    func testRestartServerIfEnabledChecksStatusItself() throws {
        let backend = FakeBackend()
        backend.setStatus(.requiresApproval, for: .server)
        XCTAssertFalse(try ServiceControlCLI.restartServerIfEnabled(backend: backend))
        XCTAssertEqual(backend.ops, [])
    }

    func testRestartGateCoalescesQueuedRestarts() {
        var gate = BackgroundServerRestartGate()
        XCTAssertTrue(gate.request(status: .enabled))
        // Two more changes while the first waits add nothing.
        XCTAssertFalse(gate.request(status: .enabled))
        XCTAssertFalse(gate.request(status: .enabled))
        // The queued restart starts: a change now queues the next one.
        gate.started()
        XCTAssertTrue(gate.request(status: .enabled))
        XCTAssertFalse(gate.request(status: .enabled))
    }

    func testRestartGateIgnoresServerThatIsNotEnabled() {
        var gate = BackgroundServerRestartGate()
        for status in [SMAppService.Status.notRegistered, .requiresApproval, .notFound] {
            XCTAssertFalse(gate.request(status: status), "\(status)")
        }
        XCTAssertFalse(gate.queued)
        XCTAssertTrue(gate.request(status: .enabled))
    }

    func testBackgroundServerRestartErrorIsThrownForSettings() {
        let backend = FakeBackend()
        backend.setStatus(.enabled, for: .server)
        backend.registerError[.server] = FakeError(message: "register failed")
        XCTAssertThrowsError(try ServiceControlCLI.restartServerIfEnabled(backend: backend)) {
            XCTAssertEqual($0.localizedDescription, "register failed")
        }
    }
}
#endif
