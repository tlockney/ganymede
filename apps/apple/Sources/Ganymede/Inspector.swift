import SwiftUI
#if os(macOS)
import AppKit

/// A notebook window's right inspector (#249): the notebook's Outline and
/// its kernel's Variables, picked with a segmented control, resized from
/// its leading edge. The built-in agent's panel joins them later (#123).
struct Inspector: View {
    @Bindable var inspector: InspectorController
    var page: PageModel
    /// The width of the area the notebook and inspector share, for the
    /// limit on how wide the inspector gets.
    let available: Double
    /// It fills the window (#250): as wide as the area, not resizable.
    var fills = false
    /// Its fill control: fills the window, or restores the layout.
    var toggleFill: () -> Void = {}
    /// The width when a drag of the leading edge began.
    @State private var dragStart: Double?

    var body: some View {
        HStack(spacing: 0) {
            if !fills { resizeEdge }
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Picker("Inspector", selection: $inspector.tab) {
                        ForEach(InspectorTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("inspector-tab-picker")
                    FillButton(fills: fills, area: "inspector", action: toggleFill)
                }
                .padding(8)
                Divider()
                switch inspector.tab {
                case .outline:
                    OutlineNavigator(page: page)
                case .variables:
                    VariablesInspector(page: page)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Kept within the window as it gets narrower; the stored width
        // comes back when it is wide again.
        .frame(width: fills ? nil : CGFloat(InspectorController.clamp(inspector.width, available: available)))
        .frame(maxWidth: fills ? .infinity : nil)
        .background(.background)
        .background(InspectorFocus.RegionMarker())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector-panel")
    }

    /// Its leading edge, which resizes it.
    private var resizeEdge: some View {
        Rectangle()
            .fill(SwiftUI.Color(nsColor: .separatorColor))
            .frame(width: 1)
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStart ?? inspector.width
                        dragStart = start
                        inspector.resize(to: start - drag.translation.width, available: available)
                        NSCursor.resizeLeftRight.set()
                    }
                    .onEnded { _ in dragStart = nil }
            )
    }
}

/// The areas a filling one folds (#250), as a thin row or column of
/// icons; clicking one brings it back.
struct FoldedStrip: View {
    struct Item {
        var title: String
        var systemImage: String
        var action: () -> Void
    }

    static let thickness: CGFloat = 28

    let items: [Item]
    let axis: Axis

    var body: some View {
        let layout = axis == .vertical
            ? AnyLayout(VStackLayout(spacing: 4))
            : AnyLayout(HStackLayout(spacing: 4))
        layout {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Button(action: item.action) {
                    if axis == .vertical {
                        Image(systemName: item.systemImage)
                            .frame(width: 20, height: 20)
                    } else {
                        Label(item.title, systemImage: item.systemImage)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.borderless)
                .help("Show \(item.title)")
                .accessibilityLabel("Show \(item.title)")
                .accessibilityIdentifier("folded-strip-\(item.title.lowercased().replacingOccurrences(of: " ", with: "-"))")
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("folded-strip")
        .padding(4)
        .frame(width: axis == .vertical ? Self.thickness : nil, height: axis == .horizontal ? Self.thickness : nil)
        .frame(maxWidth: axis == .horizontal ? .infinity : nil, maxHeight: axis == .vertical ? .infinity : nil,
               alignment: .topLeading)
    }
}

/// What ⇧⌘↩ acts on in the front notebook window (#250).
struct WindowFill {
    var filled: WindowArea?
    /// Fills the window with the area that has the keyboard, or restores.
    var toggle: () -> Void
}

struct WindowFillKey: FocusedValueKey {
    typealias Value = WindowFill
}

extension FocusedValues {
    var windowFill: WindowFill? {
        get { self[WindowFillKey.self] }
        set { self[WindowFillKey.self] = newValue }
    }
}

/// View › Fill Window / Restore Layout (⇧⌘↩).
struct FillCommands: View {
    @FocusedValue(\.windowFill) private var fill

    var body: some View {
        Button(fill?.filled == nil ? "Fill Window" : "Restore Layout") { fill?.toggle() }
            .keyboardShortcut(MacCommandShortcuts.fillWindow)
            .disabled(fill == nil)
    }
}

/// View › Show/Hide Inspector (⌥⌘0), for the front notebook window.
struct InspectorCommands: View {
    @FocusedValue(\.inspectorController) private var inspector

    var body: some View {
        Button(inspector?.isVisible == true ? "Hide Inspector" : "Show Inspector") {
            inspector?.toggle()
        }
        .keyboardShortcut("0", modifiers: [.command, .option])
        // Only a tab with a notebook has one (#729).
        .disabled(inspector?.available != true)
    }
}
#endif

/// The kernel's variables (#242, #249, #276, #1085), shared across the Mac and
/// iPad inspectors: compact single-line rows with syntax-tinted values, count
/// badges, inline 50-item paging, and Focus drill-in breadcrumbs.
struct VariablesInspector: View {
    var page: PageModel

    var body: some View {
        let variables = page.state.variables
        let focusPath = page.state.hasNotebook && variables?.state == "ready"
            ? (variables?.focusPath ?? [])
            : []
        let focusPager = page.state.hasNotebook && variables?.state == "ready"
            ? variables?.focusPager
            : nil

        VStack(spacing: 0) {
            if !focusPath.isEmpty {
                VariablesBreadcrumbs(path: focusPath) { target in
                    page.run("focus-variable", arg: PageState.variablePath(target))
                }
            }
            content(for: variables)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let focusPager {
                VariablesFooterPager(
                    pager: focusPager,
                    label: focusPath.last ?? "collection",
                    disabled: variables?.focusLoading == true
                ) { start, size in
                    page.run(
                        "page-variable",
                        arg: PageState.variablePageRequest(path: focusPager.path, start: start, count: size)
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func content(for variables: PageState.Variables?) -> some View {
        if !page.state.hasNotebook {
            note("No notebook open")
        } else if let variables, variables.state == "ready", !variables.rows.isEmpty {
            let list = List(variables.rows) { row in
                if row.isPager, let pager = row.pager {
                    VariablePagerRow(
                        pager: pager,
                        depth: row.depth,
                        disabled: row.loading == true
                    ) { start, size in
                        page.run(
                            "page-variable",
                            arg: PageState.variablePageRequest(path: pager.path, start: start, count: size)
                        )
                    }
                } else {
                    VariableRow(
                        row: row,
                        toggle: { page.run("toggle-variable", arg: PageState.variablePath(row)) },
                        focus: { page.run("focus-variable", arg: PageState.variablePath(row)) }
                    )
                }
            }
            #if os(iOS)
            list
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .accessibilityIdentifier("variables-inspector")
            #else
            list
                .listStyle(.inset)
                .accessibilityIdentifier("variables-inspector")
            #endif
        } else {
            note(Self.message(for: variables))
        }
    }

    /// What shows instead of rows, as the page's own view words it.
    static func message(for variables: PageState.Variables?) -> String {
        InspectorController.variablesMessage(for: variables)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding()
            .accessibilityIdentifier("variables-inspector")
    }
}

private struct VariablesBreadcrumbs: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    let path: [String]
    let onFocus: ([String]) -> Void

    private var linkColor: Color {
        appTheme.color(.accentText, for: colorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Button("Globals") { onFocus([]) }
                        .buttonStyle(.plain)
                        .foregroundStyle(linkColor)
                    ForEach(Array(path.enumerated()), id: \.offset) { index, segment in
                        Text("›")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        if index == path.count - 1 {
                            Text(segment)
                                .fontWeight(.semibold)
                                .foregroundStyle(.primary)
                        } else {
                            Button(segment) { onFocus(Array(path.prefix(index + 1))) }
                                .buttonStyle(.plain)
                                .foregroundStyle(linkColor)
                        }
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(Color.secondary.opacity(0.08))
            Divider()
        }
    }
}

private struct VariableRow: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    let row: PageState.Variables.Row
    let toggle: () -> Void
    let focus: () -> Void
    #if os(macOS)
    @State private var hovered = false
    #endif

    private var chevronWidth: CGFloat {
        #if os(iOS)
        IPadLayout.minimumTouchTarget
        #else
        14
        #endif
    }

    private var valueColor: Color {
        switch row.tone {
        case "string":
            appTheme.color(.accentText, for: colorScheme)
        case "number", "boolean":
            appTheme.color(.editorNumber, for: colorScheme)
        case "null", "function", "container":
            .secondary
        default:
            .primary
        }
    }

    private var tooltip: String {
        row.type.isEmpty ? "\(row.name) = \(row.value)" : "\(row.name): \(row.type) = \(row.value)"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            disclosure
                .padding(.leading, CGFloat(row.depth) * 12)
            HStack(alignment: .center, spacing: 5) {
                Text(row.name)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(row.entryKind == "index" ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if row.entryKind == "map-entry" {
                    Text("→")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(row.shownValue)
                    .font(.system(.callout, design: .monospaced))
                    .italic(row.tone == "null" || row.tone == "function")
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let badge = row.badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if row.expandable { focus() }
            }
            #if os(macOS)
            if hovered && row.expandable {
                Button(action: focus) {
                    Image(systemName: "scope")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Focus \(row.name)")
                .accessibilityLabel("Focus \(row.name)")
            }
            #endif
        }
        #if os(macOS)
        .onHover { hovered = $0 }
        #endif
        .contextMenu {
            Button("Copy Value") { copyToPasteboard(row.value) }
            if let expr = row.evaluateName, !expr.isEmpty {
                Button("Copy Expression") { copyToPasteboard(expr) }
            }
            if row.expandable {
                Divider()
                Button("Focus \(row.name)") { focus() }
            }
        }
        .help(tooltip)
    }

    @ViewBuilder
    private var disclosure: some View {
        if row.expandable {
            Button(action: toggle) {
                Group {
                    if row.loading == true {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: row.expanded ? "chevron.down" : "chevron.right")
                            .font(.caption)
                    }
                }
                #if os(iOS)
                .frame(width: chevronWidth, height: IPadLayout.minimumTouchTarget)
                .contentShape(Rectangle())
                #else
                .frame(width: chevronWidth)
                #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(row.expanded ? "Collapse" : "Expand") \(row.name)")
        } else {
            Color.clear.frame(width: chevronWidth, height: 1)
        }
    }
}

private struct VariablePagerRow: View {
    let pager: PageState.Variables.Pager
    let depth: Int
    let disabled: Bool
    let onPage: (Int, Int?) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(pager.rangeLabel)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            VariablePagerNav(
                pager: pager,
                label: pager.path.last ?? "items",
                disabled: disabled,
                onPage: onPage
            )
        }
        .padding(.leading, CGFloat(depth) * 12)
    }
}

private struct VariablesFooterPager: View {
    private static let pageSizes = [25, 50, 100]

    let pager: PageState.Variables.Pager
    let label: String
    let disabled: Bool
    let onPage: (Int, Int?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 6) {
                Text(pager.rangeLabel)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Menu("\(pager.pageSize)/pg") {
                    ForEach(Self.pageSizes, id: \.self) { size in
                        Button("\(size) per page") { onPage(0, size) }
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .disabled(disabled)
                VariablePagerNav(pager: pager, label: label, disabled: disabled, onPage: onPage)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08))
        }
    }
}

private struct VariablePagerNav: View {
    let pager: PageState.Variables.Pager
    let label: String
    let disabled: Bool
    let onPage: (Int, Int?) -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button {
                onPage((pager.currentPage - 1) * pager.pageSize, pager.pageSize)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption)
                    #if os(iOS)
                    .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.borderless)
            .disabled(disabled || !pager.hasPrev)
            .accessibilityLabel("Previous page of \(label)")

            Text("\(pager.currentPage + 1)/\(pager.totalPages)")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Button {
                onPage((pager.currentPage + 1) * pager.pageSize, pager.pageSize)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    #if os(iOS)
                    .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.borderless)
            .disabled(disabled || !pager.hasNext)
            .accessibilityLabel("Next page of \(label)")
        }
    }
}
