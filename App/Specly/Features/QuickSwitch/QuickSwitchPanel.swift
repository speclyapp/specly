import AppKit
import SwiftUI

/// ⌘K Spotlight-style floating Command Palette: a borderless `NSPanel` floating over the main
/// window with native vibrancy material (solid fallback under Reduce Transparency), fuzzy search
/// across Endpoints, Environments, Recents, and Actions, gliding selection highlight, and clean
/// keyboard focus return when closed.
@MainActor
final class QuickSwitchPanel: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var panel: NSPanel?

    init(model: AppModel) {
        self.model = model
    }

    var window: NSPanel? { panel }

    func toggle(over parent: NSWindow, query: String = "") {
        if let panel, panel.isVisible { close(); return }
        show(over: parent, query: query)
    }

    func show(over parent: NSWindow, query: String = "") {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let view = CommandPaletteView(
            model: model,
            hostPanel: panel,
            initialQuery: query,
            onDismiss: { [weak self] in self?.close() }
        )
        panel.contentViewController = NSHostingController(rootView: view.speclyTheme())
        let size = NSSize(width: 560, height: 420)
        let frame = parent.frame
        panel.setFrame(
            NSRect(
                x: frame.midX - size.width / 2,
                y: frame.maxY - size.height - 108,
                width: size.width,
                height: size.height
            ),
            display: true
        )
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let panel else { return }
        let owner = panel.parent
        owner?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentViewController = nil
        owner?.makeKey()
    }

    private func makePanel() -> NSPanel {
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.delegate = self
        return panel
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}

/// Borderless panels refuse key status by default; the palette needs key status for typing.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Command Palette Model & View

private struct PaletteEntry: Identifiable {
    enum Kind {
        case endpoint(id: String, method: HTTPMethod, status: SpecStatus)
        case environment(name: String, isActive: Bool)
        case recent(RecentCollection)
        case action(@MainActor () -> Void)
    }

    let id: String
    let title: String
    let subtitle: String
    let category: String
    let systemImage: String
    let shortcut: [String]
    let tint: Color
    let kind: Kind
    let searchHaystack: String
}

private struct CommandPaletteView: View {
    @Bindable var model: AppModel
    weak var hostPanel: NSPanel?
    var initialQuery: String
    var onDismiss: () -> Void

    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var keyboardScrollTrigger = 0
    @State private var ignoreHoverUntilPointerMoves = false
    @State private var keyMonitor: Any?
    @State private var mouseMonitor: Any?
    @FocusState private var searchFocused: Bool
    @Namespace private var rowNamespace
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(Theme.self) private var theme

    private var allEntries: [PaletteEntry] {
        var entries: [PaletteEntry] = []

        // 1. Endpoints in the open collection / spec
        for group in model.groups {
            for item in group.items {
                let tagText = group.tag.isEmpty ? String(localized: "Endpoint") : group.tag
                let displayTitle = (item.title?.isEmpty == false) ? (item.title ?? item.path) : item.path
                entries.append(PaletteEntry(
                    id: "endpoint:\(item.id)",
                    title: displayTitle,
                    subtitle: "\(item.method.rawValue) \(item.path) · \(tagText)",
                    category: String(localized: "Endpoint"),
                    systemImage: "arrow.left.arrow.right",
                    shortcut: [],
                    tint: item.method.color,
                    kind: .endpoint(id: item.id, method: item.method, status: item.status),
                    searchHaystack: "\(item.method.rawValue) \(item.path) \(item.title ?? "") \(group.tag)".lowercased()
                ))
            }
        }

        // 2. Environments / Servers
        if let diskStore = model.diskStore {
            for env in diskStore.collection.environments {
                let active = env.name == diskStore.activeEnvironmentName
                let baseValue = env.variables.first { $0.name.lowercased() == "baseurl" }?.value ?? ""
                entries.append(PaletteEntry(
                    id: "env:\(env.name)",
                    title: active ? String(localized: "Environment: \(env.name) (Active)") : String(localized: "Switch to \(env.name)"),
                    subtitle: baseValue.isEmpty ? String(localized: "Collection environment") : baseValue,
                    category: String(localized: "Environment"),
                    systemImage: active ? "checkmark.circle.fill" : "server.rack",
                    shortcut: [],
                    tint: env.name.lowercased().contains("prod") ? Palette.bad.color : Palette.ok.color,
                    kind: .environment(name: env.name, isActive: active),
                    searchHaystack: "environment env switch \(env.name) \(baseValue)".lowercased()
                ))
            }
        } else if model.isLive {
            for server in model.liveServerURLs {
                let active = server == model.baseURL
                entries.append(PaletteEntry(
                    id: "server:\(server)",
                    title: active ? String(localized: "Server: \(server) (Active)") : String(localized: "Switch server to \(server)"),
                    subtitle: String(localized: "OpenAPI server base URL"),
                    category: String(localized: "Server"),
                    systemImage: active ? "checkmark.circle.fill" : "globe",
                    shortcut: [],
                    tint: theme.accent.base.color,
                    kind: .environment(name: server, isActive: active),
                    searchHaystack: "server environment env \(server)".lowercased()
                ))
            }
        }

        // 3. Core Workspace & App Actions
        let settings = AppSettings.shared
        let sendCaps = settings.shortcut(for: .sendRequest)?.keycaps ?? []
        let sidebarCaps = settings.shortcut(for: .toggleSidebar)?.keycaps ?? []
        let scratchpadCaps = settings.shortcut(for: .quickRequest)?.keycaps ?? []
        let sampleCaps = settings.shortcut(for: .toggleSampleServer)?.keycaps ?? []

        entries.append(contentsOf: [
            PaletteEntry(
                id: "action:send",
                title: String(localized: "Send Request"),
                subtitle: String(localized: "Execute the currently selected request"),
                category: String(localized: "Action"),
                systemImage: "paperplane.fill",
                shortcut: sendCaps,
                tint: theme.accent.base.color,
                kind: .action { NSApp.sendAction(#selector(MainWindowController.send(_:)), to: nil, from: nil) },
                searchHaystack: "send run execute request".lowercased()
            ),
            PaletteEntry(
                id: "action:quick-request",
                title: String(localized: "Quick Request (Scratchpad)"),
                subtitle: String(localized: "Open the local YAML Scratchpad to test any URL or cURL"),
                category: String(localized: "Workspace"),
                systemImage: "paperplane",
                shortcut: scratchpadCaps,
                tint: theme.accent.base.color,
                kind: .action { NSApp.sendAction(#selector(AppDelegate.openScratchpadFromAnywhere(_:)), to: nil, from: nil) },
                searchHaystack: "quick request scratchpad adhoc test url".lowercased()
            ),
            PaletteEntry(
                id: "action:new-request",
                title: String(localized: "New Request…"),
                subtitle: String(localized: "Add a request YAML file to the open collection"),
                category: String(localized: "Action"),
                systemImage: "doc.badge.plus",
                shortcut: ["⌘", "N"],
                tint: Palette.methodGet.color,
                kind: .action { NSApp.sendAction(#selector(AppDelegate.newRequestFromAnywhere(_:)), to: nil, from: nil) },
                searchHaystack: "new add create request endpoint".lowercased()
            ),
            PaletteEntry(
                id: "action:import-curl",
                title: String(localized: "Import cURL / Postman / OpenAPI…"),
                subtitle: String(localized: "Import a cURL command, Postman collection, or OpenAPI spec"),
                category: String(localized: "Import"),
                systemImage: "square.and.arrow.down",
                shortcut: ["⇧", "⌘", "I"],
                tint: Palette.methodPost.color,
                kind: .action { NSApp.sendAction(#selector(AppDelegate.showImportFromAnywhere(_:)), to: nil, from: nil) },
                searchHaystack: "import curl postman openapi swagger".lowercased()
            ),
            PaletteEntry(
                id: "action:run-collection",
                title: String(localized: "Run Collection…"),
                subtitle: String(localized: "Run requests sequentially with assertions and JUnit export"),
                category: String(localized: "Runner"),
                systemImage: "play.circle.fill",
                shortcut: ["⇧", "⌘", "R"],
                tint: Palette.ok.color,
                kind: .action { NSApp.sendAction(#selector(MainWindowController.showCollectionRunner(_:)), to: nil, from: nil) },
                searchHaystack: "run collection runner test suite batch".lowercased()
            ),
            PaletteEntry(
                id: "action:capture-proxy",
                title: String(localized: "Capture Proxy…"),
                subtitle: String(localized: "Inspect local HTTP/HTTPS traffic with live OpenAPI drift"),
                category: String(localized: "Proxy"),
                systemImage: "network",
                shortcut: ["⌥", "⌘", "P"],
                tint: Palette.methodPut.color,
                kind: .action { NSApp.sendAction(#selector(MainWindowController.showCaptureProxy(_:)), to: nil, from: nil) },
                searchHaystack: "capture proxy mitm traffic inspect proxyman".lowercased()
            ),
            PaletteEntry(
                id: "action:toggle-sample",
                title: model.isSampleServerRunning
                    ? String(localized: "Stop Sample API Server")
                    : String(localized: "Start Sample API Server"),
                subtitle: model.isSampleServerRunning
                    ? String(localized: "Stop the built-in offline loopback demo API")
                    : String(localized: "Start the built-in offline OpenAPI + GraphQL + SSE + WS server"),
                category: String(localized: "Mock"),
                systemImage: model.isSampleServerRunning ? "stop.circle.fill" : "bolt.horizontal.circle.fill",
                shortcut: sampleCaps,
                tint: model.isSampleServerRunning ? Palette.warn.color : Palette.ok.color,
                kind: .action { NSApp.sendAction(#selector(AppDelegate.toggleSampleServer(_:)), to: nil, from: nil) },
                searchHaystack: "mock sample server demo start stop offline".lowercased()
            ),
            PaletteEntry(
                id: "action:open-server",
                title: String(localized: "Open Server…"),
                subtitle: String(localized: "Connect to a localhost server or local OpenAPI file"),
                category: String(localized: "Workspace"),
                systemImage: "bolt.horizontal.circle",
                shortcut: ["⌘", "O"],
                tint: theme.accent.base.color,
                kind: .action { NSApp.sendAction(#selector(AppDelegate.openServerFromAnywhere(_:)), to: nil, from: nil) },
                searchHaystack: "open server openapi localhost url".lowercased()
            ),
            PaletteEntry(
                id: "action:open-folder",
                title: String(localized: "Open Collection Folder…"),
                subtitle: String(localized: "Open a Git YAML collection folder from disk"),
                category: String(localized: "Workspace"),
                systemImage: "folder",
                shortcut: ["⇧", "⌘", "O"],
                tint: Palette.muted.color,
                kind: .action { NSApp.sendAction(#selector(AppDelegate.openFolderFromAnywhere(_:)), to: nil, from: nil) },
                searchHaystack: "open folder collection yaml git".lowercased()
            ),
            PaletteEntry(
                id: "action:copy-curl",
                title: String(localized: "Copy as cURL"),
                subtitle: String(localized: "Copy selected request with secrets redacted as {{placeholders}}"),
                category: String(localized: "Action"),
                systemImage: "terminal",
                shortcut: ["⌥", "⇧", "⌘", "C"],
                tint: Palette.muted.color,
                kind: .action { NSApp.sendAction(#selector(MainWindowController.copyAsCurl(_:)), to: nil, from: nil) },
                searchHaystack: "copy curl command export".lowercased()
            ),
            PaletteEntry(
                id: "action:toggle-sidebar",
                title: String(localized: "Toggle Sidebar"),
                subtitle: String(localized: "Show or hide the collection sidebar"),
                category: String(localized: "View"),
                systemImage: "sidebar.left",
                shortcut: sidebarCaps,
                tint: Palette.muted.color,
                kind: .action { NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil) },
                searchHaystack: "toggle hide show sidebar".lowercased()
            ),
            PaletteEntry(
                id: "action:toggle-appearance",
                title: colorScheme == .dark ? String(localized: "Switch to Light Mode") : String(localized: "Switch to Dark Mode"),
                subtitle: String(localized: "Toggle Specly appearance between Light and Dark"),
                category: String(localized: "Appearance"),
                systemImage: colorScheme == .dark ? "sun.max.fill" : "moon.fill",
                shortcut: [],
                tint: Palette.warn.color,
                kind: .action {
                    AppSettings.shared.appearance = colorScheme == .dark ? .light : .dark
                },
                searchHaystack: "theme appearance light dark mode toggle".lowercased()
            ),
            PaletteEntry(
                id: "action:shortcuts",
                title: String(localized: "Keyboard Shortcuts…"),
                subtitle: String(localized: "Record and customize Specly keyboard shortcuts"),
                category: String(localized: "Settings"),
                systemImage: "keyboard",
                shortcut: [],
                tint: Palette.muted.color,
                kind: .action { SettingsWindowController.shared.show(tab: "shortcuts") },
                searchHaystack: "keyboard shortcuts hotkeys keybindings settings".lowercased()
            ),
            PaletteEntry(
                id: "action:settings",
                title: String(localized: "Open Settings…"),
                subtitle: String(localized: "Appearance, Production Guard, TLS/Proxy, MCP, and Plugins"),
                category: String(localized: "Settings"),
                systemImage: "gearshape",
                shortcut: ["⌘", ","],
                tint: Palette.muted.color,
                kind: .action { NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil) },
                searchHaystack: "settings preferences config".lowercased()
            ),
            PaletteEntry(
                id: "action:welcome",
                title: String(localized: "Back to Welcome…"),
                subtitle: String(localized: "Close workspace and return to the Welcome screen"),
                category: String(localized: "Workspace"),
                systemImage: "house",
                shortcut: ["⇧", "⌘", "W"],
                tint: Palette.muted.color,
                kind: .action { NSApp.sendAction(#selector(MainWindowController.closeWorkspaceAndShowWelcome(_:)), to: nil, from: nil) },
                searchHaystack: "welcome home close workspace".lowercased()
            ),
        ])

        // 4. Recent Collections
        for recent in RecentsStore.shared.recents.prefix(5) {
            entries.append(PaletteEntry(
                id: "recent:\(recent.location)",
                title: recent.name,
                subtitle: recent.location,
                category: String(localized: "Recent"),
                systemImage: recent.symbol,
                shortcut: [],
                tint: Palette.muted.color,
                kind: .recent(recent),
                searchHaystack: "recent collection \(recent.name) \(recent.location)".lowercased()
            ))
        }

        return entries
    }

    private var filtered: [PaletteEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return allEntries }
        let tokens = trimmed.split(separator: " ").map(String.init)
        return allEntries.filter { entry in
            tokens.allSatisfy { token in
                entry.searchHaystack.contains(token) || Self.fuzzyMatch(token, in: entry.searchHaystack)
            }
        }
    }

    private static func fuzzyMatch(_ needle: String, in haystack: String) -> Bool {
        var idx = haystack.startIndex
        for ch in needle {
            guard let found = haystack[idx...].firstIndex(of: ch) else { return false }
            idx = haystack.index(after: found)
        }
        return true
    }

    var body: some View {
        let solid = reduceTransparency || theme.simulateSolidSurfaces || theme.glassMode == .forceFallback
        VStack(spacing: 0) {
            // Search header
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Palette.muted.color)
                    .accessibilityHidden(true)

                TextField("Search endpoints, environments, or commands…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($searchFocused)
                    .noWritingTools()
                    .onSubmit { executeSelected() }

                if !query.isEmpty {
                    Button {
                        withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion)) {
                            query = ""
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.faint.color)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Clear search"))
                    .accessibilityLabel(String(localized: "Clear search"))
                }

                SpeclyKeycap("ESC")
            }
            .padding(.horizontal, Space.l)
            .frame(height: 50)

            Divider().overlay(Palette.line.color.opacity(0.75))

            // Results
            if filtered.isEmpty {
                VStack(spacing: Space.s) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Palette.faint.color)
                    Text("No matching endpoints or commands")
                        .font(Typo.callout.weight(.medium))
                        .foregroundStyle(Palette.muted.color)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 2) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, entry in
                                row(entry, index: index, isSelected: index == selectedIndex)
                                    .id(entry.id)
                            }
                        }
                        .padding(Space.s)
                    }
                    .onChange(of: keyboardScrollTrigger) { _, _ in
                        guard filtered.indices.contains(selectedIndex) else { return }
                        let targetID = filtered[selectedIndex].id
                        let anchor: UnitPoint? = selectedIndex == 0
                            ? .top
                            : (selectedIndex == filtered.count - 1 ? .bottom : nil)
                        if reduceMotion {
                            proxy.scrollTo(targetID, anchor: anchor)
                        } else {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(targetID, anchor: anchor)
                            }
                        }
                    }
                    .onChange(of: query) { _, _ in
                        if let first = filtered.first {
                            proxy.scrollTo(first.id, anchor: .top)
                        }
                    }
                }
            }

            Divider().overlay(Palette.line.color.opacity(0.75))

            // Footer hints
            HStack(spacing: 14) {
                footerHint("↑↓", String(localized: "Navigate"))
                footerHint("↩", String(localized: "Run"))
                Spacer()
                Text(verbatim: "\(filtered.count) \(filtered.count == 1 ? String(localized: "result") : String(localized: "results"))")
                    .font(Typo.digits(11, weight: .medium))
                    .foregroundStyle(Palette.faint.color)
                    .monospacedDigit()
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
        }
        .frame(width: 560, height: 420)
        .background {
            if solid {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Palette.raised.color)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Palette.line.color, lineWidth: 1)
                    )
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.10),
                                lineWidth: 0.85
                            )
                    )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onAppear {
            query = initialQuery
            selectedIndex = 0
            ignoreHoverUntilPointerMoves = false
            searchFocused = true
            installEventMonitors()
        }
        .onDisappear {
            removeEventMonitors()
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onExitCommand(perform: onDismiss)
    }

    private func row(_ entry: PaletteEntry, index: Int, isSelected: Bool) -> some View {
        Button {
            execute(entry)
        } label: {
            HStack(spacing: 11) {
                if case let .endpoint(_, method, _) = entry.kind {
                    MethodBadge(method: method, width: 48)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(entry.tint.opacity(isSelected ? 0.22 : 0.12))
                            .frame(width: 26, height: 26)
                        Image(systemName: entry.systemImage)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(entry.tint)
                            .symbolEffect(.bounce, value: isSelected)
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: entry.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.ink.color)
                        .lineLimit(1)
                    Text(verbatim: entry.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.muted.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if case let .endpoint(_, _, status) = entry.kind, status != .none {
                    SpecDot(status: status)
                }

                if !entry.shortcut.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(entry.shortcut, id: \.self) { cap in
                            SpeclyKeycap(cap)
                        }
                    }
                } else {
                    Text(verbatim: entry.category)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Palette.faint.color)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.075))
                        .matchedGeometryEffect(id: "specly.palette.row", in: rowNamespace)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            guard inside, !ignoreHoverUntilPointerMoves, selectedIndex != index else { return }
            withAnimation(SpeclyTactileMotion.resolve(SpeclyTactileMotion.snappy, reduceMotion: reduceMotion)) {
                selectedIndex = index
            }
        }
    }

    private func footerHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: key)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(Palette.muted.color)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Palette.faint.color)
        }
    }

    private func installEventMonitors() {
        removeEventMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let hostPanel, hostPanel.isVisible, event.window === hostPanel else {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch event.keyCode {
            case 125: // Down arrow
                moveSelection(1, isRepeat: event.isARepeat)
                return nil
            case 126: // Up arrow
                moveSelection(-1, isRepeat: event.isARepeat)
                return nil
            case 53: // Escape
                onDismiss()
                return nil
            case 36, 76: // Return / Numpad Enter
                if mods.isEmpty {
                    executeSelected()
                    return nil
                }
            default:
                // Ctrl+N / Ctrl+P navigation parity
                if mods == .control {
                    let chars = event.charactersIgnoringModifiers?.lowercased()
                    if chars == "n" {
                        moveSelection(1, isRepeat: event.isARepeat)
                        return nil
                    }
                    if chars == "p" {
                        moveSelection(-1, isRepeat: event.isARepeat)
                        return nil
                    }
                }
            }
            return event
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
            if ignoreHoverUntilPointerMoves {
                ignoreHoverUntilPointerMoves = false
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    private func moveSelection(_ delta: Int, isRepeat: Bool = false) {
        guard !filtered.isEmpty else { return }
        ignoreHoverUntilPointerMoves = true
        if !isRepeat {
            SpeclyHaptics.alignment()
        }
        let next = (selectedIndex + delta + filtered.count) % filtered.count
        if isRepeat || reduceMotion {
            selectedIndex = next
        } else {
            withAnimation(SpeclyTactileMotion.snappy) {
                selectedIndex = next
            }
        }
        keyboardScrollTrigger += 1
    }

    private func executeSelected() {
        guard filtered.indices.contains(selectedIndex) else { return }
        execute(filtered[selectedIndex])
    }

    private func execute(_ entry: PaletteEntry) {
        SpeclyHaptics.levelChange()
        onDismiss()
        switch entry.kind {
        case let .endpoint(id, _, _):
            model.selectedRequestID = id
        case let .environment(name, _):
            model.selectEnvironment(name)
            model.reloadToasts.push(
                String(localized: "Switched environment"),
                detail: name,
                symbol: "server.rack",
                tone: .ok,
                key: "switch-env"
            )
        case let .recent(recent):
            if let delegate = NSApp.delegate as? AppDelegate {
                delegate.openRecentFromPalette(recent)
            }
        case let .action(handler):
            DispatchQueue.main.async { handler() }
        }
    }
}
