#if os(iOS)
import WebKit

// Its own file so targets that compile `APIReference.swift` without
// `IPadTabHost.swift`, such as GanymedeTests-iOS, still have it.
extension WKWebView {
    /// Takes the web view and its page out of the accessibility tree, or
    /// puts them back (#1227). A tab the iPad isn't showing keeps its live
    /// web view in `IPadTabHost`'s `ZStack`, and `.accessibilityHidden` there
    /// doesn't reach it: SwiftUI's accessibility node for the representable
    /// hands out the `WKWebView` itself. Neither does
    /// `accessibilityElementsHidden`, on the web view (it reads back false),
    /// its scroll view or its host. An empty `accessibilityElements` does:
    /// the web view then has no children, page and lent kernel page alike.
    /// Nil, when shown again, gives back WebKit's own.
    func hidesFromAccessibility(_ hidden: Bool) {
        if hidden {
            if accessibilityElements?.isEmpty != true { accessibilityElements = [] }
        } else if accessibilityElements?.isEmpty == true {
            accessibilityElements = nil
        }
    }
}
#endif
