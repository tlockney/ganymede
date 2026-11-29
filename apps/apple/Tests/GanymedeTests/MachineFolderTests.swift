import XCTest

/// Per-remote start folder navigation and missing-folder fallback (#827).
final class MachineFolderTests: XCTestCase {
    private let id = "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
    private let server = URL(string: "http://127.0.0.1:8123/?token=abc")!

    private func machineURL(_ path: String) throws -> URL {
        try XCTUnwrap(FolderEntry.machineURL(id, path: path))
    }

    func testParentFolderStepsUpToRootOnlyForRemoteMachines() throws {
        let place = Place.machine(id)
        let sub = try machineURL("projects/2026/moons")
        let mid = try machineURL("projects/2026")
        let top = try machineURL("projects")
        let root = try machineURL("")

        XCTAssertEqual(MachineFolder.parentFolder(of: sub, in: place), mid)
        XCTAssertEqual(MachineFolder.parentFolder(of: mid, in: place), top)
        XCTAssertEqual(MachineFolder.parentFolder(of: top, in: place), root)
        XCTAssertNil(MachineFolder.parentFolder(of: root, in: place))

        // Verified loopback remote keeps the same parent navigation.
        XCTAssertEqual(MachineFolder.parentFolder(of: top, in: .thisMac(id)), root)
        XCTAssertNil(MachineFolder.parentFolder(of: root, in: .thisMac(id)))

        // Local places never step up from the sidebar header.
        let localFolder = URL(fileURLWithPath: "/Users/me/notes", isDirectory: true)
        XCTAssertNil(MachineFolder.parentFolder(of: localFolder, in: .thisDevice))
        let routed = try XCTUnwrap(FolderEntry.machineURL(ThisMacServers.backgroundMountID, path: "Users/me/notes"))
        XCTAssertNil(MachineFolder.parentFolder(of: routed, in: .thisMac(ThisMacServers.backgroundMountID)))
    }

    func testSectionTitleFormatsMachineAndLocalFolders() throws {
        XCTAssertEqual(
            MachineFolder.sectionTitle(for: try machineURL(""), in: .machine(id), showFullLocalPath: true),
            "/"
        )
        XCTAssertEqual(
            MachineFolder.sectionTitle(for: try machineURL("projects/moons"), in: .machine(id), showFullLocalPath: true),
            "moons"
        )
        XCTAssertEqual(
            MachineFolder.sectionTitle(for: URL(fileURLWithPath: "/", isDirectory: true), in: .thisDevice, showFullLocalPath: true),
            "/"
        )
        XCTAssertEqual(
            MachineFolder.sectionTitle(for: URL(fileURLWithPath: "/Users/me/notes", isDirectory: true), in: .thisDevice, showFullLocalPath: false),
            "notes"
        )
    }

    func testMissingStartFolderFallsBackToRootWithNotice() async throws {
        let stub = MachineFileSourceTests.Stub(
            (404, ["message": "No such file or directory: work/missing"]),
            (200, [
                "type": "directory",
                "path": "",
                "content": [
                    ["name": "Io.ipynb", "type": "notebook", "path": "Io.ipynb"],
                ],
            ] as [String: Any])
        )
        let source = MachineFileSource(id: id, server: server, send: { stub.respond($0) })
        let start = try machineURL("work/missing")

        do {
            _ = try await source.list(start)
            XCTFail("expected missing start folder to fail listing")
        } catch {
            let fallback = try XCTUnwrap(MachineFolder.fallbackIfMissingStartFolder(
                error: error,
                folder: start,
                startFolder: "work/missing",
                place: .machine(id),
                machineName: "m4mini"
            ))
            XCTAssertEqual(fallback.root, try machineURL(""))
            XCTAssertEqual(fallback.notice, "Start folder “work/missing” wasn’t found on m4mini — showing the root folder.")

            let rootEntries = try await source.list(fallback.root)
            XCTAssertEqual(rootEntries.map(\.name), ["Io.ipynb"])
        }
    }

    func testStartFolderPointingToAFileFallsBackToRootWithNotice() async throws {
        let stub = MachineFileSourceTests.Stub(
            (200, ["type": "notebook", "path": "Io.ipynb"])
        )
        let source = MachineFileSource(id: id, server: server, send: { stub.respond($0) })
        let start = try machineURL("Io.ipynb")

        do {
            _ = try await source.list(start)
            XCTFail("expected file at start folder path to fail folder listing")
        } catch {
            let fallback = try XCTUnwrap(MachineFolder.fallbackIfMissingStartFolder(
                error: error,
                folder: start,
                startFolder: "/Io.ipynb/",
                place: .machine(id),
                machineName: nil
            ))
            XCTAssertEqual(fallback.root, try machineURL(""))
            XCTAssertEqual(fallback.notice, "Start folder “Io.ipynb” wasn’t found — showing the root folder.")
        }
    }

    func testOfflineMountAuthAndNonStartFolderErrorsDoNotTriggerStartFallback() throws {
        let start = try machineURL("work/missing")
        let other = try machineURL("work/other")
        let root = try machineURL("")

        let nonFallbackErrors: [Error] = [
            FileSourceError.server(status: 404, message: "No machine \"\(id)\" is mounted"),
            FileSourceError.server(status: 502, message: nil),
            FileSourceError.server(status: 401, message: "Unauthorized"),
            URLError(.cannotConnectToHost),
        ]
        for error in nonFallbackErrors {
            XCTAssertNil(MachineFolder.fallbackIfMissingStartFolder(
                error: error, folder: start, startFolder: "work/missing",
                place: .machine(id), machineName: "m4mini"
            ))
        }

        // A 404 for another folder (or once already at root) doesn't trigger the start-folder fallback.
        let notFound = FileSourceError.server(status: 404, message: "Not Found")
        XCTAssertNil(MachineFolder.fallbackIfMissingStartFolder(
            error: notFound, folder: other, startFolder: "work/missing",
            place: .machine(id), machineName: "m4mini"
        ))
        XCTAssertNil(MachineFolder.fallbackIfMissingStartFolder(
            error: notFound, folder: root, startFolder: "work/missing",
            place: .machine(id), machineName: "m4mini"
        ))
        XCTAssertNil(MachineFolder.fallbackIfMissingStartFolder(
            error: notFound, folder: start, startFolder: nil,
            place: .machine(id), machineName: "m4mini"
        ))
    }
}
