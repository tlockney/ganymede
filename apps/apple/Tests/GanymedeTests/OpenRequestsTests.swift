#if os(macOS)
import AppKit
import Observation
import XCTest

/// Files the Finder asks the Mac app to open, and which window shows them
/// (#228).
@MainActor
final class OpenRequestsTests: XCTestCase {
    private let a = URL(fileURLWithPath: "/Users/me/a.ipynb")
    private let b = URL(fileURLWithPath: "/Users/me/b.ipynb")

    func testTheBlankWindowAtLaunchShowsTheFirstFile() {
        let requests = OpenRequests()
        requests.add([a, b])
        requests.finishLaunching()
        let (shown, others) = requests.take(blank: true)
        XCTAssertEqual(shown, .file(a))
        XCTAssertEqual(others, [.file(b)])
        XCTAssertTrue(requests.pending.isEmpty)
    }

    func testAWindowShowingSomethingOpensEveryFileInItsOwnWindow() {
        let requests = OpenRequests()
        requests.add([a, b])
        let (shown, others) = requests.take(blank: false)
        XCTAssertNil(shown)
        XCTAssertEqual(others, [.file(a), .file(b)])
    }

    func testAfterLaunchABlankWindowKeepsWhatItShows() {
        let requests = OpenRequests()
        requests.finishLaunching()
        requests.add([a])
        let (shown, others) = requests.take(blank: true)
        XCTAssertNil(shown)
        XCTAssertEqual(others, [.file(a)])
    }

    func testOnlyTheFirstWindowGetsThem() {
        let requests = OpenRequests()
        requests.add([a])
        _ = requests.take(blank: false)
        let (shown, others) = requests.take(blank: true)
        XCTAssertNil(shown)
        XCTAssertTrue(others.isEmpty)
    }

    func testEachFileOnceAndOnlyFiles() {
        let requests = OpenRequests()
        requests.add([a, a, URL(string: "https://example.com/c.ipynb")!])
        XCTAssertEqual(requests.pending, [.file(a)])
    }

    func testARestoredWindowLeavesThemToTheBlankLaunchWindow() {
        let requests = OpenRequests()
        let restored = UUID(), blank = UUID()
        requests.register(restored, blank: false)
        requests.register(blank, blank: true)
        requests.add([a])
        requests.finishLaunching()
        let first = requests.take(blank: false)
        XCTAssertNil(first.shown)
        XCTAssertTrue(first.others.isEmpty)
        XCTAssertEqual(requests.take(blank: true).shown, .file(a))
    }

    func testWithNoNotebookWindowEachOpensInANewOne() {
        let requests = OpenRequests()
        requests.finishLaunching()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        requests.add([a, b])
        XCTAssertEqual(opened, [.file(a), .file(b)])
        XCTAssertTrue(requests.pending.isEmpty)
    }

    func testAfterLaunchTheyOpenAtOnceEvenWithNotebookWindows() {
        let requests = OpenRequests()
        requests.finishLaunching()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        requests.register(UUID(), blank: false)
        requests.register(UUID(), blank: true)
        requests.add([a])
        XCTAssertEqual(opened, [.file(a)])
        XCTAssertTrue(requests.pending.isEmpty)
    }

    func testAfterLaunchWithNoWindowYetTheyWait() {
        let requests = OpenRequests()
        requests.finishLaunching()
        requests.add([a])
        XCTAssertEqual(requests.pending, [.file(a)])
    }

    // MARK: open(_:), for links (#1385)

    private let machineFile = WindowTarget.machineFile(machine: "7F0E1D2C-3B4A-4C5D-8E6F-7A8B9C0D1E2F", path: "/n/a.ipynb")

    func testALinkAtLaunchWaitsAndIsBroughtForwardWhenLaunchEnds() {
        let requests = OpenRequests()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        requests.open(machineFile)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(requests.pending, [machineFile])
        requests.finishLaunching()
        XCTAssertEqual(opened, [machineFile])
        XCTAssertTrue(requests.pending.isEmpty)
        XCTAssertEqual(requests.front, machineFile)
    }

    func testALinkAtLaunchGoesToTheBlankWindow() {
        let requests = OpenRequests()
        requests.open(machineFile)
        requests.finishLaunching()
        XCTAssertEqual(requests.take(blank: true).shown, machineFile)
    }

    func testALinkAfterLaunchOpensAtOnce() {
        let requests = OpenRequests()
        requests.finishLaunching()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        requests.open(machineFile)
        XCTAssertEqual(opened, [machineFile])
        XCTAssertTrue(requests.pending.isEmpty)
        XCTAssertNil(requests.front)
        // A second link goes to openWindow too, which brings forward the
        // window already showing it, as `add` does after launch.
        requests.open(machineFile)
        XCTAssertEqual(opened, [machineFile, machineFile])
        XCTAssertTrue(requests.pending.isEmpty)
    }

    func testALinkAfterLaunchWithNoWindowWaitsOnce() {
        let requests = OpenRequests()
        requests.finishLaunching()
        requests.open(machineFile)
        requests.open(machineFile)
        XCTAssertEqual(requests.pending, [machineFile])
    }

    func testALinkAfterLaunchUsesTheMenusWindowWhenNoNotebookWindowExists() {
        let requests = OpenRequests()
        requests.finishLaunching()
        var opened: [WindowTarget] = []
        requests.fallbackOpenWindow = { opened.append($0) }
        requests.open(machineFile)
        XCTAssertEqual(opened, [machineFile])
    }

    func testFilesFromAnOpenDocumentsEvent() {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenDocuments),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(fileURL: a), at: 1)
        list.insert(NSAppleEventDescriptor(fileURL: b), at: 2)
        event.setParam(list, forKeyword: keyDirectObject)
        XCTAssertEqual(OpenRequests.fileURLs(in: event), [a, b])

        event.setParam(NSAppleEventDescriptor(fileURL: a), forKeyword: keyDirectObject)
        XCTAssertEqual(OpenRequests.fileURLs(in: event), [a])
    }

    func testFilesThatComeLateInLaunchStillGoToTheBlankWindow() {
        // AppKit can deliver them after applicationDidFinishLaunching; the
        // app ends launch a moment later (#266).
        let requests = OpenRequests()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        requests.register(UUID(), blank: true)
        requests.add([a])
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(requests.take(blank: true).shown, .file(a))
        requests.finishLaunching()
        XCTAssertTrue(opened.isEmpty)
    }

    func testFilesNoWindowTookAtLaunchOpenWhenLaunchEnds() {
        let requests = OpenRequests()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        requests.add([a, b])
        requests.finishLaunching()
        XCTAssertEqual(opened, [.file(a), .file(b)])
        XCTAssertTrue(requests.pending.isEmpty)
    }

    func testAColdLaunchWithNoWindowOpensThemFromTheMenus() {
        // Launched from the Finder, SwiftUI made no window (#266).
        let requests = OpenRequests()
        var opened: [WindowTarget] = []
        requests.fallbackOpenWindow = { opened.append($0) }
        requests.add([a])
        XCTAssertTrue(opened.isEmpty)
        requests.finishLaunching()
        XCTAssertEqual(opened, [.file(a)])
    }

    func testTheFirstFileAtLaunchIsBroughtForwardWhenLaunchEnds() {
        // Restored windows can come back in front of it (#268).
        let requests = OpenRequests()
        requests.add([a, b])
        XCTAssertNil(requests.front)
        _ = requests.take(blank: false)
        requests.finishLaunching()
        XCTAssertEqual(requests.front, .file(a))
        requests.broughtForward()
        XCTAssertNil(requests.front)
    }

    func testNothingIsBroughtForwardAfterAPlainLaunch() {
        let requests = OpenRequests()
        requests.finishLaunching()
        XCTAssertNil(requests.front)
    }

    // MARK: Windows waiting for their saved tabs (#1224)

    func testHeldFilesOutlastLaunchAndTheBlankWindowStillShowsOne() {
        let requests = OpenRequests()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        let window = UUID()
        requests.hold(window)
        requests.add([a])
        XCTAssertNil(requests.take(blank: true).shown)
        requests.finishLaunching()
        XCTAssertEqual(requests.pending, [.file(a)])
        XCTAssertNil(requests.front)
        requests.register(window, blank: true)
        requests.release(window)
        XCTAssertFalse(requests.isHeld)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(requests.front, .file(a))
        XCTAssertEqual(requests.take(blank: true).shown, .file(a))
    }

    func testHeldFilesOpenOnceEveryWindowHasItsTabs() {
        let requests = OpenRequests()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        let first = UUID(), second = UUID()
        requests.hold(first)
        requests.hold(second)
        requests.add([a])
        requests.finishLaunching()
        requests.register(first, blank: false)
        requests.release(first)
        XCTAssertTrue(requests.isHeld)
        XCTAssertTrue(requests.take(blank: false).others.isEmpty)
        requests.register(second, blank: false)
        requests.release(second)
        XCTAssertEqual(opened, [.file(a)])
        XCTAssertTrue(requests.pending.isEmpty)
    }

    func testAWindowSettledBeforeLaunchEndsTakesThem() {
        let requests = OpenRequests()
        let window = UUID()
        requests.hold(window)
        requests.add([a])
        requests.register(window, blank: false)
        requests.release(window)
        XCTAssertEqual(requests.take(blank: false).others, [.file(a)])
    }

    func testFilesAskedForAfterLaunchWaitWhileHeld() {
        let requests = OpenRequests()
        requests.finishLaunching()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        let window = UUID()
        requests.hold(window)
        requests.add([a])
        XCTAssertTrue(opened.isEmpty)
        requests.release(window)
        XCTAssertEqual(opened, [.file(a)])
        requests.release(window)
        XCTAssertEqual(opened, [.file(a)], "a second release does nothing")
    }

    func testAMachineLinkWaitsOnlyWhileAWindowDoes() {
        let requests = OpenRequests()
        requests.finishLaunching()
        var opened: [WindowTarget] = []
        requests.openWindow = { opened.append($0) }
        var shown: [WindowTarget] = []
        requests.openLink(machineFile) { shown.append($0) }
        XCTAssertEqual(shown, [machineFile])
        XCTAssertTrue(requests.pending.isEmpty)

        let window = UUID()
        requests.hold(window)
        requests.openLink(machineFile) { shown.append($0) }
        XCTAssertEqual(shown, [machineFile], "not shown past the hold")
        XCTAssertEqual(requests.pending, [machineFile])
        XCTAssertTrue(opened.isEmpty)
        requests.release(window)
        XCTAssertEqual(opened, [machineFile])
    }

    func testOneChangePerBatch() {
        let requests = OpenRequests()
        let changes = Counter()
        Self.watch(requests, counting: changes)
        requests.add([a, b])
        XCTAssertEqual(changes.value, 1)
    }

    /// Counts each change to `pending`, watching again after each one:
    /// Observation tells only of the next change.
    private static func watch(_ requests: OpenRequests, counting changes: Counter) {
        withObservationTracking {
            _ = requests.pending
        } onChange: {
            MainActor.assumeIsolated {
                changes.value += 1
                watch(requests, counting: changes)
            }
        }
    }
}

private final class Counter {
    var value = 0
}
#endif
