import AppKit
import SwiftUI

/// Collection sidebar: requests grouped by OpenAPI tag, method colour, spec-check dot, NEW badge.
///
/// SwiftUI `List` in sidebar style: a collection is tens to a few hundred rows, well inside what
/// `List` handles, and it gives collapsible sections for free. Its vibrant background is hidden: the
/// sidebar is drawn opaque with `Palette.sidebar`.
struct SidebarView: View {
    @Bindable var model: AppModel
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Keep the titlebar safe area (traffic lights + sidebar toggle) one unbroken surface;
            // the module rail and its vertical hairline begin cleanly below the titlebar.
            Rectangle()
                .fill(Palette.line.color)
                .frame(height: 1)
            HStack(spacing: 0) {
                SidebarModuleRail(model: model)
                Rectangle()
                    .fill(Palette.line.color)
                    .frame(width: 1)
                Group {
                    switch model.sidebarModule {
                    case .collections:
                        collectionsContent
                    case .environments:
                        EnvironmentsSidebarView(model: model)
                    case .history:
                        HistorySidebarView(model: model)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Owner decision (round 8): the sidebar is opaque, Palette.sidebar in light and dark, so the
        // desktop wallpaper never tints it. Drawn under the toolbar too (full-size content view).
        .background(Palette.sidebar.color.ignoresSafeArea())
    }

    private var collectionsContent: some View {
        VStack(spacing: 0) {
            header
            if model.isLive && model.live == nil {
                emptyState
            } else if model.isDiskCollection && model.endpointCount == 0 {
                emptyCollectionState
            } else {
                list
            }
            Divider().overlay(Palette.line.color)
            SidebarBottomBar(model: model, filter: $model.sidebarFilter)
        }
    }

    private var emptyState: some View {
        VStack(spacing: Space.m) {
            Spacer()
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Palette.faint.color)
                .accessibilityHidden(true)
            Text("No API open yet").font(Typo.callout).foregroundStyle(Palette.muted.color)
            VStack(spacing: Space.xs) {
                Button("Open server…") {
                    NSApp.sendAction(#selector(MainWindowController.openServer(_:)), to: nil, from: nil)
                }
                .buttonStyle(.specly(.secondary, size: .small))
                Button("Back to Welcome") {
                    NSApp.sendAction(#selector(MainWindowController.closeWorkspaceAndShowWelcome(_:)), to: nil, from: nil)
                }
                .buttonStyle(.specly(.ghost, size: .small))
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyCollectionState: some View {
        VStack(spacing: Space.m) {
            Spacer()
            Image(systemName: "doc.badge.plus")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Palette.faint.color)
                .accessibilityHidden(true)
            Text("No requests yet")
                .font(Typo.callout)
                .foregroundStyle(Palette.muted.color)
            VStack(spacing: Space.xs) {
                Button("New Request…") {
                    NSApp.sendAction(#selector(MainWindowController.presentNewRequestAction(_:)), to: nil, from: nil)
                }
                .buttonStyle(.specly(.secondary, size: .small))
                Button("Import cURL…") {
                    NSApp.sendAction(#selector(MainWindowController.showImportCurl(_:)), to: nil, from: nil)
                }
                .buttonStyle(.specly(.ghost, size: .small))
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    /// Rows draw their own selection (see `RequestRow`), so the list has no selection binding:
    /// the system's unfocused selection is light grey, and white text on it was unreadable.
    /// Arrow keys still move the selection through `onMoveCommand`.
    private var list: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(model.filteredGroups) { group in
                    if group.tag.isEmpty {
                        // A spec without tags: one plain list, no header to collapse.
                        rows(group)
                    } else {
                        Section(isExpanded: expanded(group.tag)) {
                            rows(group)
                        } header: {
                            HStack(spacing: Space.xs) {
                                Text(group.tag)
                                    .font(Typo.captionStrong)
                                    .foregroundStyle(Palette.muted.color)
                                Text(verbatim: "\(group.items.count)")
                                    .font(Typo.digits(10.5))
                                    .foregroundStyle(Palette.faint.color)
                            }
                            .contentShape(Rectangle())
                            .contextMenu {
                                if model.isDiskCollection {
                                    Button {
                                        let item = NSMenuItem()
                                        item.representedObject = group.tag.replacingOccurrences(of: " / ", with: "/")
                                        NSApp.sendAction(#selector(MainWindowController.presentNewRequestAction(_:)), to: nil, from: item)
                                    } label: {
                                        Label("New Request in Folder…", systemImage: "doc.badge.plus")
                                    }
                                    Divider()
                                }
                                Button {
                                    let item = NSMenuItem()
                                    item.representedObject = group.tag
                                    NSApp.sendAction(#selector(MainWindowController.showCollectionRunner(_:)), to: nil, from: item)
                                } label: {
                                    Label("Run Folder…", systemImage: "play.circle")
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 24)
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                guard let id = model.neighbourRequest(of: model.selectedRequestID, down: direction == .down) else { return }
                model.selectedRequestID = id
                proxy.scrollTo(id)  // keyboard-driven: instant
            }
            .motion(Motion.gentle, value: model.specChangesApplied)
        }
    }

    private func rows(_ group: RequestGroup) -> some View {
        ForEach(group.items) { item in
            RequestRow(item: item, model: model, hiddenPrefix: model.sharedPathPrefix)
                .id(item.id)
                .contentShape(Rectangle())
                .onTapGesture {
                    model.selectedRequestID = item.id
                    listFocused = true
                }
                .listRowBackground(RowSelectionBackground(selected: model.selectedRequestID == item.id, focused: listFocused))
                .listRowInsets(EdgeInsets(top: 0, leading: Space.xs, bottom: 0, trailing: Space.xs))
                .contextMenu { RequestContextMenu(item: item, model: model) }
                .transition(.asymmetric(insertion: .move(edge: .leading).combined(with: .opacity), removal: .opacity))
        }
    }

    private func expanded(_ tag: String) -> Binding<Bool> {
        Binding(
            get: { !model.collapsedGroups.contains(tag) || !model.sidebarFilter.isEmpty },
            set: { isExpanded in
                if isExpanded { model.collapsedGroups.remove(tag) } else { model.collapsedGroups.insert(tag) }
            })
    }

    private var collectionName: String {
        model.isLive ? (model.live?.title ?? "Specly") : MockData.collectionName
    }

    private var serverText: String {
        guard model.isLive else { return MockData.serverURL }
        guard model.live != nil else { return String(localized: "no API open") }
        return model.baseURL.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
    }

    private var header: some View {
        let countLabel = model.endpointCount == 1
            ? String(localized: "1 endpoint")
            : String(localized: "\(model.endpointCount) endpoints")
        let subtitleAddress = (serverText + model.sharedPathPrefix).trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: Space.s) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Theme.shared.accent.base.color.gradient)
                .frame(width: 26, height: 26)
                .overlay(Text(verbatim: String(collectionName.prefix(1)).uppercased()).font(.system(size: 13, weight: .bold, design: .rounded)).foregroundStyle(Theme.shared.accent.onAccent.color))
                .fixedSize()
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: collectionName)
                    .font(Typo.heading)
                    .foregroundStyle(Palette.ink.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(collectionName)
                if subtitleAddress.isEmpty {
                    Text(verbatim: countLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.muted.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    HostText(address: subtitleAddress,
                             suffix: " · \(countLabel)",
                             font: NSFont.systemFont(ofSize: 11))
                        .help(model.isLive ? model.baseURL + model.sharedPathPrefix : serverText)
                        .foregroundStyle(Palette.muted.color)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()

            HStack(spacing: 2) {
                Menu {
                Button {
                    NSApp.sendAction(#selector(MainWindowController.closeWorkspaceAndShowWelcome(_:)), to: nil, from: nil)
                } label: {
                    Label("Back to Welcome…", systemImage: "house")
                }
                Divider()
                Button {
                    NSApp.sendAction(#selector(MainWindowController.openServer(_:)), to: nil, from: nil)
                } label: {
                    Label("Open Server…", systemImage: "bolt.horizontal.circle")
                }
                Button {
                    NSApp.sendAction(#selector(AppDelegate.openFolderFromAnywhere(_:)), to: nil, from: nil)
                } label: {
                    Label("Open Folder…", systemImage: "folder")
                }
                Button {
                    NSApp.sendAction(#selector(AppDelegate.openScratchpadFromAnywhere(_:)), to: nil, from: nil)
                } label: {
                    Label("Quick Request (Scratchpad)", systemImage: "paperplane")
                }
                Button {
                    NSApp.sendAction(#selector(AppDelegate.newCollectionFromAnywhere(_:)), to: nil, from: nil)
                } label: {
                    Label("New Collection…", systemImage: "plus.square")
                }
                if model.isDiskCollection {
                    Button {
                        NSApp.sendAction(#selector(MainWindowController.saveAsCollection(_:)), to: nil, from: nil)
                    } label: {
                        Label("Save Collection Copy…", systemImage: "folder.badge.plus")
                    }
                }
                Button {
                    NSApp.sendAction(#selector(AppDelegate.showImportFromAnywhere(_:)), to: nil, from: nil)
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                if model.live != nil || model.diskStore != nil || !model.isLive {
                    Divider()
                    Button {
                        NSApp.sendAction(#selector(MainWindowController.showCollectionRunner(_:)), to: nil, from: nil)
                    } label: {
                        Label("Run Collection…", systemImage: "play.circle")
                    }
                    Button {
                        NSApp.sendAction(#selector(MainWindowController.closeWorkspaceAndShowWelcome(_:)), to: nil, from: nil)
                    } label: {
                        Label("Close Workspace", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.muted.color)
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(Palette.muted.color)
            .fixedSize()
            .help(String(localized: "Switch workspace or open another API"))

            Button {
                NSApp.sendAction(#selector(MainWindowController.closeWorkspaceAndShowWelcome(_:)), to: nil, from: nil)
            } label: {
                Image(systemName: "house")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.muted.color)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(String(localized: "Back to Welcome (⇧⌘W)"))
            .accessibilityLabel(String(localized: "Back to Welcome"))
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.s)
        .padding(.bottom, Space.xs)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                NSApp.sendAction(#selector(MainWindowController.showCollectionRunner(_:)), to: nil, from: nil)
            } label: {
                Label("Run Collection…", systemImage: "play.circle")
            }
            .disabled(model.isLive && model.diskStore == nil && model.live == nil)
            Button {
                NSApp.sendAction(#selector(MainWindowController.closeWorkspaceAndShowWelcome(_:)), to: nil, from: nil)
            } label: {
                Label("Close Workspace", systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
    }
}

/// Selection for a sidebar row (owner decision 2): a neutral grey fill, a step stronger while
/// the sidebar has focus, plus a 2pt indigo bar on the leading edge. The same for every system
/// accent, so text keeps its normal colours: method colours and result dots stay readable.
struct RowSelectionBackground: View {
    let selected: Bool
    var focused = false
    @Environment(\.controlActiveState) private var activeState
    /// Read directly: `listRowBackground` content does not inherit the injected environment.
    private var theme: Theme { Theme.shared }

    var body: some View {
        if selected {
            let windowActive = activeState != .inactive
            RoundedRectangle(cornerRadius: Radius.s - 1, style: .continuous)
                .fill((focused && windowActive ? Palette.sidebarSelectionFocused : Palette.sidebarSelection).color)
                .overlay(alignment: .leading) {
                    // The bar sits inside the fill's rounded edge, inset so it never meets a corner.
                    Capsule()
                        .fill(theme.accent.base.color.opacity(windowActive ? 1 : 0.5))
                        .frame(width: 2)
                        .padding(.vertical, 4)
                        .padding(.leading, 3)
                }
                .padding(.horizontal, Space.s)
                .accessibilityHidden(true)
        } else {
            Color.clear
        }
    }
}

/// Finder/Xcode-style bar under the sidebar: add menu, remove, filter field.
private struct SidebarBottomBar: View {
    @Bindable var model: AppModel
    @Binding var filter: String

    var body: some View {
        HStack(spacing: Space.xs) {
            Menu {
                Button {
                    NSApp.sendAction(#selector(MainWindowController.presentNewRequestAction(_:)), to: nil, from: nil)
                } label: {
                    Label("New Request…", systemImage: "doc.badge.plus")
                }
                Button {
                    NSApp.sendAction(#selector(MainWindowController.showImportCurl(_:)), to: nil, from: nil)
                } label: {
                    Label("Import cURL…", systemImage: "terminal")
                }
                Button {
                    NSApp.sendAction(#selector(MainWindowController.presentNewFolderAction(_:)), to: nil, from: nil)
                } label: {
                    Label("New Folder…", systemImage: "folder.badge.plus")
                }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.borderless)
            .fixedSize()
            .help("Add a request, import cURL, or create a folder")
            .accessibilityLabel("Add")

            Button {
                NSApp.sendAction(#selector(MainWindowController.deleteRequestAction(_:)), to: nil, from: nil)
            } label: {
                Image(systemName: "minus")
            }
            .buttonStyle(.borderless)
            .disabled(!model.isDiskCollection || model.selectedRequestID.isEmpty)
            .help("Delete the selected request")
            .accessibilityLabel("Delete")

            SpeclyFilterField(
                text: $filter,
                placeholder: "Filter",
                accessibilityLabel: "Filter requests"
            )
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Palette.muted.color)
        .padding(.horizontal, Space.s)
        .padding(.vertical, 6)
    }
}

/// Row context menu: icons plus text, as in Finder.
private struct RequestContextMenu: View {
    let item: RequestItem
    let model: AppModel

    private var parentFolder: String {
        item.id.contains("/")
            ? item.id.split(separator: "/").dropLast().joined(separator: "/")
            : ""
    }

    var body: some View {
        if model.isDiskCollection {
            Button {
                let menuItem = NSMenuItem()
                menuItem.representedObject = parentFolder
                NSApp.sendAction(#selector(MainWindowController.presentNewRequestAction(_:)), to: nil, from: menuItem)
            } label: {
                Label("New Request…", systemImage: "doc.badge.plus")
            }
            Button {
                NSApp.sendAction(#selector(MainWindowController.showImportCurl(_:)), to: nil, from: nil)
            } label: {
                Label("Import cURL…", systemImage: "terminal")
            }
            Divider()
            Button {
                let menuItem = NSMenuItem()
                menuItem.representedObject = item.id
                NSApp.sendAction(#selector(MainWindowController.duplicateRequestAction(_:)), to: nil, from: menuItem)
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            Button {
                model.selectedRequestID = item.id
                NSApp.sendAction(#selector(MainWindowController.editRequest(_:)), to: nil, from: nil)
            } label: {
                Label("Edit / Rename…", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                let menuItem = NSMenuItem()
                menuItem.representedObject = item.id
                NSApp.sendAction(#selector(MainWindowController.deleteRequestAction(_:)), to: nil, from: menuItem)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        } else {
            Button {
                model.selectedRequestID = item.id
                NSApp.sendAction(#selector(MainWindowController.copyAsCurl(_:)), to: nil, from: nil)
            } label: {
                Label("Copy as cURL", systemImage: "terminal")
            }
        }
    }
}

/// One request row in the sidebar: the method and the request's name (the spec's summary) on
/// the first line, the path muted below it. Without a summary the path is the only line.
struct RequestRow: View {
    let item: RequestItem

    /// Read inside the row (not passed in), so observation re-renders this row when the
    /// selection moves; List does not refresh a row for a changed parent-passed flag.
    var model: AppModel?
    /// The path prefix every request shares (`/api`), shown once in the sidebar header instead
    /// of on every row; the full path is in the tooltip and the request pane.
    var hiddenPrefix = ""
    @State private var hovering = false

    private var shownPath: String {
        guard !hiddenPrefix.isEmpty, item.path.hasPrefix(hiddenPrefix + "/") else { return item.path }
        return String(item.path.dropFirst(hiddenPrefix.count))
    }

    var body: some View {
        let isSelected = model?.selectedRequestID == item.id
        // The selection is a neutral grey (decision 2), so text keeps its normal colours.
        HStack(spacing: Space.xs) {
            MethodBadge(method: item.method, width: 44)
                .frame(maxHeight: .infinity, alignment: name == nil ? .center : .top)
                .padding(.top, name == nil ? 0 : 1)
            VStack(alignment: .leading, spacing: 0) {
                if let name {
                    Text(verbatim: name)
                        .font(Typo.callout.weight(.medium))
                        .foregroundStyle(Palette.ink.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // A long path keeps its start and its distinctive end (`/api/auth/…/email`).
                Text(verbatim: shownPath)
                    .font(name == nil ? Typo.codeSmall : Typo.caption.monospaced())
                    .foregroundStyle(name == nil ? Palette.ink.color : Palette.muted.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if item.isNew {
                TagBadge(text: String(localized: "NEW"), tone: .ok)
            } else if item.isChanged {
                TagBadge(text: String(localized: "CHANGED"), tone: .warn)
            }
            Spacer(minLength: Space.xs)
            // No visible action buttons on rows: the same menu as right-click appears on hover,
            // taking no width otherwise so paths keep their room.
            if hovering, let model {
                Menu {
                    RequestContextMenu(item: item, model: model)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(Palette.muted.color)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
                .fixedSize()
                .help("Request actions")
                .accessibilityLabel("Request actions")
            }
            if let code = item.lastStatus {
                Text(verbatim: "\(code)")
                    .font(Typo.digits(11, weight: .semibold))
                    .foregroundStyle(StatusCodeTone.tone(code).foreground)
                    .help("Last response: \(code)")
            }
            // A dot only once the request has a result; unsent rows stay quiet.
            if item.status != SpecStatus.none {
                SpecDot(status: item.status)
                    .help(item.status.accessibilityLabel)
            }
        }
        .frame(minHeight: 24)
        .padding(.horizontal, Space.xs)
        .padding(.vertical, name == nil ? 0 : 3)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        // After the combine: on one element, the help is read once (it was merged from each child).
        .help(item.title.map { "\($0)\n\(item.method.rawValue) \(item.path)" } ?? "\(item.method.rawValue) \(item.path)")
    }

    /// The request's name when the spec gives one that is more than the path.
    private var name: String? {
        guard let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title != item.path else { return nil }
        return title
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if let name { parts.append(name) }
        parts.append("\(item.method.rawValue) \(item.path)")
        if let code = item.lastStatus { parts.append(String(localized: "status \(code)")) }
        if item.status != SpecStatus.none { parts.append(item.status.accessibilityLabel) }
        if item.isNew { parts.append(String(localized: "new")) }
        return parts.joined(separator: ", ")
    }
}

/// Tone for an HTTP status code: 2xx ok, 3xx accent, 4xx warn, 5xx bad.
enum StatusCodeTone {
    static func tone(_ code: Int) -> Tone {
        switch code {
        case 200..<300: .ok
        case 300..<400: .accent
        case 400..<500: .warn
        default: .bad
        }
    }
}
