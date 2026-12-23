#if os(iOS)
import UIKit
import WebKit

/// The page's web view on the iPhone and iPad. On the iPad it hands the page
/// the hardware keys WebKit doesn't (#1347), and takes the keyboard when a
/// notebook opens with nothing else holding it (#1217). On the iPhone it does
/// neither (#1457); there it hides the system's form bar while a cell is edited
/// (`hidesFormBar`, ganymede#1241).
final class PageWebView: WKWebView {
    /// The iPad's: whether it hands the page hardware presses
    /// (`pressesBegan`) and takes the keyboard on its own
    /// (`claimKeyboardIfFree`).
    var claimsKeyboard = false

    /// Whether its iPad tab is the selected one (`PageModel.tabSelected`,
    /// which `IPadTabHost` sets; the page sets this when it gets the web
    /// view and when that changes). Other tabs stay in the window at
    /// opacity 0, so a page whose tab was left would keep the keyboard, and
    /// its notebook would take keys typed for the tab on screen. It gives
    /// the keyboard up when its tab is left and takes it again when its tab
    /// comes back, if nothing else has it.
    var isSelectedTab = true {
        didSet {
            guard isSelectedTab != oldValue else { return }
            if isSelectedTab { claimKeyboardSoon() } else { giveUpKeyboard() }
        }
    }

    /// Whether the system's form bar (the arrows and checkmark over the
    /// keyboard) is left out, to make room for code (ganymede#1241).
    var hidesFormBar = false {
        didSet {
            guard hidesFormBar != oldValue else { return }
            Self.firstResponderView(in: self)?.reloadInputViews()
        }
    }

    /// WebKit's content view, which takes the keyboard, answers with its web
    /// view's `inputAccessoryView`, so this covers it.
    override var inputAccessoryView: UIView? {
        hidesFormBar ? nil : super.inputAccessoryView
    }

    /// The view inside `view`, or itself, that is first responder. Found in
    /// the view tree: `currentFirstResponder()` gives the web view when
    /// WebKit's content view has the keyboard, because that view turns down
    /// actions it doesn't know and they go on to the web view, whose own
    /// `reloadInputViews()` does nothing then.
    static func firstResponderView(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for subview in view.subviews {
            if let found = firstResponderView(in: subview) { return found }
        }
        return nil
    }

    /// The first responder when it is this view or one inside it.
    private func firstResponderWithin() -> UIResponder? {
        guard let current = Self.currentFirstResponder() else { return nil }
        if current === self || (current as? UIView)?.isDescendant(of: self) == true { return current }
        return nil
    }

    /// Every hardware press that reaches the web view goes to the page as
    /// well (`HardwareKey`, src/lib/hardware-keys.ts). A press gets here
    /// after UIKit has matched the menus' and scenes' key commands, so ⌥⌘/
    /// and ⌃⌘Z never do, and WebKit's content view passes on what it doesn't
    /// use. The page drops a press it got from WebKit itself or that lands
    /// in a field, where WebKit's text input session has it.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses where claimsKeyboard && isSelectedTab && !Self.isOffScreen(self) {
            guard let key = press.key, let forwarded = Self.hardwareKey(key) else { continue }
            callAsyncJavaScript(
                "window.__ganymedeHardwareKey && window.__ganymedeHardwareKey(key)",
                arguments: ["key": forwarded.dictionary],
                in: nil,
                in: .page,
                completionHandler: nil
            )
        }
        super.pressesBegan(presses, with: event)
    }

    static func hardwareKey(_ key: UIKey) -> HardwareKey? {
        let flags = key.modifierFlags
        return HardwareKey(
            usage: key.keyCode.rawValue,
            characters: key.characters,
            bare: key.charactersIgnoringModifiers,
            shift: flags.contains(.shift),
            alt: flags.contains(.alternate),
            ctrl: flags.contains(.control),
            meta: flags.contains(.command)
        )
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        claimKeyboardSoon()
    }

    override var isHidden: Bool {
        didSet { if !isHidden, oldValue { claimKeyboardSoon() } }
    }

    /// After this turn of the run loop: SwiftUI may still be placing views.
    func claimKeyboardSoon() {
        guard claimsKeyboard else { return }
        DispatchQueue.main.async { [weak self] in self?.claimKeyboardIfFree() }
    }

    /// Makes the web view first responder when it is on screen in the key
    /// window and that window's keyboard has nowhere else to go: no first
    /// responder (as after a launch or a notebook opening, when presses
    /// reached neither the page nor anything else), or one that is off
    /// screen (another tab's page). Never takes it from a sidebar field, a
    /// terminal or another view on screen.
    func claimKeyboardIfFree() {
        guard claimsKeyboard, isSelectedTab, let window, window.isKeyWindow, !Self.isOffScreen(self) else { return }
        if let current = Self.currentFirstResponder() {
            guard current !== self else { return }
            // WebKit's content view is inside the web view.
            if let view = current as? UIView, view.isDescendant(of: self) { return }
            guard let view = current as? UIView, Self.isOffScreen(view) else { return }
        }
        _ = becomeFirstResponder()
    }

    /// Resigns the keyboard when it or WebKit's content view inside it has it.
    func giveUpKeyboard() {
        _ = firstResponderWithin()?.resignFirstResponder()
    }

    /// Hidden, transparent, or out of a window, itself or a superview.
    static func isOffScreen(_ view: UIView) -> Bool {
        guard view.window != nil else { return true }
        var next: UIView? = view
        while let current = next {
            if current.isHidden || current.alpha < 0.01 { return true }
            next = current.superview
        }
        return false
    }

    private static weak var found: UIResponder?

    /// The key window's first responder: an action sent to nil goes to it.
    static func currentFirstResponder() -> UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.ganymedeReportFirstResponder), to: nil, from: nil, for: nil)
        defer { found = nil }
        return found
    }

    fileprivate static func report(_ responder: UIResponder) {
        found = responder
    }
}

extension UIResponder {
    @objc fileprivate func ganymedeReportFirstResponder() {
        PageWebView.report(self)
    }
}
#endif
