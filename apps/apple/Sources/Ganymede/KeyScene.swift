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

    private static var keyProbe: KeySceneProbeView? {
        let live = probes.allObjects.filter { $0.window != nil }
        return live.first { $0.window?.isKeyWindow == true } ?? (live.count == 1 ? live.first : nil)
    }
}

/// A view with no size or input that tells `KeyScene` which window its scene
/// is in, and holds the scene's values for it.
final class KeySceneProbeView: UIView {
    var zen: ZenToggles?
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
    /// The scene's active page, which it publishes as its focused page.
    var page: PageModel?

    func makeUIView(context: Context) -> KeySceneProbeView {
        KeySceneProbeView(frame: .zero)
    }

    func updateUIView(_ view: KeySceneProbeView, context: Context) {
        view.zen = zen
        view.page = page
    }
}
#endif
