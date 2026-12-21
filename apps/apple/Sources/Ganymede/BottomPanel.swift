#if os(macOS)
import AppKit
import SwiftTerm
import SwiftUI

/// A notebook window's bottom panel (#248): the notebook kernel's log and
/// terminals as tabs under the notebook, resized from its top edge. Every terminal stays in the view
/// tree while the panel is hidden or another tab is selected, so its shell
/// keeps running; closing a tab ends it.
struct BottomPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    var panel: PanelController
    /// What a new terminal in the panel runs on (#858): a shell on this Mac,
    /// in the window's folder, or on the machine the window shows. Nil for a
    /// window with none to start, whose panel offers the remotes' only.
    let newTerminal: TerminalTarget?
    /// The height of the area the notebook and panel share, for the limit
    /// on how tall the panel gets.
    let available: Double
    /// The open notebook's kernel, for the Kernel Log tab; nil with none.
    let kernelID: String?
    /// The server the page uses, which keeps the kernel's log.
    let server: ServerEndpoint?
    /// Whether the panel has the Kernel Log tab (#858): this device's window
    /// only. A machine's kernel runs on the machine, and this Mac's server
    /// keeps no log of it, so a machine's panel has no tab to ask it with.
    let kernelLog: Bool
    /// Whether the panel is visually shown on screen (false when hidden on a
    /// `.terminal` tab without mutating `panel.isShown`, #904).
    var shown = true
    /// It fills the window (#250): as tall as the area, not resizable.
    var fills = false
    /// Its fill control: fills the window, or restores the layout.
    var toggleFill: () -> Void = {}
    /// Optional in-window move-to-tab handler when custom tabs are enabled (#904).
    var onMoveToTab: ((TerminalRequest) -> Void)?
    /// Titles the shells set, by terminal.
    @State private var titles: [PanelTerminal.ID: String] = [:]
    /// The height when a drag of the top edge began.
    @State private var dragStart: Double?

    /// Whether the Kernel Log is on show: only where the panel has it.
    private var showsLog: Bool { kernelLog && panel.showsLog }

    var body: some View {
        VStack(spacing: 0) {
            if shown {
                ResizeEdge()
                    .allowsHitTesting(!fills)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                // From the height drawn, which a shorter window may clamp.
                                let start = dragStart ?? PanelController.clamp(panel.height, available: available)
                                dragStart = start
                                panel.resize(to: start - drag.translation.height, available: available)
                                NSCursor.resizeUpDown.set()
                            }
                            .onEnded { _ in dragStart = nil }
                    )
                header
                Divider()
            }
            ZStack {
                if shown && kernelLog {
                    KernelLogView(
                        kernelID: kernelID,
                        server: server,
                        active: shown && panel.isShown && showsLog
                    )
                        .opacity(showsLog ? 1 : 0)
                        .allowsHitTesting(showsLog)
                        .accessibilityHidden(!showsLog)
                }
                ForEach(panel.terminals) { terminal in
                    let selected = terminal.id == panel.selection && !showsLog
                    TerminalWindow(
                        target: terminal.target,
                        inPanel: true,
                        onTitle: { titles[terminal.id] = $0.isEmpty ? nil : $0 },
                        // Only the terminal on show has the keyboard, so keys
                        // never go to a hidden shell; a new one gets it.
                        focused: selected && shown && panel.isShown,
                        handoff: terminal.id,
                        reveal: {
                            panel.select(terminal.id)
                            panel.isShown = true
                        },
                        shutDown: { close(terminal.id) },
                        ownWindow: false
                    )
                        .opacity(selected ? 1 : 0)
                        .allowsHitTesting(selected)
                        .accessibilityHidden(!selected)
                }
                if shown && panel.terminals.isEmpty && !showsLog {
                    VStack(spacing: 8) {
                        Text("No terminals").foregroundStyle(.secondary)
                        Button("New Terminal") {
                            if let newTerminal { panel.add(newTerminal) }
                        }
                        .disabled(newTerminal == nil)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: shown ? .infinity : 0)
        }
        // Kept within the window as it gets shorter; the stored height
        // comes back when it grows. Collapse to 0 when hidden so the header
        // and placeholder don't protrude into the status bar (#919).
        .frame(height: shown ? (fills ? nil : CGFloat(PanelController.clamp(panel.height, available: available))) : 0)
        .frame(maxHeight: shown ? (fills ? .infinity : nil) : 0)
        .clipped()
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: shown ? .contain : .ignore)
        .accessibilityIdentifier(shown ? "bottom-panel" : "")
        .accessibilityHidden(!shown)
    }

    private var header: some View {
        HStack(spacing: 2) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    if kernelLog {
                        PanelTab(
                            title: "Kernel Log",
                            systemImage: "doc.plaintext",
                            selected: showsLog,
                            select: { panel.showLog() },
                            close: nil
                        )
                        .accessibilityIdentifier("bottom-panel-tab-kernel-log")
                    }
                    ForEach(panel.terminals) { terminal in
                        PanelTab(
                            title: titles[terminal.id] ?? model.title(for: terminal.target),
                            systemImage: "terminal",
                            selected: terminal.id == panel.selection && !showsLog,
                            select: { panel.select(terminal.id) },
                            close: { close(terminal.id) },
                            moveToTab: { moveToTab(terminal) }
                        )
                    }
                }
                .padding(.horizontal, 6)
            }
            NewTerminalMenu(model: model, newTerminal: newTerminal) { panel.add($0) }
                .accessibilityIdentifier("bottom-panel-new-terminal")
            FillButton(fills: fills, area: "panel", action: toggleFill)
            Button {
                panel.isShown = false
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Hide the panel")
            .accessibilityIdentifier("bottom-panel-hide")
            .help("Hide the panel (⌃`)")
            .padding(.trailing, 8)
        }
        .frame(height: 28)
    }

    /// Moves `terminal` out of the panel into a tab of its own (#248),
    /// shell and screen with it, once its view has left the panel.
    private func moveToTab(_ terminal: PanelTerminal) {
        let request = TerminalRequest(id: terminal.id, target: terminal.target)
        let openWindow = openWindow
        let onMoveToTab = onMoveToTab
        // Not once its session has ended, or while it is already moving.
        guard TerminalHandoff.shared.move(terminal.id, arrive: {
            if let onMoveToTab {
                onMoveToTab(request)
            } else {
                WorkspaceTabs.openTerminal(request) { openWindow(value: $0) }
            }
        }) else {
            NSSound.beep()
            return
        }
        close(terminal.id)
    }

    private func close(_ id: PanelTerminal.ID) {
        titles[id] = nil
        // The last terminal's view goes away rather than giving up the
        // keyboard, so hand it to the notebook here, if a terminal had it
        // (the click on × came from this, the key window). Otherwise the
        // next selected terminal takes it.
        if panel.terminals.count == 1, !showsLog, let window = NSApp.keyWindow,
           window.firstResponder is TerminalView {
            returnKeyboardToPage(in: window)
        }
        panel.close(id)
    }
}

/// One tab in the panel header: the Kernel Log, or a terminal (with ×).
private struct PanelTab: View {
    let title: String
    let systemImage: String
    let selected: Bool
    let select: () -> Void
    let close: (() -> Void)?
    /// Moves the terminal to a tab of its own (#248).
    var moveToTab: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: select) {
                Label(title, systemImage: systemImage)
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
                    .font(.callout.weight(selected ? .semibold : .regular))
            }
            .buttonStyle(.plain)
            if let close {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .opacity(selected || hovering ? 1 : 0)
                .help("Close Terminal")
                .accessibilityLabel("Close \(title)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(selected ? Color.primary.opacity(0.1) : .clear)
        )
        .onHover { hovering = $0 }
        .contextMenu {
            if let moveToTab {
                Button("Move to Tab", action: moveToTab)
            }
            if let close {
                Button("Close Terminal", action: close)
            }
        }
    }
}

/// The Kernel Log tab: the open notebook kernel's stdout, stderr and the
/// server's lines about its process, followed while the tab is on show.
private struct KernelLogView: View {
    let kernelID: String?
    let server: ServerEndpoint?
    /// On show: only then does it ask the server.
    let active: Bool
    @State private var log = KernelLog()
    @State private var error: String?
    /// The kernel `log` is for.
    @State private var lastKernel: String?
    /// Where the log is scrolled to; it opens at its end.
    @State private var position = ScrollPosition(edge: .bottom)
    /// The end of the log was in view after the last scroll: new lines
    /// scroll it along, as a terminal does. Scrolled up, it stays put.
    @State private var atEnd = true

    var body: some View {
        Group {
            if kernelID == nil || server == nil {
                note("No kernel is running for this notebook.")
            } else if log.status == .unsupported {
                note("This server doesn't keep kernel logs. A newer Ganymede server does.")
            } else if log.status == .unknownKernel {
                note("The server no longer has this kernel's log.")
            } else if log.status == .noProcess {
                note("This kernel runs on a gateway or inside the server, so this server has no log for it.")
            } else if log.lines.isEmpty {
                note(error ?? "No log lines yet.")
            } else {
                lines
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(kernelID ?? "")\n\(server?.base.absoluteString ?? "")\n\(active)") {
            await follow()
        }
    }

    private var lines: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(log.lines) { line in
                    Text(line.text)
                        .foregroundStyle(color(of: line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(line.seq)
                }
            }
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .padding(8)
        }
        .scrollPosition($position)
        .accessibilityIdentifier("kernel-log")
        // Whether the end is in view is decided by scrolling only. New
        // lines grow the content before `log.after` changes, and the error
        // bar's inset shrinks the view: neither moves the offset, so
        // neither stops the log following.
        .onScrollGeometryChange(for: ScrollSpot.self) { geometry in
            ScrollSpot(
                offset: geometry.contentOffset.y,
                atEnd: geometry.visibleRect.maxY >= geometry.contentSize.height - Self.endSlack
            )
        } action: { old, new in
            if new.offset != old.offset { atEnd = new.atEnd }
        }
        // A server that stops answering shouldn't look like a quiet
        // kernel. An inset rather than a bar above the scroll view, so
        // the first lines start below the bar instead of under it.
        .safeAreaInset(edge: .top, spacing: 0) {
            if let error {
                VStack(spacing: 0) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.bar)
                        .accessibilityIdentifier("kernel-log-error")
                    Divider()
                }
            }
        }
        .onChange(of: log.after) {
            if atEnd { position.scrollTo(edge: .bottom) }
        }
    }

    /// How far from the bottom, in points, still counts as at the end.
    private static let endSlack: CGFloat = 16

    /// The scroll offset, and whether the end is in view there.
    private struct ScrollSpot: Equatable {
        var offset: CGFloat
        var atEnd: Bool
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding()
    }

    private func color(of line: KernelLog.Line) -> SwiftUI.Color {
        switch line.source {
        case "stderr": return .red
        case "host": return .secondary
        default: return .primary
        }
    }

    /// Reads new lines every second while on show. A new kernel starts a
    /// new log.
    private func follow() async {
        guard let kernelID, let server else { return }
        if lastKernel != kernelID {
            log = KernelLog()
            error = nil
            lastKernel = kernelID
            atEnd = true
            position = ScrollPosition(edge: .bottom)
        }
        while active, !Task.isCancelled {
            var more = false
            do {
                let request = KernelLog.request(kernel: kernelID, after: log.after, on: server)
                let (data, response) = try await URLSession.shared.data(for: request)
                // A newer task (another kernel) owns the log now.
                if Task.isCancelled { return }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 404 {
                    log.markNotFound(body: data)
                    return
                }
                guard (200..<300).contains(code), let page = KernelLog.Page(json: data) else {
                    throw URLError(.badServerResponse)
                }
                error = nil
                more = log.append(page)
                if log.status == .noProcess { return }
            } catch {
                // A cancelled load throws URLError(.cancelled).
                if Task.isCancelled { return }
                self.error = "Couldn't read the kernel log: \(error.localizedDescription)"
            }
            if !more {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}

/// The panel's + menu: a terminal in the window's folder or on its machine
/// (#858), and one on each remote.
private struct NewTerminalMenu: View {
    var model: AppModel
    /// The window's own terminal; nil when it has none to start.
    let newTerminal: TerminalTarget?
    let add: (TerminalTarget) -> Void

    var body: some View {
        menu
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("New Terminal (⌃⇧`)")
    }

    /// The menu itself. With no terminal to start, it has no `primaryAction`:
    /// a `Menu` that has one takes the click for it, and would do nothing.
    @ViewBuilder private var menu: some View {
        if let newTerminal {
            Menu { items } label: { label } primaryAction: { add(newTerminal) }
        } else {
            Menu { items } label: { label }
        }
    }

    private var label: some View {
        Image(systemName: "plus")
    }

    @ViewBuilder private var items: some View {
        let remotes = model.remotes.filter { $0.hasMachine || $0.ssh != nil }
        Button("New Terminal") {
            if let newTerminal { add(newTerminal) }
        }
        .disabled(newTerminal == nil)
        if !remotes.isEmpty {
            Divider()
            ForEach(remotes) { remote in
                if remote.ssh != nil {
                    Button("\(remote.title) (SSH)") { add(.ssh(remote.id)) }
                }
                if remote.hasMachine {
                    Button("\(remote.title) (Server)") { add(.server(remote.id)) }
                }
            }
        }
    }
}

/// The panel's top edge, dragged to resize it.
private struct ResizeEdge: View {
    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 1)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .onHover { inside in
                // set, not push/pop: an exit can be lost when the panel
                // hides under the pointer, which would leave the stack off.
                if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
            }
            .accessibilityElement()
            .accessibilityLabel("Resize the panel")
            .accessibilityIdentifier("bottom-panel-resize-edge")
    }
}

/// An area's control to fill the window with it, or restore the layout
/// (#250).
struct FillButton: View {
    let fills: Bool
    /// The area, for the help tag: "panel", "inspector".
    let area: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: fills ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        }
        .buttonStyle(.borderless)
        .help(fills ? "Restore the layout (⇧⌘↩)" : "Fill the window with the \(area)")
        .accessibilityLabel(fills ? "Restore Layout" : "Fill Window")
        .accessibilityIdentifier("\(area)-fill-button")
    }
}

/// View › Show/Hide Terminal Panel (⌃`), for the front notebook window.
/// As a menu shortcut it comes before the terminal, so programs in a panel
/// terminal don't get ⌃` (NUL); terminals in a tab of their own still do.
struct PanelCommands: View {
    @FocusedValue(\.panelController) private var panel
    @FocusedValue(\.windowScope) private var scope
    @FocusedValue(\.pageModel) private var page
    var model: AppModel

    var body: some View {
        // What an empty panel starts, as File > New Terminal would (#858).
        let target = scope?.terminalTarget(notebook: page?.state.path, remotes: model.remotes)
        Button(ToolbarMenu.terminalPanelTitle(shown: panel?.isShown == true)) {
            panel?.toggle(startingOn: target)
        }
        .userMenuKey("menu:terminal-panel", fixed: IPadMenuShortcut.terminalPanel)
        .disabled(panel == nil)
    }
}
#endif
