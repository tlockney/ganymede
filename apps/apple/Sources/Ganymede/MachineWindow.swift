import SwiftUI

/// The place switcher (#701): the current place's name with a dot for
/// reachable or offline, and a menu of the places to open. Opening one
/// shows its window; the caller decides how. A machine the app verified is
/// this Mac's own server wears a "This Mac" badge (#883) beside the
/// switcher's name, and " — This Mac" in the menu, where a menu item is its
/// title alone: it is listed with the machines, and its windows are this
/// Mac's place.
struct PlaceMenu: View {
    let entries: [PlaceEntry]
    let current: Place
    let reachability: PlaceReachability
    let pick: (Place) -> Void

    private var currentTitle: String {
        entries.first { $0.place == current }?.title ?? Places.deviceName
    }

    var body: some View {
        Menu {
            ForEach(entries) { entry in
                Button {
                    pick(entry.place)
                } label: {
                    row(entry)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(currentTitle).fontWeight(.semibold).lineLimit(1)
                if current.isThisMac && current.machineID != ThisMacServers.backgroundMountID {
                    ThisMacBadge()
                }
                Circle()
                    .fill(reachability.isReachable(current) ? AnyShapeStyle(ThemeColor(.ready)) : AnyShapeStyle(Color.red))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .menuStyle(.borderlessButton)
        .accessibilityIdentifier("place-menu")
        .accessibilityLabel(
            "Place: \(currentTitle)\(current.isThisMac ? ", this Mac's own server" : ""), "
                + "\(reachability.isReachable(current) ? "reachable" : "offline")")
    }

    /// One place in the menu: its name, whether it answers, and whether it
    /// is this Mac's own (#883). An `NSMenu` flattens an item to its title,
    /// so the badge's capsule would not show there: the title says it.
    private func row(_ entry: PlaceEntry) -> some View {
        let offline = !reachability.isReachable(entry.place)
        let own = entry.place.isThisMac && entry.place.machineID != ThisMacServers.backgroundMountID
            ? " — This Mac" : ""
        return HStack(spacing: 6) {
            if entry.place == current { Image(systemName: "checkmark") }
            Text(entry.title + own + (offline ? " · offline" : ""))
        }
    }
}

/// The badge a machine that is this Mac's own server wears (#883).
struct ThisMacBadge: View {
    var body: some View {
        Text("This Mac")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.1)))
            .foregroundStyle(SidebarCaption())
    }
}

#if os(macOS)
/// One-line notice at the top of a machine window when its server is on a
/// loopback address and failed a `ThisMacVerifier` check (#887): names the
/// failed check and what to do, and goes away once the window is upgraded
/// to This Mac.
struct ThisMacNoticeBar: View {
    let message: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .help(message)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("this-mac-notice")
            .accessibilityLabel(message)
            Divider()
        }
    }
}
#endif

/// Files section header in the native sidebar (#827): when inside a subfolder
/// on a connected machine (`parent != nil`), offers a back button to step up
/// toward the server root.
struct FilesSectionHeader: View {
    let title: String
    let parent: URL?
    var preserveCase = false
    let onGoUp: (URL) -> Void

    var body: some View {
        if let parent {
            let parentName = FolderEntry.serverPath(parent).isEmpty ? "/" : parent.lastPathComponent
            Button {
                onGoUp(parent)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            #if os(macOS)
            .buttonStyle(.plain)
            #else
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            #endif
            .textCase(nil)
            .help("Go up to \(parentName)")
            .accessibilityLabel("Go up to \(parentName)")
        } else if preserveCase {
            Text(title)
                .textCase(nil)
        } else {
            Text(title)
        }
    }
}

/// Dismissible notice row shown in the Files tab when a machine's configured
/// start folder was missing on the server and the listing fell back to `/`
/// (#827).
struct StartFolderNoticeRow: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss start folder notice")
        }
        .padding(.vertical, 2)
    }
}
