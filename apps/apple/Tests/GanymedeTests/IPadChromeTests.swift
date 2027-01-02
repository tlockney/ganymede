import CoreGraphics
import SwiftUI
import XCTest

/// Unit tests for the iPad visual redesign (#914): Split View `< 600pt`
/// rules, kernel chip compactness, touch tab folding, display titles, and
/// WCAG AA contrast over iPad sidebar tints.
final class IPadChromeTests: XCTestCase {
    private static let minimumAAContrast = 4.5

    // MARK: - Split View (< 600pt)

    func testNarrowSplitViewThresholdAt600Points() {
        XCTAssertFalse(IPadLayout.isNarrowSplitView(width: 0))
        XCTAssertFalse(IPadLayout.isNarrowSplitView(width: -10))
        XCTAssertTrue(IPadLayout.isNarrowSplitView(width: 430))
        XCTAssertTrue(IPadLayout.isNarrowSplitView(width: 599))
        XCTAssertFalse(IPadLayout.isNarrowSplitView(width: 600))
        XCTAssertFalse(IPadLayout.isNarrowSplitView(width: 1024))
    }

    func testToolbarModeAndControlPlacementFollowSplitViewWidth() {
        XCTAssertEqual(IPadLayout.toolbarMode(for: 520), .compact)
        XCTAssertTrue(IPadLayout.showsRunInKernelMenu(width: 520))
        XCTAssertFalse(IPadLayout.showsStandaloneRunPill(width: 520))
        XCTAssertFalse(IPadLayout.showsStandaloneShareButton(width: 520))

        XCTAssertEqual(IPadLayout.toolbarMode(for: 600), .full)
        XCTAssertFalse(IPadLayout.showsRunInKernelMenu(width: 600))
        XCTAssertTrue(IPadLayout.showsStandaloneRunPill(width: 600))
        XCTAssertTrue(IPadLayout.showsStandaloneShareButton(width: 600))
    }

    func testSidebarAutoHidesInPortraitOrNarrowSplitView() {
        // Portrait iPad -> hides
        XCTAssertTrue(IPadLayout.shouldAutoHideSidebar(width: 820, height: 1180))
        // Landscape Split View half width (540 x 820) -> hides
        XCTAssertTrue(IPadLayout.shouldAutoHideSidebar(width: 540, height: 820))
        // Landscape Split View wide-aspect narrow window (580 x 500) -> hides (< 600pt)
        XCTAssertTrue(IPadLayout.shouldAutoHideSidebar(width: 580, height: 500))
        // Full landscape iPad -> stays visible
        XCTAssertFalse(IPadLayout.shouldAutoHideSidebar(width: 1180, height: 820))
        XCTAssertFalse(IPadLayout.shouldAutoHideSidebar(width: 1366, height: 1024))
        // Initial unmeasured frame -> stays visible
        XCTAssertFalse(IPadLayout.shouldAutoHideSidebar(width: 0, height: 0))
    }

    // MARK: - Kernel Chip Compactness & Labels

    func testKernelChipFullVsDotOnlyAndVoiceOverLabels() {
        let idle = HeaderStatus(
            savedOn: "This iPad",
            runsOn: "Studio Mac",
            dirty: false,
            locked: false,
            kernel: "TypeScript (cdp-kernel)",
            language: "typescript",
            kernelMissing: false,
            status: "idle"
        )
        XCTAssertEqual(IPadLayout.kernelChipText(for: idle), "TypeScript · Studio Mac")
        XCTAssertEqual(
            IPadLayout.kernelChipDisplay(width: 900, header: idle),
            .full(text: "TypeScript · Studio Mac", saveNote: nil)
        )
        XCTAssertEqual(IPadLayout.kernelChipDisplay(width: 520, header: idle), .dotOnly)
        XCTAssertEqual(idle.dotLabel, "Kernel idle")
        XCTAssertTrue(idle.full.contains("Runs on Studio Mac"))

        let busyEdited = HeaderStatus(
            savedOn: "This iPad",
            runsOn: "This iPad",
            dirty: true,
            locked: false,
            kernel: "TypeScript (cdp-kernel)",
            language: "typescript",
            kernelMissing: false,
            status: "busy"
        )
        XCTAssertEqual(IPadLayout.kernelChipText(for: busyEdited), "TypeScript · This iPad · Running")
        XCTAssertEqual(
            IPadLayout.kernelChipDisplay(width: 700, header: busyEdited),
            .full(text: "TypeScript · This iPad · Running", saveNote: "Edited")
        )
        XCTAssertEqual(IPadLayout.kernelChipDisplay(width: 480, header: busyEdited), .dotOnly)
        XCTAssertEqual(busyEdited.dotLabel, "Kernel busy")

        let missing = HeaderStatus(
            savedOn: "This iPad",
            runsOn: "This iPad",
            dirty: false,
            locked: false,
            kernel: "julia",
            language: "julia",
            kernelMissing: true,
            status: "none"
        )
        XCTAssertEqual(IPadLayout.kernelChipText(for: missing), "julia not installed · Choose Kernel")
        XCTAssertEqual(missing.dotLabel, "Kernel not installed")
    }

    func testKernelChipDisplayReflectsDocumentSaveStates() {
        let saving = HeaderStatus(
            savedOn: "This iPad", runsOn: "This iPad", dirty: true, locked: false,
            kernel: "TypeScript", language: "typescript", kernelMissing: false,
            status: "idle", saving: true)
        XCTAssertEqual(
            IPadLayout.kernelChipDisplay(width: 900, header: saving),
            .full(text: "TypeScript · This iPad", saveNote: "Saving")
        )
        XCTAssertFalse(saving.needsAttention)
        XCTAssertFalse(saving.saveNeedsAttention)

        let offline = HeaderStatus(
            savedOn: "This iPad", runsOn: "Studio Mac", dirty: true, locked: false,
            kernel: "TypeScript", language: "typescript", kernelMissing: false,
            status: "idle", offlineEdits: true)
        XCTAssertEqual(
            IPadLayout.kernelChipDisplay(width: 900, header: offline),
            .full(text: "TypeScript · Studio Mac", saveNote: "Offline edits")
        )
        XCTAssertTrue(offline.needsAttention)
        XCTAssertTrue(offline.saveNeedsAttention)

        let unconfirmed = HeaderStatus(
            savedOn: "This iPad", runsOn: "Studio Mac", dirty: false, locked: false,
            kernel: "TypeScript", language: "typescript", kernelMissing: false,
            status: "idle", saveUnconfirmed: true)
        XCTAssertEqual(
            IPadLayout.kernelChipDisplay(width: 900, header: unconfirmed),
            .full(text: "TypeScript · Studio Mac", saveNote: "Save unconfirmed")
        )
        XCTAssertTrue(unconfirmed.needsAttention)
        XCTAssertTrue(unconfirmed.saveNeedsAttention)

        let retrying = HeaderStatus(
            savedOn: "This iPad", runsOn: "Studio Mac", dirty: false, locked: false,
            kernel: "TypeScript", language: "typescript", kernelMissing: false,
            status: "idle", saving: true, saveUnconfirmed: true)
        XCTAssertEqual(
            IPadLayout.kernelChipDisplay(width: 900, header: retrying),
            .full(text: "TypeScript · Studio Mac", saveNote: "Saving")
        )
        XCTAssertFalse(retrying.needsAttention)
        XCTAssertFalse(retrying.saveNeedsAttention)
    }

    // MARK: - Display Title

    func testDisplayTitlePrefersMetadataThenStripsDatePrefix() {
        XCTAssertEqual(
            IPadLayout.displayTitle(
                path: "journals/2026-11-09-fremont-bridge.ipynb",
                metadataTitle: "Fremont Bridge",
                isMachine: false,
                machineName: nil,
                folderName: "Ganymede"
            ),
            "Fremont Bridge"
        )
        XCTAssertEqual(
            IPadLayout.displayTitle(
                path: "journals/2026-11-09-fremont-bridge.ipynb",
                metadataTitle: nil,
                isMachine: false,
                machineName: nil,
                folderName: "Ganymede"
            ),
            "fremont-bridge"
        )
        XCTAssertEqual(
            IPadLayout.displayTitle(
                path: nil,
                metadataTitle: nil,
                isMachine: true,
                machineName: "Studio Mac",
                folderName: "Ganymede"
            ),
            "Studio Mac"
        )
        XCTAssertEqual(
            IPadLayout.displayTitle(
                path: nil,
                metadataTitle: nil,
                isMachine: false,
                machineName: nil,
                folderName: "Notebooks"
            ),
            "Notebooks"
        )
    }

    // MARK: - Touch Tab Strip Building & Folding

    func testTabStripVisibility() {
        XCTAssertFalse(IPadTabStripModel.shouldShow(hasNotebook: false, place: .thisDevice))
        XCTAssertTrue(IPadTabStripModel.shouldShow(hasNotebook: true, place: .thisDevice))
        XCTAssertTrue(IPadTabStripModel.shouldShow(hasNotebook: false, place: .machine("studio")))
        XCTAssertTrue(IPadTabStripModel.shouldShow(hasNotebook: true, place: .machine("studio")))
    }

    func testTabStripBuildsActiveNotebookRecentsAndMachinesAndFoldsUnder600() {
        var state = PageState()
        state.path = "2026-11-09-fremont-bridge.ipynb"
        state.title = "Fremont Bridge"
        state.kernelLanguage = "typescript"
        state.status = "idle"
        state.recents = [
            "2026-11-09-fremont-bridge.ipynb",
            "2026-11-09-oklahoma-quakes.ipynb",
            "04-duckdb.ipynb",
        ]
        state.running = [
            PageState.Session(
                id: "s1",
                path: "2026-11-09-oklahoma-quakes.ipynb",
                kernel: "TypeScript (cdp-kernel)",
                state: "idle",
                kernelID: "k1",
                memory: nil
            ),
        ]

        let places: [PlaceEntry] = [
            PlaceEntry(place: .thisDevice, title: "This iPad"),
            PlaceEntry(place: .machine("studio"), title: "Studio Mac"),
        ]

        let tabs = IPadTabStripModel.buildTabs(
            state: state,
            place: .thisDevice,
            machineName: nil,
            places: places
        )

        XCTAssertEqual(tabs.count, 4)
        XCTAssertEqual(tabs[0].title, "Fremont Bridge")
        XCTAssertTrue(tabs[0].isSelected)
        XCTAssertEqual(tabs[0].topEdgeTone, .orange)
        XCTAssertEqual(tabs[0].badge?.code, "TS")
        XCTAssertEqual(tabs[0].kernelLabel, "Kernel idle")
        XCTAssertEqual(tabs[0].action, .notebook(path: "2026-11-09-fremont-bridge.ipynb"))

        XCTAssertEqual(tabs[1].title, "oklahoma-quakes")
        XCTAssertFalse(tabs[1].isSelected)
        XCTAssertTrue(tabs[1].isRunning)
        XCTAssertEqual(tabs[1].badge?.code, "TS")
        XCTAssertEqual(tabs[1].kernelLabel, "Kernel running")

        XCTAssertEqual(tabs[2].title, "04-duckdb")
        XCTAssertFalse(tabs[2].isRunning)

        XCTAssertEqual(tabs[3].kind, .machine)
        XCTAssertEqual(tabs[3].title, "Studio Mac")
        XCTAssertEqual(tabs[3].topEdgeTone, .blue)
        XCTAssertEqual(tabs[3].action, .place(.machine("studio")))

        // Full width (>= 600pt): all tabs visible, none folded.
        let wide = IPadTabStripModel.layout(tabs: tabs, availableWidth: 820)
        XCTAssertEqual(wide.visibleTabs.count, 4)
        XCTAssertTrue(wide.foldedTabs.isEmpty)
        XCTAssertFalse(wide.isFolded)
        XCTAssertNil(wide.foldedMenuTitle)

        // Narrow Split View (< 600pt): active tab + "+3 tabs" menu.
        let narrow = IPadTabStripModel.layout(tabs: tabs, availableWidth: 520)
        XCTAssertEqual(narrow.visibleTabs.map(\.title), ["Fremont Bridge"])
        XCTAssertEqual(narrow.foldedCount, 3)
        XCTAssertTrue(narrow.isFolded)
        XCTAssertEqual(narrow.foldedMenuTitle, "+3 tabs")
        XCTAssertEqual(narrow.foldedTabs.map(\.title), ["oklahoma-quakes", "04-duckdb", "Studio Mac"])
    }

    func testTabStripSingularFoldedLabelAndActiveMachineTab() {
        let places: [PlaceEntry] = [
            PlaceEntry(place: .thisDevice, title: "This iPad"),
            PlaceEntry(place: .machine("m4mini"), title: "m4mini"),
        ]
        let tabs = IPadTabStripModel.buildTabs(
            state: PageState(),
            place: .machine("m4mini"),
            machineName: "m4mini",
            places: places
        )
        XCTAssertEqual(tabs.count, 2)
        XCTAssertEqual(tabs[0].kind, .machine)
        XCTAssertTrue(tabs[0].isSelected)
        XCTAssertEqual(tabs[0].topEdgeTone, .blue)
        XCTAssertEqual(tabs[1].title, "This iPad")
        XCTAssertEqual(tabs[1].machineSymbol, "ipad")

        let narrow = IPadTabStripModel.layout(tabs: tabs, availableWidth: 500)
        XCTAssertEqual(narrow.foldedMenuTitle, "+1 tab")
    }

    func testLanguageInferenceFromSessionKernelNames() {
        XCTAssertEqual(IPadTabStripModel.inferLanguage(fromKernelDisplayName: "TypeScript (cdp-kernel)"), "typescript")
        XCTAssertEqual(IPadTabStripModel.inferLanguage(fromKernelDisplayName: "Python 3 (ipykernel)"), "python")
        XCTAssertEqual(IPadTabStripModel.inferLanguage(fromKernelDisplayName: "DuckDB SQL"), "sql")
        XCTAssertNil(IPadTabStripModel.inferLanguage(fromKernelDisplayName: nil))
        XCTAssertNil(IPadTabStripModel.inferLanguage(fromKernelDisplayName: ""))
    }

    // MARK: - Sidebar Caption & Current Outline Contrast (>= 4.5:1)

    func testSidebarCaptionAndCurrentOutlineClearWCAGAAInLightAndDark() {
        let lightSurface = SidebarPalette.lightTint.composited(
            over: SidebarRGB(red: 0.984314, green: 0.976471, blue: 0.960784)
        )
        let darkSurface = SidebarPalette.darkTint.composited(
            over: SidebarRGB(red: 0.094118, green: 0.109804, blue: 0.184314)
        )

        XCTAssertGreaterThanOrEqual(
            SidebarPalette.lightCaption.contrastRatio(against: lightSurface),
            Self.minimumAAContrast
        )
        XCTAssertGreaterThanOrEqual(
            SidebarPalette.darkCaption.contrastRatio(against: darkSurface),
            Self.minimumAAContrast
        )
        XCTAssertGreaterThanOrEqual(
            IPadPalette.currentOutlineLight.contrastRatio(against: lightSurface),
            Self.minimumAAContrast
        )
        XCTAssertGreaterThanOrEqual(
            IPadPalette.currentOutlineDark.contrastRatio(against: darkSurface),
            Self.minimumAAContrast
        )
    }

    func testEveryCatalogThemeClearsIPadSidebarContrastInLightAndDark() throws {
        for theme in try ThemeTestSupport.loadCatalog() {
            let lightSurface = SidebarPalette.tint(isDark: false, theme: theme).composited(
                over: theme.rgb(.windowBackground, isDark: false)
            )
            let darkSurface = SidebarPalette.tint(isDark: true, theme: theme).composited(
                over: theme.rgb(.windowBackground, isDark: true)
            )

            XCTAssertGreaterThanOrEqual(
                SidebarPalette.caption(isDark: false, theme: theme).contrastRatio(against: lightSurface),
                Self.minimumAAContrast,
                "\(theme.id) light sidebar caption"
            )
            XCTAssertGreaterThanOrEqual(
                SidebarPalette.caption(isDark: true, theme: theme).contrastRatio(against: darkSurface),
                Self.minimumAAContrast,
                "\(theme.id) dark sidebar caption"
            )
            XCTAssertGreaterThanOrEqual(
                IPadPalette.currentOutlineRGB(for: .light, theme: theme).contrastRatio(against: lightSurface),
                Self.minimumAAContrast,
                "\(theme.id) light current outline"
            )
            XCTAssertGreaterThanOrEqual(
                IPadPalette.currentOutlineRGB(for: .dark, theme: theme).contrastRatio(against: darkSurface),
                Self.minimumAAContrast,
                "\(theme.id) dark current outline"
            )
        }
    }

    // MARK: - iPad Inspector Presentation Mode (#276)

    func testInspectorModeChoosesColumnInWideLandscapeAndSheetInPortraitOrNarrow() {
        XCTAssertEqual(
            IPadInspectorLayout.minimumColumnWidth,
            CGFloat(InspectorController.notebookRoom + InspectorController.minWidth)
        )
        XCTAssertEqual(IPadInspectorLayout.minimumColumnWidth, 580)

        // Landscape wide iPads -> trailing column.
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1180, height: 820),
                availableWidth: 860,
                horizontalWidthClass: .regular
            ),
            .column
        )
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1366, height: 1024),
                availableWidth: 1046,
                horizontalWidthClass: .regular
            ),
            .column
        )

        // Portrait iPads -> sheet.
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 820, height: 1180),
                availableWidth: 820,
                horizontalWidthClass: .regular
            ),
            .sheet
        )
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1024, height: 1366),
                availableWidth: 1024,
                horizontalWidthClass: .regular
            ),
            .sheet
        )

        // Square window -> sheet (not landscape).
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 800, height: 800),
                availableWidth: 800,
                horizontalWidthClass: .regular
            ),
            .sheet
        )

        // Compact Split View / Slide Over -> sheet even when width > height.
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 700, height: 500),
                availableWidth: 700,
                horizontalWidthClass: .compact
            ),
            .sheet
        )

        // Unknown / nil horizontal width class -> sheet.
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1180, height: 820),
                availableWidth: 860,
                horizontalWidthClass: nil
            ),
            .sheet
        )

        // Exact boundary around minimumColumnWidth (580 = 360 notebookRoom + 220 minWidth).
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 900, height: 700),
                availableWidth: 579,
                horizontalWidthClass: .regular
            ),
            .sheet
        )
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 900, height: 700),
                availableWidth: 580,
                horizontalWidthClass: .regular
            ),
            .column
        )
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 900, height: 700),
                availableWidth: 581,
                horizontalWidthClass: .regular
            ),
            .column
        )

        // Unmeasured and half-measured geometry stays off column and fails hasMeasuredSize.
        XCTAssertFalse(IPadInspectorLayout.hasMeasuredSize(windowSize: .zero, detailWidth: 800))
        XCTAssertFalse(IPadInspectorLayout.hasMeasuredSize(windowSize: CGSize(width: 1180, height: 0), detailWidth: 860))
        XCTAssertFalse(IPadInspectorLayout.hasMeasuredSize(windowSize: CGSize(width: 0, height: 820), detailWidth: 860))
        XCTAssertFalse(IPadInspectorLayout.hasMeasuredSize(windowSize: CGSize(width: 1180, height: -1), detailWidth: 860))
        XCTAssertFalse(IPadInspectorLayout.hasMeasuredSize(windowSize: CGSize(width: 1180, height: 820), detailWidth: 0))
        XCTAssertTrue(IPadInspectorLayout.hasMeasuredSize(windowSize: CGSize(width: 1180, height: 820), detailWidth: 860))
        XCTAssertEqual(
            IPadInspectorLayout.mode(size: .zero, availableWidth: 0, horizontalWidthClass: .regular),
            .sheet
        )
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1180, height: 0),
                availableWidth: 860,
                horizontalWidthClass: .regular
            ),
            .sheet
        )

        #if os(iOS)
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1180, height: 820),
                availableWidth: 860,
                horizontalSizeClass: .regular
            ),
            .column
        )
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1180, height: 820),
                availableWidth: 860,
                horizontalSizeClass: .compact
            ),
            .sheet
        )
        XCTAssertEqual(
            IPadInspectorLayout.mode(
                size: CGSize(width: 1180, height: 820),
                availableWidth: 860,
                horizontalSizeClass: nil
            ),
            .sheet
        )
        #endif
    }

    func testInspectorNotebookWidthSubtractsClampedColumnOnlyWhenSideBySide() {
        XCTAssertEqual(
            IPadInspectorLayout.notebookWidth(detailWidth: 900, inspectorWidth: 280, columnShown: false, fills: false),
            900
        )
        XCTAssertEqual(
            IPadInspectorLayout.notebookWidth(detailWidth: 900, inspectorWidth: 280, columnShown: true, fills: false),
            620
        )
        // Inspector width clamped to available - notebookRoom (620 - 360 = 260) leaves 360pt.
        XCTAssertEqual(
            IPadInspectorLayout.notebookWidth(detailWidth: 620, inspectorWidth: 400, columnShown: true, fills: false),
            360
        )
        // When inspector fills the screen, notebook width stays at full detailWidth behind it.
        XCTAssertEqual(
            IPadInspectorLayout.notebookWidth(detailWidth: 900, inspectorWidth: 280, columnShown: true, fills: true),
            900
        )
    }

    func testInspectorSheetDismissOnlyHidesUserDismissedActiveSheet() {
        XCTAssertTrue(IPadInspectorLayout.shouldHideOnSheetDismiss(mode: .sheet, available: true, filled: nil))
        XCTAssertFalse(
            IPadInspectorLayout.shouldHideOnSheetDismiss(mode: .column, available: true, filled: nil),
            "Rotating from portrait to landscape must keep the inspector open"
        )
        XCTAssertFalse(
            IPadInspectorLayout.shouldHideOnSheetDismiss(mode: .sheet, available: false, filled: nil),
            "Closing a notebook must preserve the user's inspector visibility choice"
        )
        XCTAssertFalse(
            IPadInspectorLayout.shouldHideOnSheetDismiss(mode: .sheet, available: true, filled: .notebook)
        )
        XCTAssertFalse(
            IPadInspectorLayout.shouldHideOnSheetDismiss(mode: .sheet, available: true, filled: .panel)
        )
    }

    // MARK: - iPad Workspace Fill-Screen & Inspector Transitions (#276)

    func testInspectorNeverDoublePresentsColumnAndSheetAcrossAllStates() {
        let areas: [WindowArea?] = [nil, .notebook, .panel, .inspector]
        let modes: [IPadInspectorMode] = [.column, .sheet]

        for area in areas {
            var layout = IPadWorkspaceLayout()
            switch area {
            case .notebook: layout.toggleMainFill()
            case .panel: layout.setPanelFills(true)
            case .inspector: layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
            case nil: break
            }
            for visible in [false, true] {
                for mode in modes {
                    for measured in [false, true] {
                        let column = layout.showsInspectorColumn(inspectorVisible: visible, mode: mode, measured: measured)
                        let sheet = layout.showsInspectorSheet(inspectorVisible: visible, mode: mode, measured: measured)
                        XCTAssertFalse(column && sheet, "Column and sheet must never present simultaneously")
                        if !measured || !visible {
                            XCTAssertFalse(column)
                            XCTAssertFalse(sheet)
                        }
                    }
                }
            }
        }
    }

    func testInspectorFillScreenHidesNotebookPanelAndSidebarAndRestoresCleanly() {
        var layout = IPadWorkspaceLayout()
        XCTAssertNil(layout.filled)
        XCTAssertFalse(layout.hidesSidebar)
        XCTAssertTrue(layout.showsPanel(panelShown: true))
        XCTAssertFalse(layout.hidesNotebook(panelShown: true, inspectorVisible: true, inspectorMode: .column))
        XCTAssertTrue(layout.showsInspectorColumn(inspectorVisible: true, mode: .column))

        // Fill screen with inspector in column mode.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        XCTAssertEqual(layout.filled, .inspector)
        XCTAssertTrue(layout.inspectorFills)
        XCTAssertTrue(layout.hidesSidebar)
        XCTAssertFalse(layout.showsPanel(panelShown: true))
        XCTAssertTrue(layout.hidesNotebook(panelShown: true, inspectorVisible: true, inspectorMode: .column))
        XCTAssertTrue(layout.showsInspectorColumn(inspectorVisible: true, mode: .column))
        XCTAssertFalse(layout.showsInspectorSheet(inspectorVisible: true, mode: .column))

        // Restoring brings notebook, panel, and sidebar back.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        XCTAssertNil(layout.filled)
        XCTAssertFalse(layout.inspectorFills)
        XCTAssertFalse(layout.hidesSidebar)
        XCTAssertTrue(layout.showsPanel(panelShown: true))
        XCTAssertFalse(layout.hidesNotebook(panelShown: true, inspectorVisible: true, inspectorMode: .column))
        XCTAssertTrue(layout.showsInspectorColumn(inspectorVisible: true, mode: .column))

        // Cannot enter column fill in sheet mode or while invisible.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .sheet)
        XCTAssertNil(layout.filled)
        layout.toggleInspectorFill(inspectorVisible: false, mode: .column)
        XCTAssertNil(layout.filled)
    }

    func testInspectorFillClearsOnModeSwitchCloseNotebookCloseAndContentOpen() {
        // Switching from column to sheet clears inspector fill and shows sheet.
        var layout = IPadWorkspaceLayout()
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        XCTAssertEqual(layout.filled, .inspector)
        layout.noteInspectorModeChange(to: .sheet)
        XCTAssertNil(layout.filled)
        XCTAssertFalse(layout.hidesSidebar)
        XCTAssertFalse(layout.hidesNotebook(panelShown: false, inspectorVisible: true, inspectorMode: .sheet))
        XCTAssertFalse(layout.showsInspectorColumn(inspectorVisible: true, mode: .sheet))
        XCTAssertTrue(layout.showsInspectorSheet(inspectorVisible: true, mode: .sheet))

        // Closing the inspector clears inspector fill.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        layout.noteInspectorToggle(nowShown: false)
        XCTAssertNil(layout.filled)

        // Closing the notebook (inspector becomes unavailable / invisible) clears inspector fill.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        layout.noteInspectorVisibilityChange(visible: false)
        XCTAssertNil(layout.filled)

        // Opening a notebook or file from sidebar restores from inspector fill.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        layout.noteContentOpened()
        XCTAssertNil(layout.filled)

        // Showing the bottom panel restores from inspector fill.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        layout.notePanelVisibilityChange(shown: true)
        XCTAssertNil(layout.filled)
        XCTAssertTrue(layout.showsPanel(panelShown: true))
    }

    func testNotebookAndPanelFillCoordinateCleanlyWithInspector() {
        var layout = IPadWorkspaceLayout()

        // Notebook fill hides sidebar, panel, and inspector in both modes.
        layout.toggleMainFill()
        XCTAssertTrue(layout.mainFills)
        XCTAssertTrue(layout.hidesSidebar)
        XCTAssertFalse(layout.showsPanel(panelShown: true))
        XCTAssertFalse(layout.showsInspectorColumn(inspectorVisible: true, mode: .column))
        XCTAssertFalse(layout.showsInspectorSheet(inspectorVisible: true, mode: .sheet))
        XCTAssertFalse(layout.isInspectorOnScreen(inspectorVisible: true, mode: .column))

        // Showing the inspector clears notebook fill so the inspector appears.
        layout.noteInspectorToggle(nowShown: true)
        XCTAssertNil(layout.filled)
        XCTAssertTrue(layout.isInspectorOnScreen(inspectorVisible: true, mode: .column))

        // Panel fill hides notebook and inspector column; restoring brings both back.
        layout.setPanelFills(true)
        XCTAssertTrue(layout.panelFills)
        XCTAssertFalse(layout.hidesSidebar)
        XCTAssertTrue(layout.showsPanel(panelShown: true))
        XCTAssertTrue(layout.hidesNotebook(panelShown: true, inspectorVisible: true, inspectorMode: .column))
        XCTAssertFalse(layout.showsInspectorColumn(inspectorVisible: true, mode: .column))

        layout.setPanelFills(false)
        XCTAssertNil(layout.filled)
        XCTAssertFalse(layout.hidesNotebook(panelShown: true, inspectorVisible: true, inspectorMode: .column))
        XCTAssertTrue(layout.showsInspectorColumn(inspectorVisible: true, mode: .column))

        // Showing inspector while panel fills restores layout.
        layout.setPanelFills(true)
        layout.noteInspectorToggle(nowShown: true)
        XCTAssertNil(layout.filled)
    }

    func testWorkspaceLayoutToggleMainFillRestorePanelVisibilityAndContentOpen() {
        var layout = IPadWorkspaceLayout()

        // toggleMainFill() toggles both into and out of `.notebook`.
        layout.toggleMainFill()
        XCTAssertEqual(layout.filled, .notebook)
        layout.toggleMainFill()
        XCTAssertNil(layout.filled)

        // restore() clears every fill state.
        layout.toggleMainFill()
        layout.restore()
        XCTAssertNil(layout.filled)

        layout.setPanelFills(true)
        layout.restore()
        XCTAssertNil(layout.filled)

        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        layout.restore()
        XCTAssertNil(layout.filled)

        // Showing the panel restores from `.notebook` fill and preserves `.panel` fill.
        layout.toggleMainFill()
        layout.notePanelVisibilityChange(shown: true)
        XCTAssertNil(layout.filled)
        XCTAssertTrue(layout.showsPanel(panelShown: true))

        layout.setPanelFills(true)
        layout.notePanelVisibilityChange(shown: true)
        XCTAssertEqual(layout.filled, .panel)

        // Hiding the panel clears `.panel` fill without disturbing `.notebook` fill.
        layout.notePanelVisibilityChange(shown: false)
        XCTAssertNil(layout.filled)

        layout.toggleMainFill()
        layout.notePanelVisibilityChange(shown: false)
        XCTAssertEqual(layout.filled, .notebook)

        // Opening content clears `.panel` fill while keeping `.notebook` fill intact.
        layout.setPanelFills(true)
        layout.noteContentOpened()
        XCTAssertNil(layout.filled)

        layout.toggleMainFill()
        layout.noteContentOpened()
        XCTAssertEqual(layout.filled, .notebook)
    }

    func testInspectorFillingColumnPredicatePreventsTransientBlankFrame() {
        var layout = IPadWorkspaceLayout()

        // Panel-fill predicate only hides notebook when panel is both filled and shown.
        XCTAssertFalse(layout.hidesNotebookForPanel(panelShown: true))
        layout.setPanelFills(true)
        XCTAssertTrue(layout.hidesNotebookForPanel(panelShown: true))
        XCTAssertFalse(layout.hidesNotebookForPanel(panelShown: false))
        layout.restore()

        // Inspector-fill predicate gates both hiding the workspace stack and
        // rendering the full-screen column on one condition.
        layout.toggleInspectorFill(inspectorVisible: true, mode: .column)
        XCTAssertTrue(layout.isInspectorFillingColumn(inspectorVisible: true, mode: .column, measured: true))
        XCTAssertTrue(layout.hidesNotebook(panelShown: false, inspectorVisible: true, inspectorMode: .column, measured: true))

        // On the transient frame where mode switches to `.sheet` or visibility
        // drops before `.onChange` clears `filled`, the notebook is never blanked.
        XCTAssertFalse(layout.isInspectorFillingColumn(inspectorVisible: true, mode: .sheet, measured: true))
        XCTAssertFalse(layout.hidesNotebook(panelShown: false, inspectorVisible: true, inspectorMode: .sheet, measured: true))
        XCTAssertFalse(layout.isInspectorFillingColumn(inspectorVisible: false, mode: .column, measured: true))
        XCTAssertFalse(layout.hidesNotebook(panelShown: false, inspectorVisible: false, inspectorMode: .column, measured: true))
        XCTAssertFalse(layout.isInspectorFillingColumn(inspectorVisible: true, mode: .column, measured: false))
        XCTAssertFalse(layout.hidesNotebook(panelShown: false, inspectorVisible: true, inspectorMode: .column, measured: false))
    }

    // MARK: - Reference tab toolbar guards (#1337)

    /// A notebook tab on a wide iPad with every notebook-only item due.
    private func toolbarItems(
        showsNotebookControls: Bool = true,
        isCompact: Bool = false,
        isEditorActive: Bool = false,
        trusted: Bool = false,
        accessWanted: [String]? = ["files"],
        showsJournalPicker: Bool = true,
        hasNotebook: Bool = true
    ) -> IPadToolbarNotebookItems {
        IPadToolbarNotebookItems(
            showsNotebookControls: showsNotebookControls,
            isCompact: isCompact,
            isEditorActive: isEditorActive,
            trusted: trusted,
            accessWanted: accessWanted,
            showsJournalPicker: showsJournalPicker,
            hasNotebook: hasNotebook
        )
    }

    func testNotebookTabShowsEveryNotebookToolbarItem() {
        let items = toolbarItems()
        XCTAssertTrue(items.trust, "an untrusted notebook shows Trust")
        XCTAssertTrue(items.access, "a notebook wanting access shows Notebook Access")
        XCTAssertTrue(items.journalPicker, "a journal shows the journal picker")
        XCTAssertTrue(items.keyboardShortcuts, "a notebook shows Keyboard Shortcuts")
        XCTAssertTrue(items.inspector, "a notebook shows the inspector toggle")
    }

    func testReferenceTabShowsNoNotebookToolbarItem() {
        let items = toolbarItems(showsNotebookControls: false)
        XCTAssertFalse(items.trust, "the Trust guard must hide Trust on the reference tab")
        XCTAssertFalse(items.access, "the Notebook Access guard must hide it on the reference tab")
        XCTAssertFalse(items.journalPicker, "the journal picker guard must hide it on the reference tab")
        XCTAssertFalse(items.keyboardShortcuts, "the Keyboard Shortcuts guard must hide it on the reference tab")
        XCTAssertFalse(items.inspector, "the inspector guard must hide it on the reference tab")
    }

    func testCompactWidthDropsTrustAndAccessOnly() {
        let items = toolbarItems(isCompact: true)
        XCTAssertFalse(items.trust, "Trust moves into the More menu when compact")
        XCTAssertFalse(items.access, "Notebook Access moves into the More menu when compact")
        XCTAssertTrue(items.journalPicker)
        XCTAssertTrue(items.keyboardShortcuts)
    }

    func testTrustedNotebookWithoutAccessWantedHidesTrustAndAccess() {
        for wanted: [String]? in [nil, []] {
            let items = toolbarItems(trusted: true, accessWanted: wanted)
            XCTAssertFalse(items.trust, "a trusted notebook has no Trust button")
            XCTAssertFalse(items.access, "no access wanted (\(String(describing: wanted))) has no Notebook Access button")
        }
    }

    func testEditorHidesKeyboardShortcutsItem() {
        XCTAssertFalse(toolbarItems(isEditorActive: true).keyboardShortcuts)
    }

    func testNoNotebookHidesKeyboardShortcutsItem() {
        XCTAssertFalse(toolbarItems(hasNotebook: false).keyboardShortcuts)
    }

    /// The toggle is there while the notebook opens: adding it then would
    /// move Run out from under a tap (#1594).
    func testInspectorToggleShowsBeforeANotebookIsOpen() {
        XCTAssertTrue(toolbarItems(hasNotebook: false).inspector)
    }

    func testNoJournalHidesJournalPicker() {
        XCTAssertFalse(toolbarItems(showsJournalPicker: false).journalPicker)
    }

    /// The toolbar itself reads each guard from `notebookItems`, built from
    /// the reference tab's `showsNotebookControls`, so the helper's tests
    /// cover what the iPad shows (#1337).
    func testIPadToolbarGatesNotebookItemsOnTheHelper() throws {
        let toolbarURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GanymedeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .appendingPathComponent("Sources/Ganymede/Touch/IPadToolbar.swift")
        let toolbar = try String(contentsOf: toolbarURL, encoding: .utf8)
        for (guardText, item) in [
            ("showsNotebookControls: showsNotebookControls,", "the reference tab's flag feeding notebookItems"),
            ("if notebookItems.trust {", "Trust"),
            ("if notebookItems.access, let wanted", "Notebook Access"),
            ("if page.state.showsJournalPicker, notebookItems.journalPicker {", "the journal picker"),
            ("if notebookItems.keyboardShortcuts {", "Keyboard Shortcuts"),
            ("if notebookItems.inspector {", "the inspector toggle"),
        ] {
            XCTAssertTrue(
                toolbar.contains(guardText),
                "IPadToolbar.swift must gate \(item) with `\(guardText)` so the reference tab hides it (#1337)"
            )
        }
        XCTAssertTrue(
            toolbar.contains(
                ".accessibilityIdentifier(\"inspector-toggle\")\n        .disabled(!page.state.hasNotebook)"),
            "The inspector toggle must be disabled until a notebook is open (#1594)"
        )
    }

    /// Every Run control is off until the notebook has opened (#1637): the
    /// page drops its commands before that. `PageStateTests` covers the
    /// properties; this, that each control reads the right one.
    func testRunControlsWaitForTheNotebookToOpen() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GanymedeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)
        /// The file's lines without their indent, so a modifier and the one
        /// after it can be matched together.
        func read(_ path: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n")
        }
        let params = "page.state.runParams != true || page.state.readOnly == true)"
        let runHelp = ".help(PageTooltip.run.help(keys: PageKeyStore.shared.keys))"
        for (path, text, control) in [
            ("Touch/IPadToolbar.swift",
             ".accessibilityIdentifier(\"run-button\")\n.disabled(!page.state.editsCells)", "the iPad's Run"),
            ("Touch/IPadToolbar.swift",
             ".accessibilityIdentifier(\"run-menu\")\n.disabled(!page.state.notebookTakesCommands)",
             "the iPad's run menu"),
            ("RunMenu.swift",
             "\(runHelp)\n.disabled(!page.state.editsCells)",
             "the Mac's Run"),
            ("RunMenu.swift",
             ".help(\"Run All, Run with Parameters, Clear All Outputs, Restart…\")\n"
                 + ".disabled(!page.state.notebookTakesCommands)", "the Mac's run menu"),
            ("RunMenu.swift",
             "\(runHelp)\n.disabled(!page.state.notebookTakesCommands)", "the split Run button"),
            ("RunMenu.swift", ".disabled(!page.state.notebookTakesCommands || \(params)", "Run with Parameters"),
            ("IPadChrome.swift",
             "$0.notebookTakesCommands && $0.runParams == true && $0.readOnly != true",
             "the iPad menu bar's Run with Parameters"),
            ("Touch/PhoneBottomBar.swift", ".disabled(!barState.canOpenRunMenu)", "the iPhone's Run"),
            ("Touch/PhoneBottomBar.swift", ".opacity(barState.canOpenRunMenu ? 1 : 0.45)", "the iPhone's Run's look"),
            ("Touch/PhoneOutlineSheet.swift", ".disabled(!sheetState.canRunMenu)", "the outline's run menu"),
            ("Touch/PhoneOutlineSheet.swift", ".opacity(sheetState.canRunMenu ? 1 : 0.45)",
             "the outline's run menu's look"),
        ] {
            XCTAssertTrue(try read(path).contains(text), "\(path): \(control) needs `\(text)` (#1637)")
        }
    }

    // MARK: - No pull to refresh on the Reference pane (#1337)

    /// The iPad sidebar's Reference pane is the Mac's `ReferenceNavigator`,
    /// whose index isn't files, so pull to refresh (which relists files)
    /// belongs to `filesList` alone (#1187, #1337).
    func testReferencePaneHasNoPullToRefresh() throws {
        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GanymedeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)

        func read(_ relativePath: String) throws -> String {
            try String(
                contentsOf: sourcesDir.appendingPathComponent(relativePath),
                encoding: .utf8
            )
        }

        /// The text from `declaration` up to the next `private var `.
        func body(of declaration: String, in source: String) throws -> String {
            let start = try XCTUnwrap(
                source.range(of: declaration),
                "IPadChrome.swift must still declare \(declaration)"
            )
            let rest = source[start.upperBound...]
            let end = rest.range(of: "private var ")?.lowerBound ?? rest.endIndex
            return String(rest[..<end])
        }

        let chrome = try read("IPadChrome.swift")
        let referencePane = try body(of: "private var referencePane: some View {", in: chrome)
        XCTAssertFalse(
            referencePane.contains(".refreshable"),
            "The Reference pane's index isn't files, so it has no pull to refresh (#1187, #1337)"
        )

        let filesList = try body(of: "private var filesList: some View {", in: chrome)
        XCTAssertTrue(
            filesList.contains(".refreshable"),
            "Pull to refresh relists files, so the files list keeps it (#1337)"
        )
        XCTAssertEqual(
            chrome.components(separatedBy: ".refreshable").count - 1,
            1,
            "Only the files list has pull to refresh: the Reference pane's index isn't files (#1187, #1337)"
        )

        // `.refreshable` reaches every List below it, so one added on a view
        // that hosts the sidebar would reach the Reference pane too: the
        // files list is the only place in the app sources that has it.
        var refreshables = 0
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sourcesDir, includingPropertiesForKeys: nil))
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            refreshables += source.components(separatedBy: ".refreshable").count - 1
        }
        XCTAssertEqual(
            refreshables,
            1,
            "Only the iPad files list has pull to refresh; one higher up would reach the Reference pane (#1187, #1337)"
        )

        let navigator = try read("ReferenceNavigator.swift")
        XCTAssertFalse(
            navigator.contains(".refreshable"),
            "The Reference pane's index isn't files, so ReferenceNavigator has no pull to refresh (#1187, #1337)"
        )
    }
}
