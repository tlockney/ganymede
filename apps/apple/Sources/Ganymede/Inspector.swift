import SwiftUI
#if os(macOS)
import AppKit

/// A notebook window's right inspector (#249, #123): the kernel's Variables
/// and the optional built-in Agent, picked with a segmented control and
/// resized from its leading edge.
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
                case .variables:
                    VariablesInspector(page: page, onExpandModal: {
                        if InspectorController.expandModalLayoutAction(fills: fills) == .exitFill {
                            toggleFill()
                        }
                    })
                case .agent:
                    AgentInspectorView(page: page, agent: page.agent, onJump: fills ? toggleFill : {})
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
        Button(fill?.filled == nil ? FillWindowTitle.fill : FillWindowTitle.restore) { fill?.toggle() }
            .userMenuKey("menu:fill-window", fixed: AppMenuShortcut.fillWindow)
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
        .userMenuKey("toggle-inspector", fixed: AppMenuShortcut.inspector)
        // Only a tab with a notebook has one (#729).
        .disabled(inspector?.available != true)
    }
}
#endif

/// The kernel's variables (#242, #249, #276, #1085, #1087), shared across the
/// Mac and iPad inspectors: compact single-line rows with syntax-tinted values,
/// count badges, inline 50-item paging, Focus drill-in breadcrumbs, filter/sort
/// toolbar, pinned watches, and a capability-gated read-only expression bar.
struct VariablesInspector: View {
    var page: PageModel
    var onExpandModal: (() -> Void)? = nil

    private func expand(_ path: [String]) {
        InspectorController.expandVariable(path: path, in: page, onExpandModal: onExpandModal)
    }

    var body: some View {
        let variables = page.state.variables
        let ready = page.state.hasNotebook && variables?.state == "ready"
        let focusPath = ready ? (variables?.focusPath ?? []) : []
        let focusPager = ready ? variables?.focusPager : nil

        VStack(spacing: 0) {
            if !focusPath.isEmpty {
                VariablesBreadcrumbs(
                    path: focusPath,
                    onFocus: { target in
                        page.run("focus-variable", arg: PageState.variablePath(target))
                    },
                    onExpand: { expand(focusPath) }
                )
            }
            if ready, let variables {
                VariablesControlsBar(
                    focusPath: focusPath,
                    query: variables.query,
                    canExpandAll: variables.canExpandAll ?? false,
                    canCollapseAll: variables.canCollapseAll ?? false,
                    onQuery: { arg in page.run("query-variables", arg: arg) },
                    onExpandAll: { page.run("expand-all-variables") },
                    onCollapseAll: { page.run("collapse-all-variables") }
                )
                if variables.query?.collectionClientFallback == true, let focusPager {
                    VariablesFallbackBanner(count: focusPager.count, total: focusPager.total)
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
            if ready, let variables {
                VariablesEvalBar(
                    supported: variables.capabilities?.pureEvaluate == true,
                    evalResult: variables.evalResult,
                    pinned: variables.pinned ?? [],
                    onEvaluate: { expr in page.run("eval-variable", arg: expr) },
                    onDismiss: { page.run("dismiss-eval-variable") },
                    onPin: { expr in page.run("pin-variable", arg: expr) },
                    onToggle: { row in page.run("toggle-variable", arg: PageState.variablePath(row)) },
                    onPage: { path, start, size in
                        page.run(
                            "page-variable",
                            arg: PageState.variablePageRequest(path: path, start: start, count: size)
                        )
                    },
                    onExpand: { row in expand(row.path) }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func content(for variables: PageState.Variables?) -> some View {
        let pinned = variables?.pinned ?? []
        if !page.state.hasNotebook {
            note("No notebook open")
        } else if let variables, variables.state == "ready", (!variables.rows.isEmpty || !pinned.isEmpty) {
            let list = List {
                if !pinned.isEmpty {
                    Section("Pinned") {
                        ForEach(pinned) { entry in
                            PinnedVariableBlock(
                                entry: entry,
                                onToggle: { row in
                                    page.run("toggle-variable", arg: PageState.variablePath(row))
                                },
                                onPage: { path, start, size in
                                    page.run(
                                        "page-variable",
                                        arg: PageState.variablePageRequest(path: path, start: start, count: size)
                                    )
                                },
                                onExpand: { row in expand(row.path) },
                                onUnpin: { page.run("unpin-variable", arg: entry.id) }
                            )
                        }
                    }
                }
                if !variables.rows.isEmpty {
                    ForEach(variables.rows) { row in
                        variableListRow(row, allowFocus: true, onUnpin: nil)
                    }
                } else {
                    emptyRow(for: variables)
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
        } else if let variables,
                  variables.state == "ready",
                  (variables.focusPath ?? []).isEmpty,
                  (variables.query?.rootFilter.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty,
                  (variables.query?.hiddenFunctionCount ?? 0) > 0 {
            VariablesHiddenFunctionsEmpty(message: Self.message(for: variables)) {
                page.run("query-variables", arg: PageState.variableQueryRequest(hideFunctions: false))
            }
            .accessibilityIdentifier("variables-inspector")
        } else {
            note(Self.message(for: variables))
        }
    }

    @ViewBuilder
    private func variableListRow(
        _ row: PageState.Variables.Row,
        allowFocus: Bool,
        onUnpin: (() -> Void)?
    ) -> some View {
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
                allowFocus: allowFocus,
                toggle: { page.run("toggle-variable", arg: PageState.variablePath(row)) },
                focus: { page.run("focus-variable", arg: PageState.variablePath(row)) },
                onExpand: { expand(row.path) },
                onUnpin: onUnpin
            )
        }
    }

    @ViewBuilder
    private func emptyRow(for variables: PageState.Variables) -> some View {
        if (variables.focusPath ?? []).isEmpty,
           (variables.query?.rootFilter.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty,
           (variables.query?.hiddenFunctionCount ?? 0) > 0 {
            VariablesHiddenFunctionsEmpty(message: Self.message(for: variables)) {
                page.run("query-variables", arg: PageState.variableQueryRequest(hideFunctions: false))
            }
            .frame(maxWidth: .infinity)
        } else {
            Text(Self.message(for: variables))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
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

private struct VariablesHiddenFunctionsEmpty: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    let message: String
    let onShowFunctions: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Show functions", action: onShowFunctions)
                .buttonStyle(.plain)
                .foregroundStyle(appTheme.color(.accentText, for: colorScheme))
        }
        .padding()
    }
}

private struct VariablesControlsBar: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    let focusPath: [String]
    let query: PageState.Variables.Query?
    let canExpandAll: Bool
    let canCollapseAll: Bool
    let onQuery: (String) -> Void
    let onExpandAll: () -> Void
    let onCollapseAll: () -> Void

    @State private var filterText = ""
    @FocusState private var filterFocused: Bool

    private var isFocusedCollection: Bool { !focusPath.isEmpty }
    private var syncedFilter: String {
        isFocusedCollection ? (query?.collectionFilter ?? "") : (query?.rootFilter ?? "")
    }
    private var hideFunctions: Bool { query?.hideFunctions ?? true }
    private var hiddenFunctionCount: Int { query?.hiddenFunctionCount ?? 0 }

    private var rootSortLabel: String {
        switch query?.rootSort {
        case "name-desc": return "Name Z–A"
        case "type": return "Type"
        case "size": return "Size"
        default: return "Name A–Z"
        }
    }

    private var collectionSortLabel: String {
        switch (query?.collectionSortBy, query?.collectionSortDir) {
        case ("key", "asc"): return "Key A–Z"
        case ("key", "desc"): return "Key Z–A"
        case ("value", "asc"): return "Value ↑"
        case ("value", "desc"): return "Value ↓"
        default: return "Natural"
        }
    }

    private var fnToggle: FunctionsTogglePresentation {
        InspectorController.functionsTogglePresentation(
            hideFunctions: hideFunctions,
            hiddenCount: hiddenFunctionCount
        )
    }

    private func treeButton(
        symbol: String,
        help: String,
        label: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                #if os(iOS)
                .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                #else
                .frame(minWidth: 22, minHeight: 22)
                #endif
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
        .disabled(!enabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(
                        isFocusedCollection ? "Filter \(focusPath.last ?? "items")…" : "Filter variables…",
                        text: $filterText
                    )
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused($filterFocused)
                    .accessibilityLabel(
                        isFocusedCollection ? "Filter \(focusPath.last ?? "items")" : "Filter variables"
                    )
                    if !filterText.isEmpty {
                        Button {
                            filterText = ""
                            sendFilter("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                #if os(iOS)
                                .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                                .contentShape(Rectangle())
                                #endif
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear filter")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))

                if isFocusedCollection {
                    Menu {
                        Button("Natural") {
                            onQuery(PageState.variableQueryRequest(collectionSortBy: "natural", collectionSortDir: "asc"))
                        }
                        Button("Key A–Z") {
                            onQuery(PageState.variableQueryRequest(collectionSortBy: "key", collectionSortDir: "asc"))
                        }
                        Button("Key Z–A") {
                            onQuery(PageState.variableQueryRequest(collectionSortBy: "key", collectionSortDir: "desc"))
                        }
                        Button("Value ↑") {
                            onQuery(PageState.variableQueryRequest(collectionSortBy: "value", collectionSortDir: "asc"))
                        }
                        Button("Value ↓") {
                            onQuery(PageState.variableQueryRequest(collectionSortBy: "value", collectionSortDir: "desc"))
                        }
                    } label: {
                        Text(collectionSortLabel)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .accessibilityLabel("Sort \(focusPath.last ?? "collection")")
                } else {
                    Menu {
                        Button("Name A–Z") { onQuery(PageState.variableQueryRequest(rootSort: "name-asc")) }
                        Button("Name Z–A") { onQuery(PageState.variableQueryRequest(rootSort: "name-desc")) }
                        Button("Type") { onQuery(PageState.variableQueryRequest(rootSort: "type")) }
                        Button("Size") { onQuery(PageState.variableQueryRequest(rootSort: "size")) }
                    } label: {
                        Text(rootSortLabel)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .accessibilityLabel("Sort variables")

                    Button {
                        onQuery(PageState.variableQueryRequest(hideFunctions: !hideFunctions))
                    } label: {
                        Text("ƒ")
                            .font(.system(.caption, design: .monospaced))
                            .italic()
                            .fontWeight(fnToggle.isActive ? .semibold : .regular)
                            .foregroundStyle(
                                fnToggle.isActive
                                    ? appTheme.color(.onAccent, for: colorScheme)
                                    : Color.secondary
                            )
                            #if os(iOS)
                            .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                            #else
                            .frame(minWidth: 22, minHeight: 22)
                            #endif
                            .background(
                                fnToggle.isActive
                                    ? appTheme.color(.accentFill, for: colorScheme)
                                    : Color.secondary.opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(fnToggle.help)
                    .accessibilityLabel(fnToggle.accessibilityLabel)
                    .accessibilityValue(fnToggle.accessibilityValue)
                    .accessibilityAddTraits(fnToggle.isActive ? .isSelected : [])
                }

                // Expand All and Collapse All, at Globals and when focused (#1195).
                treeButton(
                    symbol: "rectangle.expand.vertical",
                    help: "Expand All",
                    label: "Expand all variables",
                    enabled: canExpandAll,
                    action: onExpandAll
                )
                treeButton(
                    symbol: "rectangle.compress.vertical",
                    help: "Collapse All",
                    label: "Collapse all variables",
                    enabled: canCollapseAll,
                    action: onCollapseAll
                )
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            Divider()
        }
        .onAppear { filterText = syncedFilter }
        .onChange(of: focusPath) { _, _ in filterText = syncedFilter }
        .onChange(of: syncedFilter) { _, next in
            if !filterFocused && filterText != next {
                filterText = next
            }
        }
        .onChange(of: filterText) { _, next in
            if next != syncedFilter {
                sendFilter(next)
            }
        }
    }

    private func sendFilter(_ value: String) {
        if isFocusedCollection {
            onQuery(PageState.variableQueryRequest(collectionFilter: value))
        } else {
            onQuery(PageState.variableQueryRequest(rootFilter: value))
        }
    }
}

private struct VariablesFallbackBanner: View {
    let count: Int
    let total: Int

    var body: some View {
        VStack(spacing: 0) {
            Text("Filtering/sorting current page only (\(count.formatted()) of \(total.formatted()))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.08))
            Divider()
        }
    }
}

private struct PinnedVariableBlock: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    let entry: PageState.Variables.Pinned
    let onToggle: (PageState.Variables.Row) -> Void
    let onPage: ([String], Int, Int?) -> Void
    let onExpand: (PageState.Variables.Row) -> Void
    let onUnpin: () -> Void

    var body: some View {
        if let rows = entry.rows, !rows.isEmpty {
            ForEach(rows) { row in
                if row.isPager, let pager = row.pager {
                    VariablePagerRow(
                        pager: pager,
                        depth: row.depth,
                        disabled: row.loading == true,
                        onPage: { start, size in onPage(pager.path, start, size) }
                    )
                } else {
                    VariableRow(
                        row: row,
                        allowFocus: false,
                        toggle: { onToggle(row) },
                        focus: {},
                        onExpand: { onExpand(row) },
                        onUnpin: row.depth == 0 ? onUnpin : nil
                    )
                }
            }
        } else if let error = entry.error {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(entry.expression)
                        .font(.system(.caption, design: .monospaced))
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(action: onUnpin) {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            #if os(iOS)
                            .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                            .contentShape(Rectangle())
                            #endif
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Unpin \(entry.expression)")
                }
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.primary)
                if let hint = entry.hint, !hint.isEmpty {
                    Text(hint)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 6)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(appTheme.color(.red, for: colorScheme))
                    .frame(width: 2)
            }
        } else {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(entry.expression)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onUnpin) {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Unpin \(entry.expression)")
            }
        }
    }
}

private struct VariablesEvalBar: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    let supported: Bool
    let evalResult: PageState.Variables.EvalResult?
    let pinned: [PageState.Variables.Pinned]
    let onEvaluate: (String) -> Void
    let onDismiss: () -> Void
    let onPin: (String) -> Void
    let onToggle: (PageState.Variables.Row) -> Void
    let onPage: ([String], Int, Int?) -> Void
    let onExpand: (PageState.Variables.Row) -> Void

    @State private var expression = ""
    @State private var history: [String] = []
    @State private var historyCursor: Int? = nil
    @State private var draft = ""
    @State private var applyingHistory = false

    private var alreadyPinned: Bool {
        guard let expr = evalResult?.expression.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return pinned.contains { $0.expression == expr }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if !supported {
                Text("Read-only expression bar is unavailable for this kernel.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.08))
            } else {
                if let evalResult {
                    evalDrawer(evalResult)
                    Divider()
                }
                HStack(spacing: 5) {
                    Text("❯")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Inspect expression (read-only)…", text: $expression)
                        .textFieldStyle(.plain)
                        .font(.system(.caption, design: .monospaced))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .accessibilityLabel("Read-only expression")
                        .onChange(of: expression) { _, _ in
                            if applyingHistory {
                                applyingHistory = false
                            } else {
                                historyCursor = nil
                            }
                        }
                        .onSubmit { submit() }
                        .onKeyPress(.upArrow) { stepHistory(-1) }
                        .onKeyPress(.downArrow) { stepHistory(1) }
                        .onKeyPress(.escape) { handleEscape() }
                    Button("Run") { submit() }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(appTheme.color(.onAccent, for: colorScheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            appTheme.color(.accentFill, for: colorScheme),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .disabled(
                            expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || evalResult?.kind == "loading"
                        )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private func evalDrawer(_ result: PageState.Variables.EvalResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(drawerTitle(for: result))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer(minLength: 4)
                if result.kind == "result", let rootRow = result.rows?.first {
                    Button {
                        onExpand(rootRow)
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            #if os(iOS)
                            .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                            .contentShape(Rectangle())
                            #endif
                    }
                    .buttonStyle(.plain)
                    .help("Open \(result.expression) in modal")
                    .accessibilityLabel("Open \(result.expression) in modal")
                }
                if result.kind == "result" {
                    Button(alreadyPinned ? "Pinned" : "Pin") {
                        onPin(result.expression)
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(
                        alreadyPinned
                            ? Color.secondary
                            : appTheme.color(.accentText, for: colorScheme)
                    )
                    .disabled(alreadyPinned)
                    .accessibilityLabel("Pin \(result.expression)")
                }
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss result")
            }
            if result.kind == "loading" {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Evaluating \(result.expression)…")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if result.kind == "result", let rows = result.rows {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in
                            if row.isPager, let pager = row.pager {
                                VariablePagerRow(
                                    pager: pager,
                                    depth: row.depth,
                                    disabled: row.loading == true,
                                    onPage: { start, size in onPage(pager.path, start, size) }
                                )
                            } else {
                                VariableRow(
                                    row: row,
                                    allowFocus: false,
                                    toggle: { onToggle(row) },
                                    focus: {},
                                    onExpand: { onExpand(row) },
                                    onUnpin: nil
                                )
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            } else if result.kind == "error" {
                VStack(alignment: .leading, spacing: 3) {
                    Text(result.message ?? "Evaluation failed.")
                        .font(.caption)
                        .foregroundStyle(.primary)
                    if let hint = result.hint, !hint.isEmpty {
                        Text(hint)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 6)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(appTheme.color(.red, for: colorScheme))
                        .frame(width: 2)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
    }

    private func drawerTitle(for result: PageState.Variables.EvalResult) -> String {
        switch result.kind {
        case "loading":
            return "Evaluating"
        case "error":
            return result.sideEffect == true ? "Read-only blocked" : "Error"
        default:
            return "Result"
        }
    }

    private func submit() {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if history.last != trimmed {
            history.append(trimmed)
            if history.count > 50 { history.removeFirst(history.count - 50) }
        }
        historyCursor = nil
        draft = ""
        onEvaluate(trimmed)
    }

    private func setExpressionFromHistory(_ next: String) {
        if next != expression {
            applyingHistory = true
            expression = next
        }
    }

    private func stepHistory(_ delta: Int) -> KeyPress.Result {
        guard !history.isEmpty else { return .ignored }
        if delta < 0 {
            if let cursor = historyCursor {
                if cursor > 0 {
                    historyCursor = cursor - 1
                    setExpressionFromHistory(history[cursor - 1])
                }
            } else {
                draft = expression
                let last = history.count - 1
                historyCursor = last
                setExpressionFromHistory(history[last])
            }
            return .handled
        }
        guard let cursor = historyCursor else { return .ignored }
        if cursor + 1 < history.count {
            historyCursor = cursor + 1
            setExpressionFromHistory(history[cursor + 1])
        } else {
            historyCursor = nil
            setExpressionFromHistory(draft)
        }
        return .handled
    }

    private func handleEscape() -> KeyPress.Result {
        if evalResult != nil {
            onDismiss()
            historyCursor = nil
            return .handled
        }
        if !expression.isEmpty {
            expression = ""
            historyCursor = nil
            return .handled
        }
        return .ignored
    }
}

private struct VariablesBreadcrumbs: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    let path: [String]
    let onFocus: ([String]) -> Void
    let onExpand: () -> Void

    private var linkColor: Color {
        appTheme.color(.accentText, for: colorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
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
                    .padding(.leading, 10)
                    .padding(.vertical, 6)
                }
                Button(action: onExpand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                        .contentShape(Rectangle())
                        #else
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        #endif
                }
                .buttonStyle(.plain)
                .help("Open \(path.last ?? "variable") in modal")
                .accessibilityLabel("Open \(path.last ?? "variable") in modal")
                .padding(.trailing, 4)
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
    var allowFocus = true
    let toggle: () -> Void
    let focus: () -> Void
    var onExpand: (() -> Void)? = nil
    var onUnpin: (() -> Void)? = nil
    #if os(macOS)
    @State private var hovered = false
    #endif

    private var canFocus: Bool { allowFocus && row.expandable }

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
            return appTheme.color(.accentText, for: colorScheme)
        case "number", "boolean":
            return appTheme.color(.editorNumber, for: colorScheme)
        case "null", "function", "container":
            return .secondary
        default:
            return .primary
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
                if canFocus { focus() }
            }
            #if os(macOS)
            if hovered && canFocus {
                Button(action: focus) {
                    Image(systemName: "scope")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Focus \(row.name)")
                .accessibilityLabel("Focus \(row.name)")
            }
            if hovered, let onExpand {
                Button(action: onExpand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open \(row.name) in modal")
                .accessibilityLabel("Open \(row.name) in modal")
            }
            #endif
            if let onUnpin {
                Button(action: onUnpin) {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(minWidth: IPadLayout.minimumTouchTarget, minHeight: IPadLayout.minimumTouchTarget)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .help("Unpin \(row.name)")
                .accessibilityLabel("Unpin \(row.name)")
            }
        }
        #if os(macOS)
        .onHover { hovered = $0 }
        #endif
        .contextMenu {
            Button("Copy Value") { copyToPasteboard(row.value) }
            if let expr = row.evaluateName, !expr.isEmpty {
                Button("Copy Expression") { copyToPasteboard(expr) }
            }
            if let onExpand {
                Divider()
                Button("Open in Modal") { onExpand() }
            }
            if canFocus {
                Button("Focus \(row.name)") { focus() }
            }
            if let onUnpin {
                Divider()
                Button("Unpin \(row.name)", role: .destructive) { onUnpin() }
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
