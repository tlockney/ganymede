import SwiftUI

/// The Reference navigator tab (#1160): the bundled offline API reference's
/// index, one section per page, with a filter. It only lists: picking a page
/// or an entry opens the reference itself, where it can be read while a cell
/// is written. The Mac shows it in the sidebar's column; the iPad shows it in
/// its sidebar, the pane below its capsule (a `List` can't hold another
/// `List`, so it replaces the sidebar's own while the tab shows); the iPhone
/// pushes it as a screen from its list (#1185).
struct ReferenceNavigator: View {
    /// Opens `page`'s section header, or its entry at `anchor`, where this
    /// platform reads the reference: the Mac's and iPad's tab, or the
    /// iPhone's pushed page.
    var onOpen: (String?, String?) -> Void

    /// The filter survives switching sidebar tabs, like the other
    /// navigators' queries (`@SceneStorage`, as Find's is).
    @SceneStorage("navigator.referenceQuery") private var query = ""
    /// The bundled index (#1160): nil until the tab first shows, and then
    /// nil still when this build carries none. It is `@State` in a view the
    /// sidebar switch rebuilds, so `reference-index.json` is read again each
    /// time the tab shows.
    @State private var index: ReferenceIndex?
    @State private var loaded = false

    var body: some View {
        Group {
            if !loaded {
                ProgressView()
            } else if let index {
                VStack(spacing: 0) {
                    field
                    list(index.filtered(query))
                }
            } else {
                ContentUnavailableView(
                    "API Reference isn't in this build",
                    systemImage: "books.vertical"
                )
            }
        }
        .task {
            guard !loaded else { return }
            loaded = true
            index = ReferenceIndex.load(from: APIReferenceResources.bundledRoot())
        }
    }

    /// The filter: the Mac's rounded field; on the iPad, a field above the
    /// index list, drawn as the Find tab's field is.
    @ViewBuilder
    private var field: some View {
        #if os(macOS)
        TextField("Filter", text: $query)
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("reference-filter")
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
        #else
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(SidebarCaption())
                .accessibilityHidden(true)
            TextField("Filter", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("reference-filter")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SidebarCaption())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Filter")
                .accessibilityIdentifier("reference-filter-clear")
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
        #endif
    }

    private func list(_ pages: [ReferenceIndex.Page]) -> some View {
        List {
            sections(pages)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("reference-pages")
    }

    private func sections(_ pages: [ReferenceIndex.Page]) -> some View {
        ForEach(pages) { page in
            Section {
                ForEach(page.entries) { entry in
                    row(page, entry)
                        // An entry's id is its anchor, unique only within a
                        // page: the row's identity pairs it with the page.
                        .id("\(page.id)#\(entry.anchor)")
                }
            } header: {
                header(page)
            }
        }
    }

    /// A page's label and the version of the package it documents; clicking
    /// the label opens the page from its top.
    private func header(_ page: ReferenceIndex.Page) -> some View {
        Button {
            onOpen(page.id, nil)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(page.label)
                    .font(.caption.weight(.semibold))
                Text("\(page.packageName) \(page.packageVersion)")
                    .font(.caption2)
                    .foregroundStyle(SidebarCaption())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open \(page.label)")
    }

    /// An entry's heading, monospaced as the reference draws it, with a page's
    /// subsections indented under its sections.
    private func row(_ page: ReferenceIndex.Page, _ entry: ReferenceIndex.Entry) -> some View {
        Button {
            onOpen(page.id, entry.anchor)
        } label: {
            Text(entry.title)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, entry.isSubsection ? 12 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(entry.title)
    }
}
