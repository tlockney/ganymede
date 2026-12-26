#if os(iOS)
import SwiftUI
import UIKit

/// The iPad sidebar's top chrome (#914): Ganymede app mark + wordmark over a
/// touch-sized capsule navigator control (`>= 44pt` tall) with `⌘1`–`⌘7`
/// shortcuts (Find on `⌘2`, with `⌘4` also opening Find).
struct IPadSidebarHeader: View {
    let tabs: [NavigatorTab]
    let shownTab: NavigatorTab
    let runningCount: Int
    let select: (NavigatorTab) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                IPadAppMark()
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                Text("Ganymede")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(SidebarBrand())
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("ipad-sidebar-title")

            capsule
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
        .background(ThemeColor(.sidebarTint))
        .overlay(alignment: .bottom) {
            Divider().opacity(0.45)
        }
    }

    private var capsule: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { item in
                Button {
                    select(item)
                } label: {
                    segment(item)
                }
                .buttonStyle(.plain)
                .contentShape(Capsule())
                .foregroundStyle(shownTab == item ? AnyShapeStyle(SidebarInk()) : AnyShapeStyle(SidebarCaption()))
                .accessibilityLabel(item.title)
                .accessibilityValue(item == .running ? NavigatorTab.runningValue(runningCount) : "")
                .accessibilityIdentifier("sidebar-tab-\(item.rawValue)")
                .accessibilityAddTraits(shownTab == item ? .isSelected : [])
                .keyboardShortcut(item.shortcut, modifiers: .command)
                .hoverEffect()
                .overlay(alignment: .topTrailing) {
                    if item == .running, runningCount > 0 {
                        Text("\(runningCount)")
                            .font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(ThemeColor(.accentFill)))
                            .foregroundStyle(ThemeColor(.onAccent))
                            .offset(x: 2, y: -2)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .padding(4)
        .frame(minHeight: IPadLayout.minimumTouchTarget)
        .background(
            ZStack {
                Capsule().fill(
                    colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05)
                )
                Capsule().strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.10),
                    lineWidth: 0.5
                )
            }
            .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private func segment(_ item: NavigatorTab) -> some View {
        if shownTab == item {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    Image(systemName: item.symbol)
                        .symbolVariant(.fill)
                    Text(item.title)
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: item.symbol)
                    .symbolVariant(.fill)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(
                Capsule().fill(
                    colorScheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.88)
                )
            )
            .contentShape(Capsule())
        } else {
            Image(systemName: item.symbol)
                .font(.subheadline)
                .frame(minWidth: 30, minHeight: 36)
                .contentShape(Capsule())
        }
    }
}

/// Ganymede's app icon mark for the iPad sidebar header: loads the bundled
/// 192px icon from `web/icons/icon-192.png` (or `CFBundleIcons`), falling back
/// to a vector emblem using the app icon palette.
private struct IPadAppMark: View {
    private static let cachedImage: UIImage? = {
        if let url = Bundle.main.url(forResource: "icon-192", withExtension: "png", subdirectory: "web/icons"),
           let image = UIImage(contentsOfFile: url.path) {
            return image
        }
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let last = files.last,
           let image = UIImage(named: last) {
            return image
        }
        return nil
    }()

    var body: some View {
        if let image = Self.cachedImage {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0x2b / 255, green: 0x3a / 255, blue: 0x67 / 255),
                                Color(red: 0x0d / 255, green: 0x12 / 255, blue: 0x26 / 255),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Circle()
                    .fill(Color(red: 0xf4 / 255, green: 0xe9 / 255, blue: 0xd8 / 255))
                    .frame(width: 11, height: 11)
                Ellipse()
                    .stroke(ThemeColor(.accentFill), lineWidth: 1.5)
                    .frame(width: 20, height: 7)
                    .rotationEffect(.degrees(-22))
            }
        }
    }
}
#endif
