#if os(macOS)
import AppKit
import XCTest

/// `MacMachineUITestCase`'s saving and putting back of the pasteboard. It
/// launches no app.
@MainActor
final class MacPasteboardUITests: MacMachineUITestCase {
    /// Each item comes back with its types in the order it had them, and
    /// their data (#1223). The test puts back what the pasteboard held before.
    func testRestoringThePasteboardKeepsEachItemsTypeOrder() {
        // A failure that stops the test would skip the `defer`.
        continueAfterFailure = true
        let board = NSPasteboard.general
        let person = savePasteboard()
        defer { restorePasteboard(person) }

        // Out of sorted order, and more types than an unordered copy would
        // put back in place by chance.
        let prefix = "com.ganymede-server.uitest.type-"
        let orders = [
            ["e", "b", "h", "a", "g", "c", "f", "d"],
            ["c", "g", "a", "f", "d", "h", "b", "e"],
        ]
        let items = orders.enumerated().map { index, letters -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for letter in letters {
                let type = NSPasteboard.PasteboardType(prefix + letter)
                item.setData(Data("\(index)-\(letter)".utf8), forType: type)
            }
            return item
        }
        board.clearContents()
        XCTAssertTrue(board.writeObjects(items), "The pasteboard takes the items")

        let saved = savePasteboard()
        board.clearContents()
        restorePasteboard(saved)

        let restored = board.pasteboardItems ?? []
        XCTAssertEqual(restored.count, orders.count, "Each item comes back")
        for (index, (item, letters)) in zip(restored, orders).enumerated() {
            let types = item.types.filter { $0.rawValue.hasPrefix(prefix) }
            XCTAssertEqual(types.map(\.rawValue), letters.map { prefix + $0 }, "Item \(index)'s order")
            XCTAssertEqual(
                types.compactMap { item.data(forType: $0) }, letters.map { Data("\(index)-\($0)".utf8) },
                "Item \(index)'s data")
        }
    }
}
#endif
