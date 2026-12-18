import XCTest

/// Zen mode's layout save and restore, and when the status bar draws (#1173).
final class ZenModeTests: XCTestCase {
    private func snapshot(
        sidebar: Bool = false, inspector: Bool = false, panel: Bool = false,
        toolbar: Bool = false, filled: WindowArea? = nil
    ) -> ZenSnapshot {
        ZenSnapshot(
            sidebar: sidebar, inspector: inspector, panel: panel, toolbar: toolbar, filled: filled)
    }

    func testEverythingHiddenInZenComesBack() {
        let before = snapshot(sidebar: true, inspector: true, panel: true, toolbar: true)
        XCTAssertEqual(ZenMode.restored(from: before, now: snapshot()), before)
    }

    func testWhatWasHiddenBeforeStaysHidden() {
        let before = snapshot(sidebar: true, toolbar: true)
        let restored = ZenMode.restored(from: before, now: snapshot())
        XCTAssertTrue(restored.sidebar)
        XCTAssertFalse(restored.inspector)
        XCTAssertFalse(restored.panel)
        XCTAssertTrue(restored.toolbar)
    }

    func testEachFlagIsNowOrBefore() {
        // Every way the four flags can be before and now (256).
        for bits in 0..<256 {
            func bit(_ n: Int) -> Bool { bits & (1 << n) != 0 }
            let before = snapshot(
                sidebar: bit(0), inspector: bit(1), panel: bit(2), toolbar: bit(3))
            let now = snapshot(sidebar: bit(4), inspector: bit(5), panel: bit(6), toolbar: bit(7))
            let restored = ZenMode.restored(from: before, now: now)
            XCTAssertEqual(restored.sidebar, bit(0) || bit(4))
            XCTAssertEqual(restored.inspector, bit(1) || bit(5))
            XCTAssertEqual(restored.panel, bit(2) || bit(6))
            XCTAssertEqual(restored.toolbar, bit(3) || bit(7))
        }
    }

    func testAPanelOpenedDuringZenStaysOpen() {
        let before = snapshot(sidebar: true, inspector: false, panel: false, toolbar: true)
        let during = snapshot(panel: true)
        let restored = ZenMode.restored(from: before, now: during)
        XCTAssertTrue(restored.panel, "opened during Zen mode, it stays")
        XCTAssertTrue(restored.sidebar)
        XCTAssertTrue(restored.toolbar)
        XCTAssertFalse(restored.inspector)
    }

    func testTheFillFromBeforeComesBack() {
        let before = snapshot(sidebar: true, panel: true, toolbar: true, filled: .notebook)
        let restored = ZenMode.restored(from: before, now: snapshot())
        XCTAssertEqual(restored.filled, .notebook)
        XCTAssertTrue(restored.panel, "the panel the fill folded away is still shown")
    }

    func testNoFillStaysNoFill() {
        XCTAssertNil(ZenMode.restored(from: snapshot(sidebar: true), now: snapshot()).filled)
    }

    func testAFillDuringZenWins() {
        let before = snapshot(sidebar: true, filled: .notebook)
        let during = snapshot(panel: true, filled: .panel)
        XCTAssertEqual(ZenMode.restored(from: before, now: during).filled, .panel)
        // With none before it, too.
        XCTAssertEqual(
            ZenMode.restored(from: snapshot(sidebar: true), now: during).filled, .panel)
    }

    func testSnapshotJSONRoundTrip() throws {
        let fills: [WindowArea?] = [nil, .notebook, .panel, .inspector]
        for filled in fills {
            let original = snapshot(
                sidebar: true, inspector: false, panel: true, toolbar: false, filled: filled)
            let json = original.encoded()
            XCTAssertFalse(json.isEmpty, "stored text is how a window knows it is in Zen mode")
            XCTAssertEqual(ZenSnapshot(stored: json), original)
        }
    }

    func testNothingStoredIsNotZen() {
        XCTAssertNil(ZenSnapshot(stored: ""))
        XCTAssertNil(ZenSnapshot(stored: "not json"))
    }

    func testStatusBarTruthTable() {
        for preference in [true, false] {
            for zen in [true, false] {
                for hideInZen in [true, false] {
                    let expected = preference && !(zen && hideInZen)
                    XCTAssertEqual(
                        ZenMode.showsStatusBar(
                            preference: preference, zen: zen, hideInZen: hideInZen),
                        expected,
                        "preference \(preference), zen \(zen), hide in zen \(hideInZen)")
                }
            }
        }
        // The cases a person sees.
        XCTAssertTrue(ZenMode.showsStatusBar(preference: true, zen: false, hideInZen: true))
        XCTAssertFalse(ZenMode.showsStatusBar(preference: true, zen: true, hideInZen: true))
        XCTAssertTrue(ZenMode.showsStatusBar(preference: true, zen: true, hideInZen: false))
        XCTAssertFalse(ZenMode.showsStatusBar(preference: false, zen: true, hideInZen: false))
    }

    func testMenuTitlesFollowTheState() {
        XCTAssertEqual(ZenMenu.zenTitle(inZen: false), "Enter Zen Mode")
        XCTAssertEqual(ZenMenu.zenTitle(inZen: true), "Exit Zen Mode")
        XCTAssertEqual(ZenMenu.toolbarTitle(shown: true), "Hide Toolbar")
        XCTAssertEqual(ZenMenu.toolbarTitle(shown: false), "Show Toolbar")
    }

    /// iOS View menu items (#1458): the iPad never disables them; the
    /// iPhone does only while no scene offers toggles.
    func testMenuItemsAreUnavailableOnlyOnAPhoneWithoutToggles() {
        XCTAssertFalse(ZenMenu.unavailable(isPad: true, hasToggles: false))
        XCTAssertFalse(ZenMenu.unavailable(isPad: true, hasToggles: true))
        XCTAssertFalse(ZenMenu.unavailable(isPad: false, hasToggles: true))
        XCTAssertTrue(ZenMenu.unavailable(isPad: false, hasToggles: false))
    }

    /// The helper above only matters if the menus use it: both iOS items
    /// are disabled through it, and it is fed the idiom and both sources of
    /// toggles (#1458).
    func testIOSMenuItemsAreDisabledThroughTheHelper() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/Ganymede/ZenCommands.swift"),
            encoding: .utf8
        )
        XCTAssertEqual(
            source.components(separatedBy: ".disabled(ZenMenu.unavailable(toggles))").count - 1, 2,
            "Enter Zen Mode and Show/Hide Toolbar both disable through ZenMenu.unavailable")
        XCTAssertTrue(source.contains("isPad: UIDevice.current.userInterfaceIdiom == .pad"))
        XCTAssertTrue(source.contains("hasToggles: toggles != nil || KeyScene.zenToggles != nil"))
    }

    // MARK: Plans

    func testEnteringStoresTheLayoutAndHidesEverything() throws {
        let current = snapshot(
            sidebar: true, inspector: true, panel: true, toolbar: true, filled: .panel)
        let plan = ZenMode.enter(current: current)
        XCTAssertEqual(ZenSnapshot(stored: plan.snapshot), current)
        XCTAssertEqual(plan.layout, snapshot())
        XCTAssertFalse(plan.snapshot.isEmpty, "a window is in Zen mode while this is stored")
    }

    func testExitingPutsTheLayoutBackAndClearsTheStore() {
        let before = snapshot(sidebar: true, panel: true, toolbar: true, filled: .notebook)
        let stored = before.encoded()
        let plan = ZenMode.exit(stored: stored, now: snapshot(), onLaunch: false)
        XCTAssertEqual(plan.snapshot, "")
        XCTAssertEqual(plan.layout, before, "including the fill")
    }

    func testExitingKeepsWhatWasShownInZenAndTheFillMadeThere() {
        let stored = snapshot(sidebar: true, toolbar: true, filled: .notebook).encoded()
        let during = snapshot(panel: true, filled: .panel)
        let plan = ZenMode.exit(stored: stored, now: during, onLaunch: false)
        XCTAssertTrue(plan.layout.panel)
        XCTAssertEqual(plan.layout.filled, .panel)
    }

    func testOpeningInZenPutsNoFillBack() {
        let stored = snapshot(sidebar: true, panel: true, toolbar: true, filled: .notebook).encoded()
        let plan = ZenMode.exit(stored: stored, now: snapshot(), onLaunch: true)
        XCTAssertNil(plan.layout.filled, "fills aren't kept across launches")
        XCTAssertTrue(plan.layout.panel)
        XCTAssertTrue(plan.layout.toolbar)
        XCTAssertTrue(plan.layout.sidebar)
    }

    func testAnUnreadableStoreExitsToEverythingShown() {
        let plan = ZenMode.exit(stored: "garbage", now: snapshot(), onLaunch: false)
        XCTAssertEqual(plan.layout, .allShown)
        XCTAssertEqual(plan.snapshot, "")
    }

    // MARK: iPad columns

    func testZenKeepsTheColumnHiddenWhateverTheWindowDoes() {
        for portrait in [true, false] {
            for hides in [true, false] {
                XCTAssertEqual(
                    ZenMode.iPadColumns(inZen: true, portrait: portrait, hidesSidebar: hides),
                    .hidden,
                    "portrait \(portrait), fill hides sidebar \(hides)")
            }
        }
    }

    func testWideningOutOfCompactDuringZenKeepsTheColumnHidden() {
        // Entered while compact, then the window grows: not portrait any
        // more, but still in Zen mode.
        XCTAssertEqual(
            ZenMode.iPadColumns(inZen: true, portrait: false, hidesSidebar: false), .hidden)
        // Without Zen mode, the same size change brings the column back.
        XCTAssertEqual(
            ZenMode.iPadColumns(inZen: false, portrait: false, hidesSidebar: false), .automatic)
    }

    func testOutsideZenSizeChangesFollowPortraitAndFill() {
        XCTAssertEqual(
            ZenMode.iPadColumns(inZen: false, portrait: true, hidesSidebar: false), .hidden)
        XCTAssertEqual(
            ZenMode.iPadColumns(inZen: false, portrait: false, hidesSidebar: true), .hidden)
        XCTAssertEqual(
            ZenMode.iPadColumns(inZen: false, portrait: false, hidesSidebar: false), .automatic)
    }

    func testAFillEndingInPortraitLeavesTheColumnAlone() {
        // ⌃⌘S shows the column right after restoring the layout; hiding it
        // again here would undo that.
        XCTAssertNil(
            ZenMode.iPadColumnsOnFillChange(inZen: false, portrait: true, hidesSidebar: false))
        XCTAssertEqual(
            ZenMode.iPadColumnsOnFillChange(inZen: false, portrait: false, hidesSidebar: false),
            .automatic)
    }

    func testAFillStartingHidesTheColumnAndZenKeepsItHidden() {
        for portrait in [true, false] {
            XCTAssertEqual(
                ZenMode.iPadColumnsOnFillChange(
                    inZen: false, portrait: portrait, hidesSidebar: true),
                .hidden)
            for hides in [true, false] {
                XCTAssertEqual(
                    ZenMode.iPadColumnsOnFillChange(
                        inZen: true, portrait: portrait, hidesSidebar: hides),
                    .hidden)
            }
        }
    }

    func testExitingUsesTheSystemsChoiceNotShown() {
        // In portrait or compact, `.automatic` hides the column itself and
        // shows it again once the window is wide; `.shown` would force it.
        XCTAssertEqual(ZenMode.iPadColumnsOnExit(sidebar: true), .automatic)
        XCTAssertEqual(ZenMode.iPadColumnsOnExit(sidebar: false), .hidden)
    }
}
