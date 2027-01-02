import AppKit

/// Native menu bar. Window-level commands go to the first responder, so they reach the key
/// `MainWindowController` through the responder chain.
@MainActor
enum MainMenu {
    private static var shortcutMenuItems: [AppSettings.ShortcutAction: NSMenuItem] = [:]

    static func build(target: AppDelegate) -> NSMenu {
        shortcutMenuItems = [:]
        let main = NSMenu()
        main.addItem(submenu(appMenu(target)))
        main.addItem(submenu(fileMenu(target)))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(requestMenu(includePrototype: target.model.mode == .mock, target: target)))
        main.addItem(submenu(viewMenu(target)))
        let window = windowMenu()
        main.addItem(submenu(window))
        NSApp.windowsMenu = window
        let help = NSMenu(title: String(localized: "Help"))
        help.addItem(item("Show Welcome Tour", #selector(AppDelegate.showOnboarding(_:)), target: target))
        main.addItem(submenu(help))
        NSApp.helpMenu = help
        applyCustomShortcuts()
        return main
    }

    static func applyCustomShortcuts() {
        let settings = AppSettings.shared
        for (action, menuItem) in shortcutMenuItems {
            if let custom = settings.shortcut(for: action) {
                menuItem.keyEquivalent = custom.menuKeyEquivalent
                menuItem.keyEquivalentModifierMask = custom.modifiers
            } else {
                menuItem.keyEquivalent = ""
                menuItem.keyEquivalentModifierMask = []
            }
        }
    }

    private static func register(_ item: NSMenuItem, for action: AppSettings.ShortcutAction) -> NSMenuItem {
        shortcutMenuItems[action] = item
        return item
    }

    private static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// Menu item whose title comes from the String Catalog.
    private static func item(_ title: String.LocalizationValue, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        item(verbatim: String(localized: title), action, key, modifiers, target: target)
    }

    /// Menu item whose title is already localized.
    private static func item(verbatim title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }

    private static func appMenu(_ target: AppDelegate) -> NSMenu {
        let menu = NSMenu(title: "Specly")
        menu.addItem(item("About Specly", #selector(AppDelegate.showAbout(_:)), target: target))
        menu.addItem(item("Check for Updates…", #selector(AppDelegate.checkForUpdates(_:)), target: target))
        menu.addItem(item("Manage License…", #selector(AppDelegate.showLicenseSettings(_:)), target: target))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(AppDelegate.showSettings(_:)), ",", target: target))
        menu.addItem(.separator())
        let services = NSMenuItem(title: String(localized: "Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: String(localized: "Services"))
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        menu.addItem(services)
        menu.addItem(.separator())
        menu.addItem(item("Hide Specly", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Quit Specly", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    private static func fileMenu(_ target: AppDelegate) -> NSMenu {
        let menu = NSMenu(title: String(localized: "File"))
        menu.addItem(item("New Request…", #selector(AppDelegate.newRequestFromAnywhere(_:)), "n", target: target))
        menu.addItem(register(item("Quick Request (Scratchpad)", #selector(AppDelegate.openScratchpadFromAnywhere(_:)), "n", [.command, .option], target: target), for: .quickRequest))
        menu.addItem(item("New Collection…", #selector(AppDelegate.newCollectionFromAnywhere(_:)), "n", [.command, .shift], target: target))
        menu.addItem(.separator())
        menu.addItem(item("Open Server…", #selector(AppDelegate.openServerFromAnywhere(_:)), "o", target: target))
        menu.addItem(item("Open Folder…", #selector(AppDelegate.openFolderFromAnywhere(_:)), "o", [.command, .shift], target: target))
        menu.addItem(item("Import…", #selector(AppDelegate.showImportFromAnywhere(_:)), "i", [.command, .shift], target: target))
        menu.addItem(item("Save as Collection…", #selector(MainWindowController.saveAsCollection(_:)), "s", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("Welcome Window", #selector(AppDelegate.showWelcome(_:)), "1", [.command, .shift], target: target))
        menu.addItem(item("Collection Window", #selector(AppDelegate.showMainWindow(_:)), "0", [.command, .shift], target: target))
        menu.addItem(.separator())
        menu.addItem(item("Back to Welcome…", #selector(MainWindowController.closeWorkspaceAndShowWelcome(_:)), "w", [.command, .shift]))
        menu.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Edit"))
        menu.addItem(item("Undo", Selector(("undo:")), "z"))
        menu.addItem(item("Redo", Selector(("redo:")), "z", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Cut", #selector(NSText.cut(_:)), "x"))
        menu.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        menu.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        menu.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
        menu.addItem(.separator())
        let find = item("Find…", #selector(NSTextView.performFindPanelAction(_:)), "f")
        find.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        menu.addItem(find)
        let next = item("Find Next", #selector(NSTextView.performFindPanelAction(_:)), "g")
        next.tag = Int(NSFindPanelAction.next.rawValue)
        menu.addItem(next)
        return menu
    }

    private static func requestMenu(includePrototype: Bool, target: AppDelegate) -> NSMenu {
        let menu = NSMenu(title: String(localized: "Request"))
        menu.addItem(register(item("Send", #selector(MainWindowController.send(_:)), "\r"), for: .sendRequest))
        menu.addItem(item("Send and Save Response…", #selector(MainWindowController.sendAndSaveResponse(_:)), "\r", [.command, .option]))
        menu.addItem(item("Send and Copy for AI", #selector(MainWindowController.sendAndCopyForAI(_:))))
        menu.addItem(item("Send and Compare with Previous", #selector(MainWindowController.sendAndCompareWithPrevious(_:))))
        menu.addItem(item("Stop", #selector(MainWindowController.stop(_:)), "."))
        menu.addItem(item("Run Collection…", #selector(MainWindowController.showCollectionRunner(_:)), "r", [.command, .shift]))
        menu.addItem(item("Capture Proxy…", #selector(MainWindowController.showCaptureProxy(_:)), "p", [.command, .option]))
        menu.addItem(register(item("Start / Stop Sample API", #selector(AppDelegate.toggleSampleServer(_:)), "m", [.command, .option], target: target), for: .toggleSampleServer))
        menu.addItem(item("Edit Request…", #selector(MainWindowController.editRequest(_:)), "e", [.command, .option]))
        menu.addItem(register(item("Command Palette…", #selector(MainWindowController.quickSwitch(_:)), "k"), for: .commandPalette))
        menu.addItem(item("Switch Environment…", #selector(MainWindowController.switchEnvironment(_:)), "e"))
        menu.addItem(item("Variables…", #selector(MainWindowController.showVariables(_:)), "v", [.command, .option]))
        menu.addItem(item("Cookies…", #selector(MainWindowController.showCookies(_:)), "k", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("Spec Drift for Response", #selector(MainWindowController.showDriftWindow(_:)), "d", [.command, .shift]))
        menu.addItem(item("Show Timeline", #selector(MainWindowController.showTimelineWindow(_:)), "t", [.command, .shift]))
        menu.addItem(item("Save Response…", #selector(MainWindowController.saveResponse(_:)), "s", [.command, .shift]))
        menu.addItem(item("Copy as cURL", #selector(MainWindowController.copyAsCurl(_:)), "c", [.command, .option, .shift]))
        menu.addItem(item("Generate Code…", #selector(MainWindowController.showCodeSnippets(_:)), "g", [.command, .option]))
        #if DEBUG
        if includePrototype {
            menu.addItem(.separator())
            let demo = NSMenu(title: String(localized: "Prototype"))
            demo.addItem(item("Backend Matches Spec", #selector(MainWindowController.setBackendMatching(_:)), "1", [.command, .option]))
            demo.addItem(item("Backend Drifts From Spec", #selector(MainWindowController.setBackendDrifting(_:)), "2", [.command, .option]))
            demo.addItem(item("Simulate Spec Change", #selector(MainWindowController.simulateSpecChange(_:)), "3", [.command, .option]))
            demo.addItem(item("Load 5 MB Response", #selector(MainWindowController.loadLargeResponse(_:)), "4", [.command, .option]))
            menu.addItem(submenu(demo))
        }
        #endif
        return menu
    }

    private static func viewMenu(_ target: AppDelegate) -> NSMenu {
        let menu = NSMenu(title: String(localized: "View"))
        menu.addItem(register(item("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]), for: .toggleSidebar))
        menu.addItem(item("Collections", #selector(MainWindowController.showCollectionsModule(_:)), "1"))
        menu.addItem(item("Environments", #selector(MainWindowController.showEnvironmentsModule(_:)), "2"))
        menu.addItem(item("History", #selector(MainWindowController.showHistoryModule(_:)), "3"))
        menu.addItem(.separator())
        menu.addItem(item("Toggle Response Layout (Right / Bottom)", #selector(MainWindowController.toggleResponseLayout(_:)), "l", [.command, .option]))
        menu.addItem(item("Response on Right", #selector(MainWindowController.setResponseLayoutRight(_:))))
        menu.addItem(item("Response at Bottom", #selector(MainWindowController.setResponseLayoutBottom(_:))))
        menu.addItem(item("Customize Toolbar…", #selector(NSWindow.runToolbarCustomizationPalette(_:))))
        menu.addItem(.separator())
        // JSON tools, through the responder chain: the response viewer folds and filters, the
        // body editor formats. ⇧⌘F is Filter in the response and Format in the body editor
        // (only the one under focus is enabled).
        menu.addItem(item("Fold", #selector(JSONTextView.foldJSON(_:)), String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)), [.command, .option]))
        menu.addItem(item("Unfold", #selector(JSONTextView.unfoldJSON(_:)), String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)), [.command, .option]))
        menu.addItem(item("Fold All", #selector(JSONTextView.foldAllJSON(_:)), String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)), [.command, .option, .shift]))
        menu.addItem(item("Unfold All", #selector(JSONTextView.unfoldAllJSON(_:)), String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)), [.command, .option, .shift]))
        menu.addItem(item("Filter Response…", #selector(JSONTextView.filterResponse(_:)), "f", [.command, .shift]))
        menu.addItem(item("Format JSON Body", #selector(TemplateTextView.formatJSONBody(_:)), "f", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Force Liquid Glass Fallback (macOS 14-15 look)", #selector(AppDelegate.toggleGlassFallback(_:)), "g", [.command, .option, .control], target: target))
        menu.addItem(item("Simulate Reduce Transparency", #selector(AppDelegate.toggleSimulatedSolid(_:)), target: target))
        let accent = NSMenu(title: String(localized: "Accent"))
        for choice in AccentChoice.allCases {
            let entry = item(verbatim: choice.title, #selector(AppDelegate.selectAccent(_:)), target: target)
            entry.representedObject = choice.rawValue
            accent.addItem(entry)
        }
        menu.addItem(submenu(accent))
        let appearance = NSMenu(title: String(localized: "Appearance"))
        for (index, title) in [String(localized: "System"), String(localized: "Light"), String(localized: "Dark")].enumerated() {
            let entry = item(verbatim: title, #selector(AppDelegate.selectAppearance(_:)), target: target)
            entry.tag = index
            appearance.addItem(entry)
        }
        menu.addItem(submenu(appearance))
        menu.addItem(.separator())
        menu.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }
}
