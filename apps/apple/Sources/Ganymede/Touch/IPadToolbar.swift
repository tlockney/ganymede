#if os(iOS)
import SwiftUI

/// The redesigned iPad navigation bar (#914, matching `E-Touch.png` and
/// `E-Touch2.png` left):
/// - Full width (`>= 600pt`): display title (`TitleText`) + kernel chip
///   (`dot · language · runs on`), `Notebook | Journal`, orange Run capsule
///   (Run + Run menu + Interrupt), Share, and More (`⋯`) holding notebook and
///   workspace actions.
/// - Narrow Split View (`< 600pt`): display title + compact kernel status dot
///   (VoiceOver still reads full label; Run sits inside its menu),
///   `Notebook | Journal`, and More (`⋯`) with Share + workspace actions.
struct IPadRedesignedToolbar: ToolbarContent {
    let width: CGFloat
    let title: String
    let header: HeaderStatus?
    let machineName: String?
    var page: PageModel
    var activeEditor: EditorDocument? = nil
    var place: Place
    var model: AppModel
    var newTerminal: TerminalTarget?
    var panelShown: Bool
    var mainFills: Bool
    var inspectorShown: Bool
    var onRename: () -> Void
    var onOpenTerminal: (TerminalRequest) -> Void
    var onTogglePanel: () -> Void
    var onToggleMainFill: () -> Void
    var onToggleInspector: () -> Void
    var onCloseTab: (() -> Void)? = nil
    var onOpenSettings: () -> Void
    var onOpenFolder: () -> Void
    /// False on the reference tab (`IPadTabStore.showsNotebookControls`):
    /// it has no notebook, so the Run pill, Share, trust and access
    /// buttons, journal picker, inspector toggle and the More menu's
    /// notebook items stay off. The title and the More menu's Close Tab
    /// and workspace actions stay.
    var showsNotebookControls = true

    private var isCompact: Bool { IPadLayout.isNarrowSplitView(width: width) }
    private var isEditorActive: Bool { activeEditor != nil }

    /// The notebook-only items that show now (#1337), as a value a unit
    /// test checks.
    private var notebookItems: IPadToolbarNotebookItems {
        IPadToolbarNotebookItems(
            showsNotebookControls: showsNotebookControls,
            isCompact: isCompact,
            isEditorActive: isEditorActive,
            trusted: page.state.trusted,
            accessWanted: page.state.accessWanted,
            showsJournalPicker: page.state.showsJournalPicker,
            hasNotebook: page.state.hasNotebook
        )
    }

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            titleStack
                .fixedSize(horizontal: true, vertical: false)
        }
        .sharedBackgroundVisibility(.hidden)

        if !isEditorActive, let header {
            ToolbarItem(placement: .topBarLeading) {
                IPadKernelChipMenu(
                    header: header,
                    page: page,
                    place: place,
                    compact: isCompact
                )
                .fixedSize()
            }
            .sharedBackgroundVisibility(.hidden)
        }

        // Keeps the centered system title slot clear so the leading display
        // title is not duplicated while `.navigationTitle(title)` stays set
        // for the window switcher and VoiceOver.
        ToolbarItem(placement: .principal) {
            Color.clear
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }

        if let editor = activeEditor {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Save") { Task { await editor.save() } }
                    .disabled(!editor.dirty)
                    .accessibilityIdentifier("editor-save-button")
                moreMenu
            }
        } else {
            if notebookItems.trust {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { page.run("trust") } label: {
                        Label("Trust Notebook", systemImage: "checkmark.shield")
                    }
                    .accessibilityIdentifier("trust-button")
                }
            }
            if notebookItems.access, let wanted = page.state.accessWanted {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { page.run("notebook-access") } label: {
                        Label("Notebook Access", systemImage: "lock.shield")
                    }
                    .accessibilityHint("Asks for \(wanted.joined(separator: ", "))")
                    .accessibilityIdentifier("access-button")
                }
            }
            // The first condition stays spelled out: a source scan looks for it.
            if page.state.showsJournalPicker, notebookItems.journalPicker {
                ToolbarItem(placement: .topBarTrailing) {
                    JournalViewPicker(page: page)
                        .fixedSize()
                }
            }
            if showsNotebookControls, IPadLayout.showsStandaloneRunPill(width: width) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if page.state.editsCells { page.run("run") }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "play.fill")
                            Text("Run")
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ThemeColor(.onAccent))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(ThemeColor(.accentFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel("Run Cell")
                    .accessibilityIdentifier("run-button")
                    .disabled(!page.state.hasNotebook)
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        RunMenuItems(page: page)
                    } label: {
                        Label("Run Cell Menu", systemImage: "chevron.down")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("Run Cell Menu")
                    .accessibilityIdentifier("run-menu")
                    .disabled(!page.state.hasNotebook)

                    Button {
                        page.run("interrupt")
                    } label: {
                        Label("Interrupt", systemImage: "stop.fill")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("Interrupt")
                    .accessibilityIdentifier("interrupt-button")
                    .disabled(!page.state.isBusy)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if showsNotebookControls, IPadLayout.showsStandaloneShareButton(width: width) {
                    shareMenu
                }
                moreMenu
                if showsNotebookControls, page.state.hasNotebook {
                    inspectorToggle
                }
            }
        }
    }

    /// Trailing inspector toggle (#276), shown only while a notebook is open.
    private var inspectorToggle: some View {
        Button(action: onToggleInspector) {
            Label(
                inspectorShown ? "Hide Inspector" : "Show Inspector",
                systemImage: "sidebar.trailing"
            )
        }
        .labelStyle(.iconOnly)
        .accessibilityLabel(inspectorShown ? "Hide Inspector" : "Show Inspector")
        .accessibilityValue(inspectorShown ? "Shown" : "Hidden")
        .accessibilityIdentifier("inspector-toggle")
    }

    private var titleStack: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.headline.weight(.semibold))
                .foregroundStyle((isEditorActive || page.state.hasNotebook) ? AnyShapeStyle(ThemeColor(.titleText)) : AnyShapeStyle(Color.primary))
                .lineLimit(1)
                .truncationMode(.tail)
            if let editor = activeEditor {
                if !isCompact, editor.dirty {
                    Text("Edited")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !isCompact, let machineName, !machineName.isEmpty {
                    Text("on \(machineName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if !isCompact, let note = header?.saveNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(header?.saveNeedsAttention == true ? Color.red : Color.secondary)
                    .lineLimit(1)
            } else if header == nil, let machineName, !machineName.isEmpty {
                Text("on \(machineName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: isCompact ? 170 : 240, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("notebook-title")
    }

    private var shareMenu: some View {
        Menu {
            shareItems
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .accessibilityIdentifier("share-menu")
        .disabled(!page.state.hasNotebook)
    }

    @ViewBuilder
    private var shareItems: some View {
        Button { page.run("download") } label: { Label("Download", systemImage: "arrow.down.doc") }
        Menu {
            Button("Markdown") { page.run("export", arg: "markdown") }
            Button("Script") { page.run("export", arg: "script") }
        } label: {
            Label("Export As", systemImage: "square.and.arrow.up.on.square")
        }
        .disabled(page.state.publish != true)
        Button { page.run("publish") } label: {
            Label("Publish as Web Page…", systemImage: "globe")
        }
        .disabled(page.state.publish != true)
    }

    /// Fixed-order More menu preserving every existing notebook action and
    /// every existing iPad workspace action (Terminals, Terminal Panel, Fill
    /// Screen, Open Folder, Settings). Always enabled so workspace actions
    /// remain reachable even with no notebook open.
    private var moreMenu: some View {
        Menu {
            if !isEditorActive, showsNotebookControls, page.state.hasNotebook {
                editItems
                Divider()
                Button { page.run("shutdown-others") } label: {
                    Label("Shut Down Other Kernels", systemImage: "power")
                }
                .disabled(page.state.otherSessions.isEmpty)
                Divider()
                fileItems
                Divider()
            } else if let onCloseTab {
                Button(role: .destructive, action: onCloseTab) {
                    Label("Close Tab", systemImage: "xmark")
                }
                Divider()
            }
            workspaceItems
            Divider()
            if notebookItems.keyboardShortcuts {
                Button { page.run("show-shortcuts") } label: {
                    Label("Keyboard Shortcuts", systemImage: "keyboard")
                }
            }
            Button(action: onOpenSettings) {
                Label("Settings", systemImage: "gearshape")
            }
            .accessibilityIdentifier("more-settings-button")
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("more-menu")
    }

    @ViewBuilder
    private var editItems: some View {
        Button { page.run("toggle-journal") } label: {
            Label(page.state.journalToggleTitle, systemImage: page.state.journalToggleSymbol)
        }
        Button { page.run("insert-code") } label: {
            Label("Insert Code Cell", systemImage: "plus.rectangle")
        }
        .disabled(!page.state.editsCells)
        Button { page.run("insert-markdown") } label: {
            Label("Insert Markdown Cell", systemImage: "text.badge.plus")
        }
        .disabled(!page.state.editsCells)
        Picker("Cell Type", selection: cellType) {
            Text("Code").tag("code")
            Text("Markdown").tag("markdown")
            Text("Raw").tag("raw")
        }
        .disabled(!page.state.editsCells)
    }

    @ViewBuilder
    private var fileItems: some View {
        Button { page.run("save") } label: {
            Label("Save", systemImage: "square.and.arrow.down")
        }
        .disabled(!page.state.canSave)
        Button(action: onRename) {
            Label("Rename…", systemImage: "pencil")
        }
        if isCompact {
            Menu {
                shareItems
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
        Button { page.run("trust") } label: {
            Label("Trust Notebook", systemImage: "checkmark.shield")
        }
        .disabled(page.state.trusted)
        Button { page.run("notebook-access") } label: {
            Label("Notebook Access…", systemImage: "lock.shield")
        }
        .disabled(page.state.hostGrants != true)
        if let onCloseTab {
            Divider()
            Button(role: .destructive, action: onCloseTab) {
                Label("Close Tab", systemImage: "xmark")
            }
        }
    }

    @ViewBuilder
    private var workspaceItems: some View {
        let remotes = model.remotes.filter { $0.hasMachine || $0.ssh != nil }
        Menu {
            if let newTerminal {
                Button("New Terminal") { onOpenTerminal(TerminalRequest(target: newTerminal)) }
            }
            if newTerminal != nil, !remotes.isEmpty { Divider() }
            ForEach(remotes) { remote in
                if remote.ssh != nil {
                    Button("\(remote.title) (SSH)") {
                        onOpenTerminal(TerminalRequest(target: .ssh(remote.id)))
                    }
                }
                if remote.hasMachine {
                    Button("\(remote.title) (Server)") {
                        onOpenTerminal(TerminalRequest(target: .server(remote.id)))
                    }
                }
            }
        } label: {
            Label("Terminals", systemImage: "terminal")
        }
        .disabled(newTerminal == nil && remotes.isEmpty)

        Button(action: onTogglePanel) {
            Label(
                panelShown ? "Hide Terminal Panel" : "Show Terminal Panel",
                systemImage: "rectangle.bottomthird.inset.filled"
            )
        }
        .accessibilityIdentifier("panel-toggle-button")
        Button(action: onToggleMainFill) {
            Label(
                mainFills ? "Restore" : "Fill the Screen",
                systemImage: mainFills
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right"
            )
        }
        if place.isThisDevice {
            Button(action: onOpenFolder) {
                Label("Add Folder…", systemImage: "folder.badge.plus")
            }
        }
    }

    private var cellType: Binding<String> {
        Binding(
            get: { page.state.cellType ?? "code" },
            set: { page.run("cell-type", arg: $0) }
        )
    }
}

/// The iPad kernel chip (`dot · language · runs on`, or status dot alone
/// below `600pt` wide) opening the notebook's file/kernel status menu, with
/// Run actions folded into the menu in narrow Split View (`E-Touch2.png`).
struct IPadKernelChipMenu: View {
    let header: HeaderStatus
    var page: PageModel
    var place: Place = .thisDevice
    var compact = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Menu {
            if compact {
                runSection
            }
            fileSection
            kernelSection
        } label: {
            chipLabel
        }
        .accessibilityLabel(header.full)
        .accessibilityValue(header.dotLabel)
        .accessibilityIdentifier("kernel-chip")
        .accessibilityHint(compact ? "Runs cells and shows the file and the kernel" : "Shows the file and the kernel")
    }

    private var runSection: some View {
        Section("Run") {
            Button {
                if page.state.editsCells { page.run("run") }
            } label: {
                Label("Run Cell", systemImage: "play.fill")
            }
            .disabled(!page.state.editsCells)
            Button {
                page.run("interrupt")
            } label: {
                Label("Interrupt", systemImage: "stop.fill")
            }
            .disabled(!page.state.isBusy)
            RunMenuItems(page: page)
        }
    }

    @ViewBuilder
    private var fileSection: some View {
        if let path = page.state.path {
            Section("File") {
                Text(path)
                Text(header.save)
                if let detail = header.saveDetail {
                    Text(detail)
                }
                if let action = header.saveMenuAction {
                    Button(action.title) {
                        page.run(action.command)
                    }
                    .disabled(action.isDisabled)
                }
            }
        }
    }

    private var kernelSection: some View {
        Section("Kernel") {
            if let version = page.state.kernelVersionLine {
                Text(version)
            }
            ForEach(page.state.kernels, id: \.name) { kernel in
                Button {
                    page.run("change-kernel", arg: kernel.name)
                } label: {
                    if kernel.name == page.state.kernel {
                        Label(kernel.pickerName, systemImage: "checkmark")
                    } else {
                        Text(kernel.pickerName)
                    }
                }
                .accessibilityLabel(kernel.pickerLabel)
            }
            if let line = page.state.notAnswering(machine: machine) {
                Text(line).font(.caption).foregroundStyle(.secondary)
            }
            if place.allows(.kernelLocation), AppModel.shared.kernelLocations.hasRemotes {
                KernelLocationPicker(running: page.state.sessions.count)
                    .pickerStyle(.inline)
            }
        }
    }

    @ViewBuilder
    private var chipLabel: some View {
        if compact {
            statusMark
                .frame(width: 32, height: 32)
                .background(chipBackground)
                .overlay(chipStroke)
        } else {
            HStack(spacing: 6) {
                statusMark
                Text(IPadLayout.kernelChipText(for: header))
                    .font(.subheadline)
                    .foregroundStyle(header.needsAttention ? Color.red : Color.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(chipBackground)
            .overlay(chipStroke)
        }
    }

    private var chipBackground: some View {
        Capsule().fill(
            colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
        )
    }

    private var chipStroke: some View {
        Capsule().strokeBorder(
            header.needsAttention
                ? Color.red.opacity(0.45)
                : (colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)),
            lineWidth: 0.5
        )
    }

    private var statusMark: some View {
        Group {
            switch header.chipKind {
            case .working:
                ProgressView()
                    .controlSize(.mini)
            case .missing:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.red)
            case .idle:
                Circle()
                    .fill(ThemeColor(.ready))
                    .frame(width: 7, height: 7)
            case .stopped:
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 7, height: 7)
            }
        }
        .frame(width: 12, height: 12)
        .accessibilityHidden(true)
    }

    private var machine: String? { place.machineID.flatMap(AppModel.shared.machineName(_:)) }
}

/// Touch-friendly accented Run capsule group (`E-Touch.png` left): filled
/// `▶ Run` button (`AccentFill` / `OnAccent`), Run menu chevron, and Interrupt
/// stop button joined in one capsule.
struct IPadRunCapsule: View {
    var page: PageModel

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            Button {
                if page.state.editsCells { page.run("run") }
            } label: {
                Label("Run", systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ThemeColor(.onAccent))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(ThemeColor(.accentFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Run Cell")
            .accessibilityIdentifier("run-button")
            .disabled(!page.state.hasNotebook)

            Menu {
                RunMenuItems(page: page)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(page.state.hasNotebook ? Color.primary : Color.secondary)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Run Cell Menu")
            .accessibilityIdentifier("run-menu")
            .disabled(!page.state.hasNotebook)

            Divider()
                .frame(height: 16)

            Button {
                page.run("interrupt")
            } label: {
                Image(systemName: "stop.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(page.state.isBusy ? Color.primary : Color.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Interrupt")
            .accessibilityIdentifier("interrupt-button")
            .disabled(!page.state.isBusy)
        }
        .padding(.leading, 3)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
        .background(
            Capsule().fill(
                colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
            )
        )
        .overlay(
            Capsule().strokeBorder(
                colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12),
                lineWidth: 0.5
            )
        )
    }
}
#endif
