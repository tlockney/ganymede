import Foundation
import SwiftUI

/// The iPhone's screens over its folder list (#209, #1185).
enum PhoneScreen: Hashable {
    case notebook
    /// The API Reference's index, a screen of its own.
    case referenceIndex
    /// A reference page (nil: the reference's start), scrolled to `anchor`.
    case reference(page: String?, anchor: String?)
}

/// The iPhone's path with Help's or Settings' reference added (#1185): the
/// page at the reference's start, unless the top is a reference already.
func phonePathAfterOpeningReference(_ path: [PhoneScreen]) -> [PhoneScreen] {
    if case .reference = path.last { return path }
    return path + [.reference(page: nil, anchor: nil)]
}

/// The iPhone's path after its reference inserted an example (#1211): the
/// notebook that took it, with the reference screens over it gone, or pushed
/// when the reference was opened from the list.
func phonePathAfterReferenceInsert(_ path: [PhoneScreen]) -> [PhoneScreen] {
    guard let notebook = path.lastIndex(of: .notebook) else { return [.notebook] }
    return Array(path[...notebook])
}

/// Whether a reference screen covers the notebook screen in `path` (#1185):
/// UIKit takes a covered screen's views out of the window, so the notebook's
/// page must wait in `parking` there instead of being suspended where it sits
/// (WebKit suspends a web view in no window, see `KernelHost`).
func phoneReferenceCoversNotebook(_ path: [PhoneScreen]) -> Bool {
    guard let notebook = path.lastIndex(of: .notebook) else { return false }
    return path[(notebook + 1)...].contains { screen in
        switch screen {
        case .referenceIndex, .reference: true
        case .notebook: false
        }
    }
}

/// Whether the page must wait in `parking` (#1185): when no screen hosts it, or
/// when a reference covers the notebook screen that does. UIKit takes a
/// covered screen's views out of the window while SwiftUI still counts it
/// host, and WebKit suspends a web view in no window.
func phonePageShouldPark(hostedCount: Int, coveredByReference: Bool) -> Bool {
    hostedCount == 0 || coveredByReference
}

/// Whether a parked page must go back to the notebook screen (#1209): it
/// waits in `parking`, no reference covers the screen any more, and there is
/// a view in a window to put it in (a covered screen's host is out of one).
/// `updateUIView` asks, for a screen SwiftUI rebuilt under the reference,
/// where `onAppear` may have found no host yet.
func phonePageShouldRehost(parked: Bool, coveredByReference: Bool, hostInWindow: Bool) -> Bool {
    parked && !coveredByReference && hostInWindow
}

/// Whether a reference covers the notebook screen, as the page's store keeps
/// it (#1209). Sticky: a park for a reference sets it; a plain park (the
/// server's start loads the page again, the list's `onAppear`) leaves it, and
/// only a rehost, as the reference goes away, clears it.
struct PhoneReferenceCover: Equatable {
    private(set) var covered = false

    mutating func park(coveredByReference: Bool) {
        if coveredByReference { covered = true }
    }

    mutating func rehost() {
        covered = false
    }
}

/// Pure state and palette helpers for the iPhone notebook chrome (#915),
/// kept free of UIKit so both `GanymedeTests` and `GanymedeTests-iOS` can
/// exercise them.
enum PhoneChromeState {
    /// The iPhone navigation bar's display title: the notebook's
    /// `metadata.title` (or first level-1 heading, as the page reports it),
    /// else its file name without a leading `YYYY-MM-DD-` date prefix; without
    /// a notebook, the machine's name or folder name.
    static func displayTitle(
        path: String?,
        metadataTitle: String?,
        isMachine: Bool,
        machineName: String?,
        rootName: String
    ) -> String {
        if let path, !path.isEmpty {
            let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return WindowTarget.displayName(fileStem: stem, metadataTitle: metadataTitle)
        }
        if isMachine {
            return machineName.flatMap { $0.isEmpty ? nil : $0 } ?? "Machine"
        }
        return rootName
    }
}

/// The iPhone header's gradient strip palette (#915, #856), using
/// `SidebarRGB` so unit tests verify WCAG AA (>= 4.5:1) text contrast across
/// both gradient endpoints in light and dark appearance for every theme.
enum PhoneHeaderPalette {
    /// Navy sky (#2B3A67) at the leading edge in dark mode (`ganymede` fallback).
    static let darkLeading = SidebarRGB(red: 0.168627, green: 0.227451, blue: 0.403922)
    /// Navy sky warmed with subtle Orbit Orange tint (#3D2F3A) at the trailing edge in dark mode (`ganymede` fallback).
    static let darkTrailing = SidebarRGB(red: 0.239216, green: 0.184314, blue: 0.227451)
    /// Moon cream (#F4E9D8) for dark-mode header titles (`ganymede` fallback).
    static let darkTitleInk = SidebarPalette.darkBrand
    /// Cool slate (#B8BDD1) for dark-mode header captions and chips (`ganymede` fallback).
    static let darkSubtitleInk = SidebarPalette.darkCaption

    /// Warm cream with a soft navy tint (#EDEAE2) at the leading edge in light mode (`ganymede` fallback).
    static let lightLeading = SidebarRGB(red: 0.929412, green: 0.917647, blue: 0.886275)
    /// Warm cream with a subtle apricot warmth (#F5EAE0) at the trailing edge in light mode (`ganymede` fallback).
    static let lightTrailing = SidebarRGB(red: 0.960784, green: 0.917647, blue: 0.878431)
    /// Deep navy (#1B2036) for light-mode header titles (`ganymede` fallback).
    static let lightTitleInk = SidebarPalette.lightInk
    /// Navy-slate (#3E4663) for light-mode header captions and chips (`ganymede` fallback).
    static let lightSubtitleInk = SidebarPalette.lightCaption

    static func leadingRGB(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> SidebarRGB {
        theme.rgb(.phoneHeaderLeading, isDark: colorScheme == .dark)
    }

    static func trailingRGB(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> SidebarRGB {
        theme.rgb(.phoneHeaderTrailing, isDark: colorScheme == .dark)
    }

    static func titleRGB(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> SidebarRGB {
        theme.rgb(.phoneHeaderTitle, isDark: colorScheme == .dark)
    }

    static func subtitleRGB(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> SidebarRGB {
        theme.rgb(.phoneHeaderSubtitle, isDark: colorScheme == .dark)
    }

    static func gradientColors(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> [Color] {
        [
            leadingRGB(for: colorScheme, theme: theme).color,
            trailingRGB(for: colorScheme, theme: theme).color,
        ]
    }

    static func leadingColor(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> Color {
        leadingRGB(for: colorScheme, theme: theme).color
    }

    static func titleColor(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> Color {
        titleRGB(for: colorScheme, theme: theme).color
    }

    static func subtitleColor(
        for colorScheme: ColorScheme,
        theme: CatalogTheme = AppTheme.currentThemeSnapshot
    ) -> Color {
        subtitleRGB(for: colorScheme, theme: theme).color
    }
}

/// Compact kernel chip view-model for the iPhone header strip (#915):
/// `dot · TS · Studio Mac` / `dot · TS · This iPhone`, keeping the full
/// status line and dot status for VoiceOver.
struct PhoneKernelChipState: Equatable {
    var label: String
    var kind: HeaderStatus.ChipKind
    var needsAttention: Bool
    var dotAccessibilityLabel: String
    var buttonAccessibilityLabel: String
    var saveNote: String?

    private static let shortLanguageNames = [
        "typescript": "TS",
        "javascript": "JS",
        "python": "Py",
        "julia": "Jl",
        "rust": "Rs",
        "sql": "SQL",
        "r": "R",
        "go": "Go",
        "bash": "Bash",
    ]

    /// Compact language badge for the narrow iPhone header strip.
    static func shortLanguage(_ language: String?, fallbackKernel: String?) -> String {
        if let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let short = shortLanguageNames[raw.lowercased()] { return short }
            return HeaderStatus.languageName(raw) ?? raw
        }
        return fallbackKernel ?? "No kernel"
    }

    static func make(header: HeaderStatus) -> PhoneKernelChipState {
        let label: String
        if header.kernelMissing {
            label = "\(header.kernel ?? "Kernel") not installed"
        } else {
            let lang = shortLanguage(header.language, fallbackKernel: header.kernel)
            label = [lang, header.runsOn].compactMap { $0 }.joined(separator: " · ")
        }
        return PhoneKernelChipState(
            label: label,
            kind: header.chipKind,
            needsAttention: header.needsAttention,
            dotAccessibilityLabel: header.dotLabel,
            buttonAccessibilityLabel: header.full,
            saveNote: header.saveNote
        )
    }
}

/// Whether the iPhone shows its bars around the page: the header strip, the
/// bottom bar and the system's form bar (arrows and checkmark). They make
/// room for code while a cell is edited with the on-screen keyboard
/// (ganymede#1241); the page's key row has the key that puts it away.
enum PhoneEditingChrome {
    /// More than a hardware keyboard's small bar at the bottom of the
    /// screen, and less than any on-screen keyboard.
    static let minimumKeyboardOverlap: CGFloat = 120

    /// How much of the window the keyboard's end frame covers, both in the
    /// window's coordinates.
    static func overlap(keyboard: CGRect, window: CGRect) -> CGFloat {
        let covered = window.intersection(keyboard)
        return covered.isNull ? 0 : covered.height
    }

    /// Whether the on-screen keyboard is up.
    static func keyboardUp(overlap: CGFloat) -> Bool {
        overlap > minimumKeyboardOverlap
    }

    /// Hidden only while a notebook's cell is edited under the keyboard: a
    /// keyboard for a sheet, an alert or another field keeps them.
    static func showsBars(keyboardUp: Bool, editingCell: Bool, hasNotebook: Bool, journal: Bool) -> Bool {
        !(keyboardUp && editingCell && hasNotebook && !journal)
    }
}

/// Pure view-model for the iPhone floating glass bottom bar (#915), switching
/// between Notebook mode (Outline, cell stepper, Run + Interrupt) and Journal
/// mode (compact section navigation bar).
struct PhoneBottomBarState: Equatable {
    enum Mode: Equatable {
        case hidden
        case notebook
        case journal
    }

    var mode: Mode
    var stepperLabel: String?
    var stepperAccessibilityLabel: String
    var currentSectionTitle: String?
    var previousCellIndex: Int?
    var nextCellIndex: Int?
    var canStepPrevious: Bool
    var canStepNext: Bool
    var canRun: Bool
    var canOpenRunMenu: Bool
    var showsInterrupt: Bool
    var journalSectionEyebrow: String
    var journalSectionTitle: String
    var journalBarAccessibilityLabel: String

    /// The `go-to-cell` command argument for a cell index, or nil when out of bounds.
    static func goToCellArgument(for index: Int?) -> String? {
        index.map(String.init)
    }

    static func make(state: PageState) -> PhoneBottomBarState {
        guard state.hasNotebook else {
            return PhoneBottomBarState(
                mode: .hidden,
                stepperLabel: nil,
                stepperAccessibilityLabel: "No cells",
                currentSectionTitle: nil,
                previousCellIndex: nil,
                nextCellIndex: nil,
                canStepPrevious: false,
                canStepNext: false,
                canRun: false,
                canOpenRunMenu: false,
                showsInterrupt: false,
                journalSectionEyebrow: "Outline",
                journalSectionTitle: "No headings",
                journalBarAccessibilityLabel: "Outline"
            )
        }

        let isJournal = state.journal == true
        let mode: Mode = isJournal ? .journal : .notebook

        let stepperAccessibilityLabel: String
        if let active = state.activeCell, let count = state.cellCount, count > 0, active >= 0, active < count {
            stepperAccessibilityLabel = "Cell \(active + 1) of \(count)"
        } else {
            stepperAccessibilityLabel = "No cells"
        }

        let headings = state.headings
        let journalSectionEyebrow: String
        let journalSectionTitle: String
        if headings.isEmpty {
            journalSectionEyebrow = "Outline"
            journalSectionTitle = "No headings"
        } else if let idx = state.currentHeadingIndex, headings.indices.contains(idx) {
            journalSectionEyebrow = "Section \(idx + 1) of \(headings.count)"
            journalSectionTitle = headings[idx].text
        } else {
            journalSectionEyebrow = "\(headings.count) \(headings.count == 1 ? "section" : "sections")"
            journalSectionTitle = headings[0].text
        }

        let journalBarAccessibilityLabel = "\(journalSectionEyebrow), \(journalSectionTitle)"

        return PhoneBottomBarState(
            mode: mode,
            stepperLabel: state.cellStepperLabel,
            stepperAccessibilityLabel: stepperAccessibilityLabel,
            currentSectionTitle: state.currentHeading?.text,
            previousCellIndex: state.previousCellIndex,
            nextCellIndex: state.nextCellIndex,
            canStepPrevious: state.editsCells && state.previousCellIndex != nil,
            canStepNext: state.editsCells && state.nextCellIndex != nil,
            canRun: state.editsCells,
            canOpenRunMenu: state.hasNotebook,
            showsInterrupt: state.isBusy,
            journalSectionEyebrow: journalSectionEyebrow,
            journalSectionTitle: journalSectionTitle,
            journalBarAccessibilityLabel: journalBarAccessibilityLabel
        )
    }
}

/// Pure view-model for the iPhone Outline sheet (#915): summary subtitle,
/// numbered sections with accessible status dots, and quick-insert footer state.
struct PhoneOutlineSheetState: Equatable {
    struct Row: Identifiable, Equatable {
        /// 0-based heading index in `PageState.headings`.
        var id: Int
        /// 1-based section number shown beside the heading.
        var number: Int
        var level: Int
        var indentLevel: Int
        var text: String
        /// Target cell index for `go-to-cell`.
        var cell: Int
        var status: PageState.SectionStatus

        var statusAccessibilityLabel: String { status.accessibilityLabel }
        var rowAccessibilityLabel: String { "\(number). \(text), \(status.accessibilityLabel)" }
        var goToCellArgument: String { String(cell) }
    }

    var summaryText: String?
    var rows: [Row]
    var canRunMenu: Bool
    var canInsertCells: Bool
    var emptyMessage: String

    var isEmpty: Bool { rows.isEmpty }

    static func make(state: PageState) -> PhoneOutlineSheetState {
        let headings = state.headings
        let topLevel = headings.map(\.level).min() ?? 1
        let rows = headings.enumerated().map { index, heading in
            Row(
                id: index,
                number: index + 1,
                level: heading.level,
                indentLevel: max(0, heading.level - topLevel),
                text: heading.text,
                cell: heading.cell,
                status: state.sectionStatus(at: index)
            )
        }
        return PhoneOutlineSheetState(
            summaryText: state.outlineSummary,
            rows: rows,
            canRunMenu: state.hasNotebook,
            canInsertCells: state.editsCells,
            emptyMessage: state.hasNotebook ? "No headings in this notebook" : "No notebook open"
        )
    }
}
