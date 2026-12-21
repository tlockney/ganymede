@testable import DeviceBridge
import XCTest

/// The server's reported writes, kept so a check can tell the server's own
/// write from a change made outside the app (#584).
final class ServerWriteLogTests: XCTestCase {
    private let path = "/n/a.ipynb"

    func testASingleWriteLeadsFromItsBeforeToItsAfter() {
        let log = ServerWriteLog()
        log.record(path: path, before: "1:1:1", after: "2:2:2")
        XCTAssertTrue(log.leads(path: path, from: "1:1:1", to: "2:2:2"))
        XCTAssertFalse(log.leads(path: path, from: "2:2:2", to: "1:1:1"), "not backwards")
        XCTAssertFalse(log.leads(path: path, from: "9:9:9", to: "2:2:2"), "from a stamp it didn't start at")
        XCTAssertFalse(log.leads(path: "/n/b.ipynb", from: "1:1:1", to: "2:2:2"), "another file")
    }

    func testWritesBackToBackAreFollowedInAChain() {
        let log = ServerWriteLog()
        log.record(path: path, before: "1:1:1", after: "2:2:2")
        log.record(path: path, before: "2:2:2", after: "3:3:3")
        log.record(path: path, before: "3:3:3", after: "4:4:4")
        XCTAssertTrue(log.leads(path: path, from: "1:1:1", to: "4:4:4"))
        XCTAssertTrue(log.leads(path: path, from: "2:2:2", to: "4:4:4"))
        XCTAssertFalse(log.leads(path: path, from: "1:1:1", to: "5:5:5"))
    }

    func testAGapInTheChainBreaksIt() {
        let log = ServerWriteLog()
        // An outside change took the file from 2 to 7 between the writes.
        log.record(path: path, before: "1:1:1", after: "2:2:2")
        log.record(path: path, before: "7:7:7", after: "8:8:8")
        XCTAssertFalse(log.leads(path: path, from: "1:1:1", to: "8:8:8"))
        XCTAssertTrue(log.leads(path: path, from: "1:1:1", to: "2:2:2"))
    }

    func testAFileCreatedByTheServerLeadsFromNothingNotFromAStamp() {
        let log = ServerWriteLog()
        log.record(path: path, before: nil, after: "5:5:5")
        XCTAssertFalse(log.leads(path: path, from: "1:1:1", to: "5:5:5"))
        // A write that couldn't be read afterwards leads nowhere.
        log.record(path: path, before: "5:5:5", after: nil)
        XCTAssertFalse(log.leads(path: path, from: "5:5:5", to: "6:6:6"))
    }

    func testACycleEndsAndStillFindsTheWayOut() {
        let log = ServerWriteLog()
        log.record(path: path, before: "1:1:1", after: "2:2:2")
        log.record(path: path, before: "2:2:2", after: "1:1:1")
        log.record(path: path, before: "1:1:1", after: "3:3:3")
        XCTAssertTrue(log.leads(path: path, from: "1:1:1", to: "3:3:3"))
        XCTAssertFalse(log.leads(path: path, from: "1:1:1", to: "4:4:4"), "returns instead of looping")
    }

    func testTheSameStampIsReachedWithoutAWrite() {
        XCTAssertTrue(ServerWriteLog().leads(path: path, from: "1:1:1", to: "1:1:1"))
    }

    func testOnlyTheLastTransitionsOfAFileAreKept() {
        let log = ServerWriteLog()
        for step in 0..<(ServerWriteLog.perPath + 5) {
            log.record(path: path, before: "\(step)", after: "\(step + 1)")
        }
        let last = ServerWriteLog.perPath + 5
        XCTAssertTrue(log.leads(path: path, from: "5", to: "\(last)"), "the last \(ServerWriteLog.perPath) are there")
        XCTAssertFalse(log.leads(path: path, from: "0", to: "\(last)"), "the first ones were dropped")
    }

    func testOnlyTheLatestFilesAreKept() {
        let log = ServerWriteLog()
        for index in 0..<(ServerWriteLog.paths + 1) {
            log.record(path: "/n/\(index).ipynb", before: "1", after: "2")
        }
        XCTAssertFalse(log.leads(path: "/n/0.ipynb", from: "1", to: "2"), "the oldest file was dropped")
        XCTAssertTrue(log.leads(path: "/n/1.ipynb", from: "1", to: "2"))
        XCTAssertTrue(log.leads(path: "/n/\(ServerWriteLog.paths).ipynb", from: "1", to: "2"))
    }

    func testTheFileReportedLongestAgoIsTheOneDropped() {
        let log = ServerWriteLog()
        for index in 0..<ServerWriteLog.paths {
            log.record(path: "/n/\(index).ipynb", before: "1", after: "2")
        }
        log.record(path: "/n/0.ipynb", before: "2", after: "3")
        log.record(path: "/n/\(ServerWriteLog.paths).ipynb", before: "1", after: "2")
        XCTAssertTrue(log.leads(path: "/n/0.ipynb", from: "1", to: "3"), "reported again, so kept")
        XCTAssertFalse(log.leads(path: "/n/1.ipynb", from: "1", to: "2"), "reported longest ago")
        XCTAssertTrue(log.leads(path: "/n/2.ipynb", from: "1", to: "2"))
    }

    /// `begin`, `record`, `cancel` run on the server's threads and `explain`
    /// / `leads` on the main actor.
    func testRecordingFromManyThreadsLosesNothing() {
        let log = ServerWriteLog()
        let writers = 8
        DispatchQueue.concurrentPerform(iterations: writers) { index in
            let p = "/n/\(index).ipynb"
            log.begin(path: p, before: "1", after: "2")
            XCTAssertNotEqual(log.explain(path: p, from: "1", to: "2"), .unexplained)
            log.record(path: p, before: "1", after: "2")
            _ = log.leads(path: p, from: "1", to: "2")
        }
        for index in 0..<writers {
            XCTAssertTrue(log.leads(path: "/n/\(index).ipynb", from: "1", to: "2"))
        }
    }

    // MARK: Pending and cancelled writes (#949)

    func testPendingWriteExplainsIncomingStampUntilWroteOrCancelled() {
        let log = ServerWriteLog()
        log.begin(path: path, before: "1:1:1", after: "2:2:2")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "2:2:2"), .pending)
        XCTAssertFalse(log.leads(path: path, from: "1:1:1", to: "2:2:2"), "not completed yet")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "3:3:3"), .unexplained, "another stamp is not explained")
        XCTAssertEqual(log.explain(path: path, from: "9:9:9", to: "2:2:2"), .unexplained, "different starting stamp")
        XCTAssertEqual(log.explain(path: "/n/b.ipynb", from: "1:1:1", to: "2:2:2"), .unexplained, "another file")

        log.record(path: path, before: "1:1:1", after: "2:2:2")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "2:2:2"), .completed)
        XCTAssertTrue(log.leads(path: path, from: "1:1:1", to: "2:2:2"))
    }

    func testCancelledPendingWriteRollsBackWithoutRecordingTransition() {
        let log = ServerWriteLog()
        log.begin(path: path, before: "1:1:1", after: "2:2:2")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "2:2:2"), .pending)
        log.cancel(path: path, before: "1:1:1", after: "2:2:2")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "2:2:2"), .unexplained)
        XCTAssertFalse(log.leads(path: path, from: "1:1:1", to: "2:2:2"))
        // Cancelling an unknown entry is a safe no-op.
        log.cancel(path: path, before: "1:1:1", after: "2:2:2")
        log.cancel(path: "/n/unknown.ipynb", before: "1:1:1", after: "2:2:2")
    }

    func testPendingInPlaceChunkWriteWithNilAfterExplainsAnyStampUntilResolved() {
        let log = ServerWriteLog()
        log.begin(path: path, before: "1:1:1", after: nil)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "1:2:1"), .pending)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "9:9:9"), .pending)
        XCTAssertFalse(log.leads(path: path, from: "1:1:1", to: "1:2:1"))
        XCTAssertEqual(log.explain(path: path, from: "7:7:7", to: "1:2:1"), .unexplained, "must start from a reachable stamp")

        // Completing the chunk write clears the wildcard pending entry.
        log.record(path: path, before: "1:1:1", after: "1:2:1")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "1:2:1"), .completed)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "9:9:9"), .unexplained, "wildcard pending entry was cleared")
    }

    func testCancelledInPlaceChunkWriteClearsPendingWildcard() {
        let log = ServerWriteLog()
        log.begin(path: path, before: "1:1:1", after: nil)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "1:2:1"), .pending)
        log.cancel(path: path, before: "1:1:1", after: nil)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "1:2:1"), .unexplained)
    }

    func testPendingWriteChainsAfterCompletedWrites() {
        let log = ServerWriteLog()
        log.record(path: path, before: "1:1:1", after: "2:2:2")
        log.begin(path: path, before: "2:2:2", after: "3:3:3")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "2:2:2"), .completed)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "3:3:3"), .pending)
        log.cancel(path: path, before: "2:2:2", after: "3:3:3")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "3:3:3"), .unexplained)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "2:2:2"), .completed)

        // Completed write followed by chunk append (`after == nil`).
        log.begin(path: path, before: "2:2:2", after: nil)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "4:4:4"), .pending)
        log.record(path: path, before: "2:2:2", after: "4:4:4")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "4:4:4"), .completed)
    }

    func testPendingNewFileDoesNotExplainStampedAnswerButHoldsUnstamped() {
        let log = ServerWriteLog()
        log.begin(path: path, before: nil, after: "5:5:5")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "5:5:5"), .unexplained, "stamped answer for deleted file is not kept")
        XCTAssertEqual(log.explain(path: path, from: nil, to: "5:5:5"), .pending, "unstamped answer waits for wrote")
        XCTAssertEqual(log.explain(path: path, from: nil, to: "6:6:6"), .unexplained)
        log.cancel(path: path, before: nil, after: "5:5:5")
        XCTAssertEqual(log.explain(path: path, from: nil, to: "5:5:5"), .unexplained)
    }

    func testMultipleConcurrentPendingWritesOnSamePathResolveIndependently() {
        let log = ServerWriteLog()
        log.begin(path: path, before: "1:1:1", after: "2:2:2")
        log.begin(path: path, before: "1:1:1", after: "3:3:3")
        log.cancel(path: path, before: "1:1:1", after: "2:2:2")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "2:2:2"), .unexplained)
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "3:3:3"), .pending)
        log.record(path: path, before: "1:1:1", after: "3:3:3")
        XCTAssertEqual(log.explain(path: path, from: "1:1:1", to: "3:3:3"), .completed)

        // Exact match takes precedence over a nil-after chunk entry when both exist.
        log.begin(path: path, before: "3:3:3", after: nil)
        log.begin(path: path, before: "3:3:3", after: "4:4:4")
        log.record(path: path, before: "3:3:3", after: "4:4:4")
        XCTAssertEqual(log.explain(path: path, from: "3:3:3", to: "4:4:4"), .completed)
        XCTAssertEqual(log.explain(path: path, from: "3:3:3", to: "9:9:9"), .pending, "chunk entry remains open")
        log.cancel(path: path, before: "3:3:3", after: nil)
        XCTAssertEqual(log.explain(path: path, from: "3:3:3", to: "9:9:9"), .unexplained)

        // Duplicate nil-after entries decrement one at a time.
        log.begin(path: path, before: "4:4:4", after: nil)
        log.begin(path: path, before: "4:4:4", after: nil)
        log.cancel(path: path, before: "4:4:4", after: nil)
        XCTAssertEqual(log.explain(path: path, from: "4:4:4", to: "5:5:5"), .pending)
        log.cancel(path: path, before: "4:4:4", after: nil)
        XCTAssertEqual(log.explain(path: path, from: "4:4:4", to: "5:5:5"), .unexplained)
    }

    func testCompletedPathEvictionDoesNotDropAnInFlightPendingWrite() {
        let log = ServerWriteLog()
        log.begin(path: "/n/0.ipynb", before: "1", after: "2")
        for index in 1...(ServerWriteLog.paths + 5) {
            log.record(path: "/n/\(index).ipynb", before: "1", after: "2")
        }
        XCTAssertEqual(log.explain(path: "/n/0.ipynb", from: "1", to: "2"), .pending)
    }

    func testCycleInPendingWritesTerminates() {
        let log = ServerWriteLog()
        log.begin(path: path, before: "1", after: "2")
        log.begin(path: path, before: "2", after: "1")
        XCTAssertEqual(log.explain(path: path, from: "1", to: "3"), .unexplained)
        XCTAssertEqual(log.explain(path: path, from: "1", to: "2"), .pending)
    }

    /// Concurrent `explain` during `begin` -> `record` never observes a gap
    /// where neither pending nor completed explains the write.
    func testExplainNeverSeesAGapBetweenPendingAndRecord() {
        let log = ServerWriteLog()
        let iterations = 500
        let queue = DispatchQueue(label: "server-write-race", attributes: .concurrent)
        for i in 0..<iterations {
            let p = "/n/race-\(i).ipynb"
            log.begin(path: p, before: "1", after: "2")
            let group = DispatchGroup()
            group.enter()
            queue.async {
                log.record(path: p, before: "1", after: "2")
                group.leave()
            }
            let result = log.explain(path: p, from: "1", to: "2")
            group.wait()
            XCTAssertTrue(result == .pending || result == .completed, "got \(result) on iteration \(i)")
        }
    }
}
