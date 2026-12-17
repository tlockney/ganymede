#if os(iOS)
import SwiftUI
import UIKit

/// The key scene's menu values, for an iPad menu item whose scene's focused
/// value hasn't reached the menus (#1219, #1348). After a first launch the
/// scene's focused values can stay nil in the menus while its window is key,
/// so an item that reads only its `@FocusedValue` does nothing, and one
/// disabled for a nil value stays disabled: SwiftUI doesn't rebuild the iPad
/// menu on every focused-value change. Items read their focused value first
/// and this when it is nil.
@MainActor
enum KeyScene {
    /// The probes of the scenes on screen, one for each iPad scene root.
    private static let probes = NSHashTable<KeySceneProbeView>.weakObjects()

    fileprivate static func add(_ probe: KeySceneProbeView) { probes.add(probe) }
    fileprivate static func remove(_ probe: KeySceneProbeView) { probes.remove(probe) }

    /// The Zen mode and toolbar toggles of the scene whose window is key, or
    /// of the only scene there is when none is key.
    static var zenToggles: ZenToggles? { keyProbe?.zen }

    /// The page a page menu command acts on: the focused one, else the key
    /// scene's active page (nil on a blank tab, whose scene has no page),
    /// else, with no iPad scene to ask (the iPhone), the key window's page.
    /// A background iPad tab's web view is in the key window too, so the
    /// scene's own answer comes before `PageModel.keyWindowPage`.
    static func page(focused: PageModel?) -> PageModel? {
        if let focused { return focused }
        if let probe = keyProbe { return probe.page }
        return PageModel.keyWindowPage
    }

    /// The tab commands a tab menu command runs: the focused ones, else the
    /// key scene's (nil with no iPad scene to ask, the iPhone, which has no
    /// tabs). New Tab, Close Tab and tab cycling use this when pressed
    /// (#1456), so Close Tab stays in the menu and holds ⌘W while the focused
    /// value is nil.
    ///
    /// Unlike `keyProbe` (Zen and page commands), this never stands in the
    /// lone probe for a key window that has none: an iPad Terminal or Editor
    /// `WindowGroup` scene has no probe, and ⌘T, ⌘W or ⌃Tab there must not
    /// act on the main scene's tabs (#1456 review). The scene whose window is
    /// key answers; the only live probe answers only when no window of the
    /// app is key at all.
    static func tabCommands(focused: IPadTabCommands?) -> IPadTabCommands? {
        if let focused { return focused }
        let live = probes.allObjects.filter { $0.window != nil }
        if let key = live.first(where: { $0.window?.isKeyWindow == true }) { return key.tabs }
        let anyWindowKey = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { $0.windows.contains { $0.isKeyWindow } }
        if !anyWindowKey, live.count == 1 { return live.first?.tabs }
        return nil
    }

    private static var keyProbe: KeySceneProbeView? {
        let live = probes.allObjects.filter { $0.window != nil }
        return live.first { $0.window?.isKeyWindow == true } ?? (live.count == 1 ? live.first : nil)
    }
}

/// A view with no size or input that tells `KeyScene` which window its scene
/// is in, and holds the scene's values for it.
final class KeySceneProbeView: UIView {
    var zen: ZenToggles?
    var tabs: IPadTabCommands?
    weak var page: PageModel?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            KeyScene.add(self)
        } else {
            KeyScene.remove(self)
        }
    }
}

/// Puts a `KeySceneProbeView` in the scene, with the scene's current values.
struct KeySceneProbe: UIViewRepresentable {
    var zen: ZenToggles
    /// The scene's tab commands, which it publishes as its focused value
    /// (#1456). Their closures read live state; `canClose` and `canCycle`
    /// are as of the scene's last update.
    var tabs: IPadTabCommands?
    /// The scene's active page, which it publishes as its focused page.
    var page: PageModel?

    func makeUIView(context: Context) -> KeySceneProbeView {
        KeySceneProbeView(frame: .zero)
    }

    func updateUIView(_ view: KeySceneProbeView, context: Context) {
        view.zen = zen
        view.tabs = tabs
        view.page = page
    }
}
#endif
