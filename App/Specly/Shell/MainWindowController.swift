import AppKit
import SpeclyImport
import SwiftUI

/// The collection window: AppKit `NSWindow` + `NSSplitViewController` (sidebar | content) + `NSToolbar`.
/// The content is a second split (request | response). Below ``compactWidth`` the sidebar collapses and the
/// response stacks under the request; above it both come back. Pane content is SwiftUI in `NSHostingController`s.
@MainActor
final class MainWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    let model: AppModel
    let openServerModel: OpenServerModel
    private weak var environmentMenuItem: NSMenuToolbarItem?
    private weak var identityMenuItem: NSMenuToolbarItem?
    private weak var layoutToolbarItem: NSToolbarItem?
    private weak var pluginsMenu: NSMenu?
    private var sheetController: NSViewController?
    private lazy var quickSwitch = QuickSwitchPanel(model: model)
    private var driftWindow: NSWindow?
    private var timelineWindow: NSWindow?
    private var runnerWindow: CollectionRunnerWindowController?
    private var captureProxyWindow: CaptureProxyWindowController?
    private weak var sidebarItem: NSSplitViewItem?
    private weak var contentSplit: NSSplitViewController?
    private weak var requestItem: NSSplitViewItem?
    private weak var responseItem: NSSplitViewItem?
    private var reloadBannerHost: PassThroughHostingView<AnyView>?
    private var reloadToastHost: PassThroughHostingView<AnyView>?
    /// The window is in the compact layout (sidebar auto-collapsed, panes stacked).
    private(set) var isCompact = false
    /// True when the response pane is currently stacked below the request pane (user preference or compact width).
    private(set) var isResponseStacked = false
    /// The compact layout collapsed the sidebar itself, so leaving it shows the sidebar again.
    private var collapsedSidebarForCompact = false
    /// The request pane's share of the content split, per orientation (false = side by side, true = stacked).
    private var splitFraction: [Bool: CGFloat] = [false: 0.5, true: 0.5]

    /// Narrowest window: about 900 x 600.
    static let minimumSize = NSSize(width: 900, height: 600)
    /// Below this width the window uses the compact layout.
    static let compactWidth: CGFloat = 1100

    init(model: AppModel) {
        self.model = model
        self.openServerModel = OpenServerModel(isLive: model.isLive)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = model.isLive ? "Specly" : MockData.collectionName
        window.subtitle = model.isLive ? "" : "localhost:3000"
        window.minSize = Self.minimumSize
        window.titlebarAppearsTransparent = false
        // The sidebar header already names the collection and server.
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.setFrameAutosaveName("SpeclyMain")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentViewController = makeSplit()
        installReloadOverlays()
        model.onReloadConflictDetected = { [weak self] in
            self?.presentReloadConflictIfNeeded()
        }
        model.onDiskCollectionReloaded = { [weak self] in
            self?.syncDiskCollectionChrome()
        }
        model.onEnvironmentSelected = { [weak self] in
            guard let self else { return }
            if self.model.isLive {
                self.window?.subtitle = self.model.baseURL
                self.refreshLivePopUps()
            } else {
                self.refreshMockEnvironmentMenu()
            }
        }
        let toolbar = NSToolbar(identifier: "SpeclyMainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        // Icon-only by default; every item has a label so View > Customize Toolbar > Icon and Text works.
        toolbar.allowsUserCustomization = true
        window.toolbar = toolbar
        window.setContentSize(NSSize(width: 1440, height: 900))
        window.center()
        updateLayout(for: window.frame.width)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(responseLayoutPreferenceChanged),
            name: .speclyResponseLayoutChanged,
            object: nil
        )
        // No text field takes focus by itself when the window opens (AppKit would pick the sidebar's
        // Filter field). A focused field shows the input method's badge next to it and eats typing
        // meant for shortcuts; the user clicks or tabs into a field instead.
        window.initialFirstResponder = nil
    }

    private var clearedInitialFocus = false

    /// The first time the window shows, no text field keeps the focus AppKit and SwiftUI give it on
    /// their own (the sidebar's Filter field): a focused field shows the input method's badge beside it
    /// and takes typing meant for shortcuts. Later, focus is wherever the user puts it.
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        model.resumeWatchingDiskCollectionIfNeeded()
        guard !clearedInitialFocus else { return }
        clearedInitialFocus = true
        for delay in [0.1, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let window = self?.window, window.firstResponder is NSText else { return }
                window.makeFirstResponder(nil)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func makeSplit() -> NSSplitViewController {
        let split = NSSplitViewController()
        split.splitView.dividerStyle = .thin

        let sidebar = NSSplitViewItem(sidebarWithViewController: host(SidebarView(model: model)))
        sidebar.minimumThickness = 310
        sidebar.maximumThickness = 400
        sidebar.canCollapse = true

        let content = NSSplitViewController()
        content.splitView.dividerStyle = .thin
        content.splitView.isVertical = true

        let requestController: NSViewController = model.isLive ? host(LiveRequestPane(model: model)) : host(RequestPane(model: model))
        let request = NSSplitViewItem(viewController: requestController)
        request.holdingPriority = .defaultLow + 1

        let response = NSSplitViewItem(viewController: host(ResponsePane(model: model, openDrift: { [weak self] in self?.showDrift() })))
        response.holdingPriority = .defaultLow

        content.addSplitViewItem(request)
        content.addSplitViewItem(response)
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 520

        split.addSplitViewItem(sidebar)
        split.addSplitViewItem(contentItem)
        sidebarItem = sidebar
        contentSplit = content
        requestItem = request
        responseItem = response
        applyPaneMinimums(stacked: false)
        return split
    }

    /// Side by side: request at least 320 wide, response 300, so sidebar + both still fit in the 900
    /// minimum and a one-step resize (window tiling, zoom) is never clamped before the layout flips.
    /// Stacked: each at least 200 high.
    private func applyPaneMinimums(stacked: Bool) {
        requestItem?.minimumThickness = stacked ? 200 : 320
        responseItem?.minimumThickness = stacked ? 200 : 300
    }

    /// Updates compact sidebar collapse and content split orientation (right vs bottom).
    func updateLayout(for width: CGFloat) {
        let compact = width < Self.compactWidth
        if compact != isCompact {
            isCompact = compact
            if compact {
                if let sidebarItem, !sidebarItem.isCollapsed {
                    sidebarItem.isCollapsed = true
                    collapsedSidebarForCompact = true
                }
            } else if collapsedSidebarForCompact {
                sidebarItem?.isCollapsed = false
                collapsedSidebarForCompact = false
            }
        }
        applyContentOrientation()
    }

    private func applyContentOrientation() {
        let shouldStack = AppSettings.shared.responseLayout == .bottom || isCompact
        refreshLayoutToolbarItem()
        guard shouldStack != isResponseStacked, let contentSplit else { return }
        let previousStacked = isResponseStacked
        isResponseStacked = shouldStack
        applyPaneMinimums(stacked: shouldStack)
        let splitView = contentSplit.splitView
        if window?.isVisible == true, let first = splitView.arrangedSubviews.first {
            let length = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
            let size = splitView.isVertical ? first.frame.width : first.frame.height
            if length > 300, size > 100 { splitFraction[previousStacked] = min(0.8, max(0.2, size / length)) }
        }
        splitView.isVertical = !shouldStack
        splitView.adjustSubviews()
        let fraction = splitFraction[shouldStack] ?? 0.5
        pendingFraction = fraction
        DispatchQueue.main.async { [weak self] in self?.applyPendingFraction() }
    }

    @objc private func responseLayoutPreferenceChanged() {
        applyContentOrientation()
    }

    private func refreshLayoutToolbarItem() {
        guard let item = layoutToolbarItem else { return }
        let layout = AppSettings.shared.responseLayout
        item.image = NSImage(
            systemSymbolName: layout.symbol,
            accessibilityDescription: String(localized: "Response layout")
        )
        item.toolTip = layout == .right
            ? String(localized: "Response on Right — click to move below (⌥⌘L)")
            : String(localized: "Response at Bottom — click to move to the right (⌥⌘L)")
    }

    func windowDidResize(_ notification: Notification) {
        guard let window else { return }
        updateLayout(for: window.frame.width)
        // A one-step resize (tiling, zoom) flips before the new height exists: place the divider again now.
        if pendingFraction != nil { DispatchQueue.main.async { [weak self] in self?.applyPendingFraction() } }
    }

    func windowWillClose(_ notification: Notification) {
        dismissSheet()
        runnerWindow?.close()
        captureProxyWindow?.close()
        model.closeWorkspace()
        window?.title = "Specly"
        window?.subtitle = ""
        refreshLivePopUps()
        if !SecretStoreChoice.inMemory, let delegate = NSApp.delegate as? AppDelegate, !delegate.isTerminating {
            DispatchQueue.main.async {
                delegate.showWelcome(nil)
            }
        }
    }

    /// Closes the current workspace cleanly and returns the user to the Welcome window (`⇧⌘W`).
    @objc func closeWorkspaceAndShowWelcome(_ sender: Any?) {
        dismissSheet()
        runnerWindow?.close()
        captureProxyWindow?.close()
        model.closeWorkspace()
        window?.title = "Specly"
        window?.subtitle = ""
        refreshLivePopUps()
        window?.orderOut(nil)
        (NSApp.delegate as? AppDelegate)?.showWelcome(nil)
    }

    /// The share of the content split to restore after a layout flip, until the window has settled.
    private var pendingFraction: CGFloat?

    /// Snapshots only: gives the response pane this width beside the request; nil goes back to half.
    func setResponseWidth(_ width: CGFloat?) {
        guard let splitView = contentSplit?.splitView, splitView.isVertical else { return }
        let total = splitView.bounds.width
        splitView.setPosition(width.map { total - $0 - splitView.dividerThickness } ?? (total / 2).rounded(), ofDividerAt: 0)
    }

    private func applyPendingFraction() {
        guard let fraction = pendingFraction, let splitView = contentSplit?.splitView else { return }
        let length = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        guard length > 0 else { return }
        splitView.setPosition((length * fraction).rounded(), ofDividerAt: 0)
        // Keep it for the resize still in progress; a later live resize keeps the user's ratio.
        if window?.inLiveResize != true { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.pendingFraction = nil } }
    }

    private func host<V: View>(_ view: V) -> NSHostingController<some View> {
        let controller = NSHostingController(rootView: view.speclyTheme())
        controller.sizingOptions = []
        return controller
    }

    /// Mounts the Zero-CLS reload conflict banner and reload toast stack as floating overlays
    /// over the content split so neither ever shifts pane geometry.
    private func installReloadOverlays() {
        guard let hostView = contentSplit?.view else { return }

        let bannerView = AnyView(
            ReloadConflictBanner(model: model, onReview: { [weak self] in
                self?.presentReloadConflict()
            })
            .speclyTheme()
        )
        let bannerHost = PassThroughHostingView(rootView: bannerView) { [weak model] in
            model?.pendingReloadConflict != nil
        }
        bannerHost.sizingOptions = [.intrinsicContentSize]
        bannerHost.translatesAutoresizingMaskIntoConstraints = false
        hostView.addSubview(bannerHost)

        let toastView = AnyView(
            ReloadToastOverlay(center: model.reloadToasts)
                .speclyTheme()
        )
        let toastHost = PassThroughHostingView(rootView: toastView) { [weak model] in
            !(model?.reloadToasts.items.isEmpty ?? true)
        }
        toastHost.sizingOptions = [.intrinsicContentSize]
        toastHost.translatesAutoresizingMaskIntoConstraints = false
        hostView.addSubview(toastHost)

        NSLayoutConstraint.activate([
            bannerHost.topAnchor.constraint(equalTo: hostView.safeAreaLayoutGuide.topAnchor, constant: Space.m),
            bannerHost.centerXAnchor.constraint(equalTo: hostView.centerXAnchor),
            bannerHost.leadingAnchor.constraint(greaterThanOrEqualTo: hostView.leadingAnchor, constant: Space.l),
            bannerHost.trailingAnchor.constraint(lessThanOrEqualTo: hostView.trailingAnchor, constant: -Space.l),

            toastHost.bottomAnchor.constraint(equalTo: hostView.bottomAnchor),
            toastHost.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
        ])

        reloadBannerHost = bannerHost
        reloadToastHost = toastHost
    }

    private func syncDiskCollectionChrome() {
        guard let diskStore = model.diskStore else { return }
        window?.title = model.live?.title ?? diskStore.collection.name
        window?.subtitle = model.baseURL
        refreshLivePopUps()
    }

    func presentReloadConflictIfNeeded() {
        guard model.pendingReloadConflict != nil, !isShowingSheet else { return }
        presentReloadConflict()
    }

    func presentReloadConflict() {
        guard model.pendingReloadConflict != nil else { return }
        let sheet = ReloadConflictSheet(
            model: model,
            onLater: { [weak self] in self?.dismissSheet() },
            onResolved: { [weak self] in self?.dismissSheet() }
        )
        presentSheet(sheet)
    }

    // MARK: Toolbar

    private enum Item {
        static let environment = NSToolbarItem.Identifier("environment")
        static let identity = NSToolbarItem.Identifier("identity")
        static let sync = NSToolbarItem.Identifier("sync")
        static let paneLayout = NSToolbarItem.Identifier("paneLayout")
        static let openServer = NSToolbarItem.Identifier("openServer")
        static let quickSwitch = NSToolbarItem.Identifier("quickSwitch")
        static let plugins = NSToolbarItem.Identifier("plugins")
        static let variables = NSToolbarItem.Identifier("variables")
        static let cookies = NSToolbarItem.Identifier("cookies")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, Item.environment, Item.identity, .space, Item.variables, Item.cookies, .flexibleSpace, Item.sync, .space, Item.paneLayout, Item.quickSwitch, Item.openServer, Item.plugins]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case Item.environment where model.isLive:
            let item = makeMenuToolbarItem(
                id,
                label: String(localized: "Environment"),
                toolTip: String(localized: "Environment or server base URL (⌘E). Click to switch or add an environment."),
                title: String(localized: "No environment"),
                image: Self.toolbarSymbol("server.rack"))
            environmentMenuItem = item
            refreshLivePopUps()
            return item
        case Item.identity where model.isLive:
            // Live mode picks the identity on the URL bar (`as: admin`), per server; one control per job.
            return nil
        case Item.environment:
            let item = makeMenuToolbarItem(
                id,
                label: String(localized: "Environment"),
                toolTip: String(localized: "Environment (⌘E). The dot shows local, staging or production."),
                title: model.environment.name,
                image: EnvironmentKind(name: model.environment.name, isProduction: model.environment.isProduction).dot)
            environmentMenuItem = item
            refreshMockEnvironmentMenu()
            return item
        case Item.identity:
            let item = makeMenuToolbarItem(
                id,
                label: String(localized: "Account"),
                toolTip: String(localized: "Account the request is sent as"),
                title: model.identity.name,
                image: Self.toolbarSymbol(model.identity.name == "guest" ? "person.crop.circle.badge.questionmark" : "person.crop.circle"))
            identityMenuItem = item
            refreshMockIdentityMenu()
            return item
        case Item.sync:
            return hostedItem(id, label: String(localized: "Spec sync"), toolTip: String(localized: "Whether this collection matches the latest spec"), view: SpecSyncPill(model: model, onOpenChanges: { [weak self] in self?.showSpecChanged() }))
        case Item.openServer:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = String(localized: "Open server")
            item.toolTip = String(localized: "Open an API by its server address (⌘O)")
            item.image = NSImage(systemSymbolName: "link.badge.plus", accessibilityDescription: String(localized: "Open server"))
            item.paletteLabel = String(localized: "Open server")
            item.target = self
            item.action = #selector(openServer(_:))
            item.isBordered = true
            return item
        case Item.plugins:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = String(localized: "Plugins")
            item.paletteLabel = String(localized: "Plugins")
            item.toolTip = String(localized: "Extensions & Plugins (Capture Proxy, Code Snippets, Manage Plugins)")
            item.image = NSImage(systemSymbolName: "puzzlepiece.extension", accessibilityDescription: String(localized: "Plugins"))
            item.isBordered = true
            item.showsIndicator = false
            let menu = NSMenu(title: String(localized: "Plugins"))
            menu.delegate = self
            pluginsMenu = menu
            item.menu = menu
            return item
        case Item.variables where model.isLive:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = String(localized: "Variables")
            item.paletteLabel = String(localized: "Variables")
            item.toolTip = String(localized: "Variables on this server and account (⌥⌘V)")
            item.image = NSImage(systemSymbolName: "curlybraces", accessibilityDescription: String(localized: "Variables"))
            item.target = self
            item.action = #selector(showVariables(_:))
            item.isBordered = true
            return item
        case Item.cookies where model.isLive:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = String(localized: "Cookies")
            item.paletteLabel = String(localized: "Cookies")
            item.toolTip = String(localized: "Manage cookies for the active session (⌥⌘K)")
            item.image = NSImage(systemSymbolName: "tray.full", accessibilityDescription: String(localized: "Cookies"))
            item.target = self
            item.action = #selector(showCookies(_:))
            item.isBordered = true
            return item
        case Item.paneLayout:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = String(localized: "Layout")
            item.paletteLabel = String(localized: "Response Layout")
            item.target = self
            item.action = #selector(toggleResponseLayout(_:))
            item.isBordered = true
            layoutToolbarItem = item
            refreshLayoutToolbarItem()
            return item
        case Item.quickSwitch:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = String(localized: "Quick switch")
            item.toolTip = String(localized: "Find a request (⌘K)")
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: String(localized: "Quick switch"))
            item.target = self
            item.action = #selector(quickSwitch(_:))
            item.isBordered = true
            return item
        default:
            return nil
        }
    }

    private static func toolbarSymbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    private func makeMenuToolbarItem(
        _ id: NSToolbarItem.Identifier,
        label: String,
        toolTip: String,
        title: String,
        image: NSImage?
    ) -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: id)
        item.label = label
        item.paletteLabel = label
        item.toolTip = toolTip
        item.title = title
        item.image = image
        item.isBordered = true
        item.showsIndicator = true
        item.menu = NSMenu(title: label)
        return item
    }

    /// Live mode: the menu lists the open disk collection's environments or the spec's base URLs.
    /// Uses native `NSMenuToolbarItem` so macOS 14-26 renders a consistent toolbar bezel and never
    /// falls back to a square push button or disables environment creation when 0 environments exist.
    func refreshLivePopUps() {
        guard model.isLive, let item = environmentMenuItem else { return }
        let menu = NSMenu(title: String(localized: "Environment"))

        if let diskStore = model.diskStore {
            let environments = diskStore.collection.environments
            if environments.isEmpty {
                item.title = String(localized: "No environment")
                item.image = Self.toolbarSymbol("server.rack")
                let current = NSMenuItem(title: String(localized: "No environment"), action: #selector(noopMenuItem(_:)), keyEquivalent: "")
                current.target = self
                current.state = .on
                current.image = Self.toolbarSymbol("server.rack")
                menu.addItem(current)
                menu.addItem(.separator())
                let addNew = NSMenuItem(title: String(localized: "New Environment…"), action: #selector(selectEnvironmentMenuItem(_:)), keyEquivalent: "")
                addNew.target = self
                addNew.representedObject = Self.addCustomEnvironmentSentinel
                addNew.image = Self.toolbarSymbol("plus")
                menu.addItem(addNew)
                item.menu = menu
                item.isEnabled = true
                return
            }

            let activeEnv = environments.first(where: { $0.name == model.baseURL }) ?? environments.first
            if let activeEnv {
                let isProd = activeEnv.name.lowercased().contains("prod")
                let kind = EnvironmentKind(name: activeEnv.name, isProduction: isProd)
                item.title = activeEnv.name
                item.image = kind.dot
            }
            for env in environments {
                let isProd = env.name.lowercased().contains("prod")
                let kind = EnvironmentKind(name: env.name, isProduction: isProd)
                let row = NSMenuItem(title: env.name, action: #selector(selectEnvironmentMenuItem(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = env.name
                let baseValue = env.variables.first { $0.name == "baseUrl" }?.value
                row.toolTip = baseValue.map { "\(env.name) · \($0)" } ?? "\(kind.title) · \(env.name)"
                row.image = kind.dot
                row.state = env.name == activeEnv?.name ? .on : .off
                menu.addItem(row)
            }
            menu.addItem(.separator())
            let addNew = NSMenuItem(title: String(localized: "New Environment…"), action: #selector(selectEnvironmentMenuItem(_:)), keyEquivalent: "")
            addNew.target = self
            addNew.representedObject = Self.addCustomEnvironmentSentinel
            addNew.image = Self.toolbarSymbol("plus")
            menu.addItem(addNew)
            let manage = NSMenuItem(title: String(localized: "Manage Environments…"), action: #selector(switchEnvironment(_:)), keyEquivalent: "e")
            manage.keyEquivalentModifierMask = .command
            manage.target = self
            manage.image = Self.toolbarSymbol("slider.horizontal.3")
            menu.addItem(manage)
            item.menu = menu
            item.isEnabled = true
            return
        }

        let urls = model.liveServerURLs
        if urls.isEmpty {
            item.title = String(localized: "No API open")
            item.image = Self.toolbarSymbol("server.rack")
            let openServer = NSMenuItem(title: String(localized: "Open Server…"), action: #selector(openServer(_:)), keyEquivalent: "o")
            openServer.keyEquivalentModifierMask = .command
            openServer.target = self
            openServer.image = Self.toolbarSymbol("link.badge.plus")
            menu.addItem(openServer)
            item.menu = menu
            item.isEnabled = true
            return
        }

        let activeURL = urls.first(where: { $0 == model.baseURL }) ?? urls.first ?? ""
        let activeTitle = activeURL.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "http · ")
        item.title = activeTitle
        item.image = EnvironmentKind(baseURL: activeURL).dot

        for url in urls {
            let title = url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "http · ")
            let kind = EnvironmentKind(baseURL: url)
            let row = NSMenuItem(title: title, action: #selector(selectEnvironmentMenuItem(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = url
            row.toolTip = "\(kind.title) · \(url)"
            row.image = kind.dot
            row.state = url == activeURL ? .on : .off
            menu.addItem(row)
        }
        menu.addItem(.separator())
        let custom = NSMenuItem(title: String(localized: "Custom Server…"), action: #selector(selectEnvironmentMenuItem(_:)), keyEquivalent: "")
        custom.target = self
        custom.representedObject = Self.addCustomEnvironmentSentinel
        custom.image = Self.toolbarSymbol("plus")
        menu.addItem(custom)
        item.menu = menu
        item.isEnabled = true
    }

    private func refreshMockEnvironmentMenu() {
        guard !model.isLive, let item = environmentMenuItem else { return }
        let activeKind = EnvironmentKind(name: model.environment.name, isProduction: model.environment.isProduction)
        item.title = model.environment.name
        item.image = activeKind.dot
        let menu = NSMenu(title: String(localized: "Environment"))
        for (index, environment) in MockData.environments.enumerated() {
            let kind = EnvironmentKind(name: environment.name, isProduction: environment.isProduction)
            let row = NSMenuItem(title: environment.name, action: #selector(selectMockEnvironmentItem(_:)), keyEquivalent: "")
            row.target = self
            row.tag = index
            row.image = kind.dot
            row.toolTip = kind.title
            row.state = environment == model.environment ? .on : .off
            menu.addItem(row)
        }
        item.menu = menu
        item.isEnabled = true
    }

    private func refreshMockIdentityMenu() {
        guard !model.isLive, let item = identityMenuItem else { return }
        item.title = model.identity.name
        item.image = Self.toolbarSymbol(model.identity.name == "guest" ? "person.crop.circle.badge.questionmark" : "person.crop.circle")
        let menu = NSMenu(title: String(localized: "Account"))
        for (index, identity) in MockData.identities.enumerated() {
            let row = NSMenuItem(title: identity.name, action: #selector(selectMockIdentityItem(_:)), keyEquivalent: "")
            row.target = self
            row.tag = index
            row.image = Self.toolbarSymbol(identity.name == "guest" ? "person.crop.circle.badge.questionmark" : "person.crop.circle")
            row.toolTip = identity.detail
            row.state = identity == model.identity ? .on : .off
            menu.addItem(row)
        }
        item.menu = menu
        item.isEnabled = true
    }

    private static let addCustomEnvironmentSentinel = "__specly_add_custom_env__"

    @objc private func noopMenuItem(_ sender: NSMenuItem) {}

    @objc private func selectEnvironmentMenuItem(_ sender: NSMenuItem) {
        guard model.isLive, let value = sender.representedObject as? String else { return }
        if value == Self.addCustomEnvironmentSentinel {
            presentSwitchEnvironment(startCreating: true)
            return
        }
        model.selectEnvironment(value)
        window?.subtitle = model.baseURL
        refreshLivePopUps()
    }

    @objc private func selectMockEnvironmentItem(_ sender: NSMenuItem) {
        guard !model.isLive, MockData.environments.indices.contains(sender.tag) else { return }
        model.environment = MockData.environments[sender.tag]
        refreshMockEnvironmentMenu()
    }

    @objc private func selectMockIdentityItem(_ sender: NSMenuItem) {
        guard !model.isLive, MockData.identities.indices.contains(sender.tag) else { return }
        model.identity = MockData.identities[sender.tag]
        refreshMockIdentityMenu()
    }

    private func hostedItem<V: View>(_ id: NSToolbarItem.Identifier, label: String, toolTip: String, view: V) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.paletteLabel = label
        item.toolTip = toolTip
        let hosting = NSHostingView(rootView: view.speclyTheme())
        hosting.sizingOptions = [.intrinsicContentSize]
        item.view = hosting
        item.isBordered = id != Item.sync
        return item
    }

    // MARK: Actions (also reached from the menu through the responder chain)

    @objc func send(_ sender: Any?) { model.send() }

    @objc func sendAndSaveResponse(_ sender: Any?) { model.sendAndSaveResponse() }

    @objc func sendAndCopyForAI(_ sender: Any?) { model.sendAndCopyForAI() }

    @objc func sendAndCompareWithPrevious(_ sender: Any?) { model.sendAndCompareWithPrevious() }

    @objc func saveResponse(_ sender: Any?) {
        NotificationCenter.default.post(name: .speclySaveResponse, object: nil)
    }

    @objc func stop(_ sender: Any?) { model.cancelSend() }

    @objc func showCollectionsModule(_ sender: Any?) {
        if sidebarItem?.isCollapsed == true { sidebarItem?.isCollapsed = false }
        SpeclyHaptics.alignment()
        withMotion(Motion.glide) { model.sidebarModule = .collections }
    }

    @objc func showEnvironmentsModule(_ sender: Any?) {
        if sidebarItem?.isCollapsed == true { sidebarItem?.isCollapsed = false }
        SpeclyHaptics.alignment()
        withMotion(Motion.glide) { model.sidebarModule = .environments }
    }

    @objc func showHistoryModule(_ sender: Any?) {
        if sidebarItem?.isCollapsed == true { sidebarItem?.isCollapsed = false }
        SpeclyHaptics.alignment()
        withMotion(Motion.glide) { model.sidebarModule = .history }
    }

    @objc func toggleResponseLayout(_ sender: Any?) {
        SpeclyHaptics.alignment()
        AppSettings.shared.responseLayout = AppSettings.shared.responseLayout == .right ? .bottom : .right
    }

    @objc func setResponseLayoutRight(_ sender: Any?) {
        AppSettings.shared.responseLayout = .right
    }

    @objc func setResponseLayoutBottom(_ sender: Any?) {
        AppSettings.shared.responseLayout = .bottom
    }

    @objc func openServer(_ sender: Any?) {
        presentOpenServer(instant: false)
    }

    func presentOpenServer(instant: Bool, midProbe: Bool = false, url: String? = nil, autoStart: Bool = false) {
        openServerModel.reset()
        if let url { openServerModel.url = url }
        if autoStart { openServerModel.start() }
        if instant { openServerModel.start(instant: true) }
        if midProbe { openServerModel.showMidProbe() }
        let view = OpenServerSheet(
            model: openServerModel,
            onClose: { [weak self] in self?.dismissSheet() },
            onOpen: { [weak self] in self?.openFoundAPI() })
        presentSheet(view)
    }

    /// Opens the Open Server sheet preloaded with a local OpenAPI/Swagger file.
    func presentOpenLocalSpec(at url: URL) {
        openServerModel.openLocalSpec(at: url)
        let view = OpenServerSheet(
            model: openServerModel,
            onClose: { [weak self] in self?.dismissSheet() },
            onOpen: { [weak self] in self?.openFoundAPI() })
        presentSheet(view)
    }

    /// Opens a YAML collection folder from disk and updates the window chrome.
    func openFolder(at url: URL) {
        do {
            try openDiskCollectionOrThrow(at: url)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not open collection folder")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: String(localized: "OK"))
            if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
        }
    }

    func openDiskCollectionOrThrow(at url: URL) throws {
        try model.openDiskCollection(at: url)
        window?.title = model.live?.title ?? url.lastPathComponent
        window?.subtitle = model.baseURL
        refreshLivePopUps()
    }

    /// Sheet to create a new empty YAML collection folder on disk.
    func presentNewCollection() {
        let view = NewCollectionSheet(
            onCreate: { [weak self] root, name, firstRequest in
                guard let self else { return }
                try self.model.createDiskCollection(at: root, name: name, firstRequest: firstRequest)
                self.window?.title = self.model.live?.title ?? name
                self.window?.subtitle = self.model.baseURL
                self.refreshLivePopUps()
            },
            onClose: { [weak self] in self?.dismissSheet() })
        presentSheet(view)
    }

    /// Sheet to add a new request (`⌘N`) to the currently open YAML collection.
    func presentNewRequest(defaultFolder explicitFolder: String? = nil) {
        guard let diskStore = model.diskStore else {
            presentNewCollection()
            return
        }
        let inferredFolder = model.selectedRequestID.contains("/")
            ? model.selectedRequestID.split(separator: "/").dropLast().joined(separator: "/")
            : ""
        let defaultFolder = explicitFolder ?? inferredFolder
        let view = NewRequestSheet(
            folders: diskStore.folderPaths,
            defaultFolder: defaultFolder,
            onCreate: { [weak self] name, method, url, folder in
                try self?.model.addDiskRequest(name: name, method: method, url: url, folder: folder)
            },
            onCreateFullRequest: { [weak self] request, folder in
                try self?.model.addDiskRequest(request, folder: folder)
            },
            onClose: { [weak self] in self?.dismissSheet() })
        presentSheet(view)
    }

    @objc func presentNewRequestAction(_ sender: Any?) {
        let folder = (sender as? NSMenuItem)?.representedObject as? String
        presentNewRequest(defaultFolder: folder)
    }

    @objc func presentNewFolderAction(_ sender: Any?) {
        guard model.diskStore != nil else {
            presentNewCollection()
            return
        }
        let parent = (sender as? NSMenuItem)?.representedObject as? String ?? ""
        let view = NewFolderSheet(
            defaultParent: parent,
            onCreate: { [weak self] path in
                try self?.model.addDiskFolder(path: path)
            },
            onClose: { [weak self] in self?.dismissSheet() })
        presentSheet(view)
    }

    @objc func showImportCurl(_ sender: Any?) {
        showImport(kind: .curl)
    }

    @objc func duplicateRequestAction(_ sender: Any?) {
        guard model.diskStore != nil else { NSSound.beep(); return }
        let id = (sender as? NSMenuItem)?.representedObject as? String ?? model.selectedRequestID
        guard !id.isEmpty else { NSSound.beep(); return }
        do {
            try model.duplicateDiskRequest(id: id)
        } catch {
            NSSound.beep()
        }
    }

    @objc func deleteRequestAction(_ sender: Any?) {
        guard model.diskStore != nil else { NSSound.beep(); return }
        let id = (sender as? NSMenuItem)?.representedObject as? String ?? model.selectedRequestID
        guard !id.isEmpty else { NSSound.beep(); return }
        do {
            try model.deleteDiskRequest(id: id)
        } catch {
            NSSound.beep()
        }
    }

    /// Request > Edit Request… (`⌥⌘E`): updates name, method, and URL of the selected disk request.
    @objc func editRequest(_ sender: Any?) {
        guard let diskStore = model.diskStore,
              let entry = diskStore.request(id: model.selectedRequestID) else {
            NSSound.beep()
            return
        }
        let view = EditRequestSheet(
            initialName: entry.request.name,
            initialMethod: entry.request.method,
            initialURL: entry.request.url,
            onSave: { [weak self] name, method, url in
                try self?.model.updateSelectedDiskRequest(name: name, method: method, url: url)
            },
            onClose: { [weak self] in self?.dismissSheet() })
        presentSheet(view)
    }

    /// Request > Switch Environment… (`⌘E`): switches environment for the open collection or server.
    @objc func switchEnvironment(_ sender: Any?) {
        presentSwitchEnvironment(startCreating: false)
    }

    func presentSwitchEnvironment(startCreating: Bool) {
        if !model.isLive {
            let options = MockData.environments.map { env in
                SwitchEnvironmentSheet.Option(
                    id: env.name,
                    title: env.name,
                    subtitle: env.isProduction ? String(localized: "Production environment") : "",
                    kind: EnvironmentKind(name: env.name, isProduction: env.isProduction))
            }
            presentSheet(SwitchEnvironmentSheet(
                options: options,
                currentID: model.environment.name,
                canCreateEnvironment: false,
                onSelect: { [weak self] name in
                    guard let self, let match = MockData.environments.first(where: { $0.name == name }) else { return }
                    self.model.environment = match
                    self.refreshMockEnvironmentMenu()
                },
                onClose: { [weak self] in self?.dismissSheet() }))
            return
        }
        if let diskStore = model.diskStore {
            let options = diskStore.collection.environments.map { env in
                let baseValue = env.variables.first { $0.name == "baseUrl" }?.value
                let countText = String(localized: "\(env.variables.count) variables")
                let subtitle = baseValue.map { "\($0) · \(countText)" } ?? countText
                return SwitchEnvironmentSheet.Option(
                    id: env.name,
                    title: env.name,
                    subtitle: subtitle,
                    kind: EnvironmentKind(name: env.name, isProduction: env.name.lowercased().contains("prod")))
            }
            presentSheet(SwitchEnvironmentSheet(
                options: options,
                currentID: model.baseURL,
                canCreateEnvironment: true,
                startCreating: startCreating,
                onSelect: { [weak self] name in
                    guard let self else { return }
                    self.model.selectEnvironment(name)
                    self.window?.subtitle = self.model.baseURL
                    self.refreshLivePopUps()
                },
                onCreate: { [weak self] name, baseURL in
                    guard let self else { return }
                    try self.model.addDiskEnvironment(named: name, baseURL: baseURL)
                    self.window?.subtitle = self.model.baseURL
                    self.refreshLivePopUps()
                },
                onClose: { [weak self] in self?.dismissSheet() }))
            return
        }
        let urls = model.liveServerURLs
        guard !urls.isEmpty else { NSSound.beep(); return }
        let options = urls.map { url in
            SwitchEnvironmentSheet.Option(
                id: url,
                title: url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "http · "),
                subtitle: url,
                kind: EnvironmentKind(baseURL: url))
        }
        presentSheet(SwitchEnvironmentSheet(
            options: options,
            currentID: model.baseURL,
            canCreateEnvironment: true,
            startCreating: startCreating,
            nameOptional: true,
            createButtonTitle: String(localized: "Custom Server"),
            createSectionTitle: String(localized: "Custom server URL"),
            createConfirmTitle: String(localized: "Use Server"),
            onSelect: { [weak self] url in
                guard let self else { return }
                self.model.selectEnvironment(url)
                self.window?.subtitle = self.model.baseURL
                self.refreshLivePopUps()
            },
            onCreate: { [weak self] _, baseURL in
                guard let self else { return }
                try self.model.addLiveCustomServer(baseURL ?? "")
                self.window?.subtitle = self.model.baseURL
                self.refreshLivePopUps()
            },
            onClose: { [weak self] in self?.dismissSheet() }))
    }

    /// Saves the currently open Live OpenAPI spec into a `format: 1` Git YAML collection folder
    /// with `{{baseUrl}}` on every request and one environment per server.
    @objc func saveAsCollection(_ sender: Any?) {
        if model.isDiskCollection, let diskStore = model.diskStore {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "Save Collection Here")
            panel.message = String(localized: "Choose a destination folder to save a YAML copy of \(diskStore.collection.name).")
            guard panel.runModal() == .OK, let selected = panel.url else { return }
            do {
                let fm = FileManager.default
                let entries = (try? fm.contentsOfDirectory(atPath: selected.path).filter { !$0.hasPrefix(".") }) ?? []
                let target: URL
                if entries.isEmpty {
                    target = selected
                } else {
                    let base = DiskCollectionStore.sanitiseFileName(diskStore.collection.name, fallback: "collection", reserved: [])
                    var candidate = selected.appendingPathComponent(base, isDirectory: true)
                    var suffix = 2
                    while fm.fileExists(atPath: candidate.path) {
                        candidate = selected.appendingPathComponent("\(base)-\(suffix)", isDirectory: true)
                        suffix += 1
                    }
                    target = candidate
                }
                try model.exportOpenDiskCollection(to: target)
                window?.title = model.live?.title ?? target.lastPathComponent
                window?.subtitle = model.baseURL
                refreshLivePopUps()
                model.reloadToasts.push(
                    String(localized: "Saved Collection Copy"),
                    detail: target.lastPathComponent,
                    symbol: "folder.badge.plus",
                    tone: .ok,
                    key: "save-as-collection"
                )
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Could not save collection")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
            return
        }
        guard model.isLive, !model.isDiskCollection, let live = model.live, live.hasSpec else {
            NSSound.beep()
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Save Collection Here")
        panel.message = String(localized: "Choose a new or empty folder to save \(live.title) as a YAML collection with {{baseUrl}} and environments.")
        guard panel.runModal() == .OK, let root = panel.url else { return }
        do {
            let built = try model.saveLiveAsCollection(to: root)
            window?.title = built.collection.name
            window?.subtitle = model.baseURL
            refreshLivePopUps()
            model.reloadToasts.push(
                String(localized: "Saved as Collection"),
                detail: String(localized: "\(built.requestCount) requests · \(built.environmentNames.count) env(s) with {{baseUrl}}"),
                symbol: "folder.badge.plus",
                tone: .ok,
                key: "save-as-collection"
            )
        } catch ImportResult.WriteError.folderNotEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Folder is not empty")
            alert.informativeText = String(localized: "Choose a new or empty folder so existing files are not overwritten.")
            alert.runModal()
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not save collection")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    /// Opens the spec Open server found and closes the sheet.
    func openFoundAPI() {
        if let api = openServerModel.api {
            model.open(api, specHeaders: openServerModel.specHeaders(for: api.specURL))
            window?.title = api.title
            window?.subtitle = model.baseURL
            refreshLivePopUps()
        }
        dismissSheet()
        if let tab = pendingImportTab {
            pendingImportTab = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showImport(kind: tab == "curl" ? .curl : tab == "postman-guide" ? .postmanGuide : .postman) }
        }
    }

    @objc func quickSwitch(_ sender: Any?) {
        guard let window else { return }
        quickSwitch.toggle(over: window)
    }

    var quickSwitchPanel: QuickSwitchPanel { quickSwitch }

    @objc func simulateSpecChange(_ sender: Any?) {
        model.simulateSpecChange()
        showSpecChanged()
    }

    func showSpecChanged(staticRows: Bool = false) {
        if model.isLive {
            guard model.pendingSpecChange != nil else { return }
            presentSheet(LiveSpecChangedSheet(model: model, onLater: { [weak self] in self?.dismissSheet() },
                                              onApplied: { [weak self] in self?.dismissSheet() }))
            return
        }
        let view = SpecChangedSheet(
            onLater: { [weak self] in self?.dismissSheet() },
            onApply: { [weak self] in
                self?.model.applySpecChanges()
                self?.dismissSheet()
            },
            staticRows: staticRows)
        presentSheet(view)
    }

    @objc func showDriftWindow(_ sender: Any?) { showDrift() }

    /// File > Import… (⇧⌘I): Postman collection or cURL command, report first.
    @objc func showImport(_ sender: Any?) { showImport(kind: .postman) }

    /// Request > Variables… (⌥⌘V), the toolbar's {} button, or "Set {{name}}…" on a red chip (the menu
    /// item's `representedObject` is the name to add).
    @objc func showVariables(_ sender: Any?) {
        guard model.isLive, model.authStore != nil else { NSSound.beep(); return }
        showVariables(adding: (sender as? NSMenuItem)?.representedObject as? String)
    }

    func showVariables(adding name: String?) {
        presentSheet(VariablesPanel(model: model, addName: name, onClose: { [weak self] in self?.dismissSheet() }))
    }

    /// Request > Cookies… (⌥⌘K) or the Cookies button: inspects and edits the active session's cookie jar.
    @objc func showCookies(_ sender: Any?) {
        guard model.isLive, model.live != nil || model.authStore != nil else { NSSound.beep(); return }
        presentSheet(CookieManagerSheet(model: model, onClose: { [weak self] in self?.dismissSheet() }))
    }

    func showImport(kind: ImportSheet.Kind) {
        presentSheet(ImportSheet(
            model: model,
            initialKind: kind,
            onOpenCollection: { [weak self] root in
                try self?.openDiskCollectionOrThrow(at: root)
            },
            onClose: { [weak self] in self?.dismissSheet() }))
    }

    /// `--show-import`: shown once, after an API opens.
    var pendingImportTab: String?

    /// Request > Copy as cURL (⌥⇧⌘C): the selected request, auth and unset variables as `{{placeholders}}`.
    @objc func copyAsCurl(_ sender: Any?) {
        if model.copyAsCurl() {
            model.reloadToasts.push(
                String(localized: "Copied cURL"),
                symbol: "terminal",
                tone: .ok,
                key: "copy-curl"
            )
        } else {
            NSSound.beep()
        }
    }

    /// Request > Generate Code… (⌥⌘G): opens the Code Snippets sheet powered by enabled code generator plugins.
    @objc func showCodeSnippets(_ sender: Any?) {
        guard model.codeGenRequest(maskSecrets: true) != nil else { NSSound.beep(); return }
        presentSheet(CodeSnippetsSheet(model: model, onClose: { [weak self] in self?.dismissSheet() }))
    }

    func showDrift() {
        let context: DriftContext
        if model.isLive {
            let method = model.selectedRequest?.method ?? .GET
            let path = model.selectedRequest?.path ?? ""
            if case let .loaded(sample, _) = model.response {
                context = .live(sample: sample, method: method, path: path.isEmpty ? sample.checkedAgainst : path)
            } else {
                context = .emptyLive(method: method, path: path)
            }
        } else {
            context = .mock
        }
        let title = "Spec · \(context.method.rawValue) \(context.path)"
        if let existing = driftWindow {
            existing.title = title
            existing.contentViewController = NSHostingController(rootView: DriftView(context: context).speclyTheme())
        } else {
            driftWindow = makeAuxWindow(title: title, size: NSSize(width: 980, height: 600), view: DriftView(context: context))
        }
        driftWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showTimelineWindow(_ sender: Any?) { showTimeline() }

    @objc func openPluginsSettings(_ sender: Any?) {
        SettingsWindowController.shared.show(tab: "plugins")
    }

    @objc func showCollectionRunner(_ sender: Any?) {
        let folder = (sender as? NSMenuItem)?.representedObject as? String
        showRunner(folder: folder)
    }

    func showRunner(folder: String? = nil) {
        if let existing = runnerWindow {
            existing.show(folder: folder)
        } else {
            let controller = CollectionRunnerWindowController(appModel: model, initialFolder: folder)
            runnerWindow = controller
            controller.show(folder: folder)
        }
    }

    @objc func showCaptureProxy(_ sender: Any?) {
        guard CaptureProxyPluginGuard.isEnabled else { return }
        if let existing = captureProxyWindow {
            existing.show()
        } else {
            let controller = CaptureProxyWindowController(appModel: model)
            captureProxyWindow = controller
            controller.show()
        }
    }

    func showTimeline() {
        if timelineWindow == nil {
            timelineWindow = makeAuxWindow(title: "Timeline · POST /orders", size: NSSize(width: 980, height: 640), view: TimelineScreen())
        }
        timelineWindow?.makeKeyAndOrderFront(nil)
    }

    var auxWindows: (drift: NSWindow?, timeline: NSWindow?) { (driftWindow, timelineWindow) }

    @objc func loadLargeResponse(_ sender: Any?) {
        Task { await model.loadLargeResponse() }
    }

    @objc func setBackendMatching(_ sender: Any?) { model.backend = .matching; model.send() }
    @objc func setBackendDrifting(_ sender: Any?) { model.backend = .drifting; model.send() }

    private func makeAuxWindow<V: View>(title: String, size: NSSize, view: V) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: view.speclyTheme())
        window.setContentSize(size)
        window.center()
        return window
    }

    // MARK: Sheets

    private func presentSheet<V: View>(_ view: V) {
        dismissSheet()
        guard let content = window?.contentViewController else { return }
        let controller = NSHostingController(rootView: view.speclyTheme())
        controller.sizingOptions = [.preferredContentSize]
        sheetController = controller
        content.presentAsSheet(controller)
    }

    func dismissSheet() {
        guard let sheetController, let content = window?.contentViewController else { return }
        content.dismiss(sheetController)
        self.sheetController = nil
    }

    var isShowingSheet: Bool { sheetController != nil }
}

/// Transparent overlay hosting view that forwards pointer events to underlying panes while empty.
private final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
    private let shouldAcceptHit: () -> Bool

    init(rootView: Content, shouldAcceptHit: @escaping () -> Bool) {
        self.shouldAcceptHit = shouldAcceptHit
        super.init(rootView: rootView)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init(rootView: Content) {
        fatalError("Use init(rootView:shouldAcceptHit:)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard shouldAcceptHit() else { return nil }
        return super.hitTest(point)
    }
}

/// Observes `StateToastCenter` inside a SwiftUI body so `StateToastStack` updates live inside `NSHostingView`.
private struct ReloadToastOverlay: View {
    let center: StateToastCenter

    var body: some View {
        StateToastStack(center: center)
    }
}

extension MainWindowController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === pluginsMenu else { return }
        menu.removeAllItems()
        let pm = PluginManager.shared

        if pm.isCaptureProxyEnabled {
            let proxyItem = NSMenuItem(title: String(localized: "Capture Proxy…"), action: #selector(showCaptureProxy(_:)), keyEquivalent: "p")
            proxyItem.keyEquivalentModifierMask = [.command, .option]
            proxyItem.target = self
            proxyItem.image = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: nil)
            menu.addItem(proxyItem)
        }

        if !pm.enabledCodeGenerators().isEmpty {
            let codeItem = NSMenuItem(title: String(localized: "Code Snippets…"), action: #selector(showCodeSnippets(_:)), keyEquivalent: "g")
            codeItem.keyEquivalentModifierMask = [.command, .option]
            codeItem.target = self
            codeItem.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
            menu.addItem(codeItem)
        }

        let runnerItem = NSMenuItem(title: String(localized: "Collection Runner…"), action: #selector(showCollectionRunner(_:)), keyEquivalent: "r")
        runnerItem.keyEquivalentModifierMask = [.command, .shift]
        runnerItem.target = self
        runnerItem.image = NSImage(systemSymbolName: "play.circle", accessibilityDescription: nil)
        menu.addItem(runnerItem)

        let userPlugins = pm.userPlugins.filter(\.isEnabled)
        if !userPlugins.isEmpty {
            menu.addItem(.separator())
            let header = NSMenuItem(title: String(localized: "Active User Plugins"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for plugin in userPlugins {
                let row = NSMenuItem(title: "\(plugin.manifest.name) (v\(plugin.manifest.version))", action: #selector(openPluginsSettings(_:)), keyEquivalent: "")
                row.target = self
                row.image = NSImage(systemSymbolName: "puzzlepiece", accessibilityDescription: nil)
                menu.addItem(row)
            }
        }

        menu.addItem(.separator())
        let manage = NSMenuItem(title: String(localized: "Manage Plugins…"), action: #selector(openPluginsSettings(_:)), keyEquivalent: "")
        manage.target = self
        manage.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
        menu.addItem(manage)
    }
}

extension MainWindowController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(editRequest(_:)):
            return model.isDiskCollection && !model.selectedRequestID.isEmpty
        case #selector(switchEnvironment(_:)):
            return !model.isLive || model.isDiskCollection || !model.liveServerURLs.isEmpty
        case #selector(saveAsCollection(_:)):
            return model.isLive && !model.isDiskCollection && (model.live?.hasSpec == true)
        case #selector(showVariables(_:)):
            return model.isLive && model.authStore != nil
        case #selector(showCookies(_:)):
            return model.isLive && (model.live != nil || model.authStore != nil)
        case #selector(copyAsCurl(_:)):
            return model.isLive && model.currentDraft != nil
        case #selector(showCodeSnippets(_:)):
            return model.codeGenRequest(maskSecrets: true) != nil
        case #selector(showCollectionRunner(_:)):
            return !model.isLive || model.diskStore != nil || model.live != nil
        case #selector(showCaptureProxy(_:)):
            return CaptureProxyPluginGuard.isEnabled
        default:
            return true
        }
    }
}
