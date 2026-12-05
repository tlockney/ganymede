#if os(macOS)
import SwiftUI

/// Slim Mac status bar under the workspace (#882): save state on the
/// left, kernel version and memory on the right. Non-notebook windows
/// keep the bar's height empty when shown so switching tabs or opening a
/// notebook doesn't move the page vertically.
struct StatusBar: View {
    static let height: CGFloat = 26

    var active: Bool
    var content: StatusBarContent
    var page: PageModel?
    @State private var watcher = PageMemoryWatcher()

    private var saveStyle: AnyShapeStyle {
        content.saveNeedsAttention
            ? AnyShapeStyle(Color.red)
            : AnyShapeStyle(ThemeColor(.statusBarText))
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(active ? 1 : 0)
            HStack(spacing: 12) {
                if active {
                    if let save = content.save {
                        Text(save)
                            .foregroundStyle(saveStyle)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help("Notebook save state")
                            .accessibilityIdentifier("status-bar-save")
                    }
                    Spacer(minLength: 12)
                    if let version = content.version {
                        Text(version)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help("Kernel version")
                            .accessibilityIdentifier("status-bar-version")
                    }
                    if let memory = content.memory {
                        Text(memory)
                            .monospacedDigit()
                            .lineLimit(1)
                            .help("Kernel memory")
                            .accessibilityIdentifier("status-bar-memory")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(ThemeColor(.statusBarText))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: Self.height)
        .background(ThemeColor(.windowBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("status-bar")
        .accessibilityHidden(!active)
        .onAppear { watcher.update(page: page, visible: active) }
        .onChange(of: active) { _, active in watcher.update(page: page, visible: active) }
        .onChange(of: page.map(ObjectIdentifier.init)) { _, _ in
            watcher.update(page: page, visible: active)
        }
        .onDisappear { watcher.update(page: nil, visible: false) }
    }
}

/// View › Show/Hide Status Bar (⌘/), remembered across launches (#882).
struct StatusBarCommands: View {
    @AppStorage(StatusBarContent.shownKey, store: UITestHarness.defaults) private var shown = true
    @AppStorage(ZenMode.hidesStatusBarKey, store: UITestHarness.defaults) private var zenHidesStatusBar = true
    @FocusedValue(\.zenToggles) private var zenToggles

    var body: some View {
        Button(StatusBarContent.menuTitle(shown: shown)) {
            shown.toggle()
        }
        .userMenuKey("menu:status-bar", fixed: AppMenuShortcut.statusBar)
        // Zen mode with the setting on hides the bar whatever this says, so
        // the item would change nothing visible (#1173).
        .disabled(zenToggles?.zen == true && zenHidesStatusBar)
    }
}
#endif
