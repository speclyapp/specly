import AppKit
import SwiftUI

/// Entry point. AppKit lifecycle: windows are `NSWindow`s, content is SwiftUI.
@main
enum SpeclyMain {
    @MainActor
    static func main() {
        if AppMCPRunner.runIfRequested() {
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let options = LaunchOptions.parse(CommandLine.arguments)
    lazy var model = AppModel(mode: options.usesMock ? .mock : .live)
    private(set) var mainWindow: MainWindowController?
    private(set) var welcomeWindow: NSWindow?
    private var welcomeSheetController: NSViewController?
    private var welcomeOpenServerModel: OpenServerModel?
    private(set) var onboardingController: OnboardingWindowController?
    private var didFinishLaunching = false
    private var pendingOpenURLs: [URL] = []
    private(set) var isTerminating = false

    /// Test and scripted launches (`--in-memory-secrets`) never take focus from the owner's front app.
    private func activateUnlessScripted() {
        guard !SecretStoreChoice.inMemory else { return }
        NSApp.activate()
    }

    @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.show()
    }

    @objc func showLicenseSettings(_ sender: Any?) {
        SettingsWindowController.shared.open(tab: .license)
        activateUnlessScripted()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        UpdateCoordinator.shared.checkForUpdates(interactive: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if options.keychainSelfTest {
            for line in KeychainSelfTest.run() { print(line) }
            exit(0)
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = MainMenu.build(target: self)
        options.apply()
        // Scripted runs keep their own appearance and accent so screenshots are reproducible.
        let scripted = options.snapshotDirectory != nil || options.liveSnapshotDirectory != nil || options.recordDemoDirectory != nil || options.recordPlaygroundDirectory != nil
        AppSettings.shared.applyAtLaunch(appearanceOverride: scripted || options.appearance != nil,
                                         accentOverride: scripted || options.accent != nil)

        let willShowOnboarding = options.onboardingStep != nil
            || (!AppSettings.shared.onboardingCompleted
                && !options.mock
                && !scripted
                && options.screen != "main"
                && options.openURL == nil)

        if !scripted && !SecretStoreChoice.inMemory && !options.mock {
            CloudSyncCoordinator.shared.startIfEnabled()
        }

        if !scripted && !willShowOnboarding && !SecretStoreChoice.inMemory && AppSettings.shared.checkForUpdatesAutomatically {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard self?.onboardingController?.window?.isVisible != true else { return }
                UpdateCoordinator.shared.checkForUpdates(interactive: false)
            }
        }

        if let directory = options.recordDemoDirectory {
            let recorder = DemoRecorder(delegate: self, directory: directory)
            Task { await recorder.run() }
            return
        }
        if let directory = options.recordPlaygroundDirectory {
            let recorder = DemoRecorder(delegate: self, directory: directory)
            Task { await recorder.runPlaygroundOnly() }
            return
        }
        if let directory = options.snapshotDirectory {
            let runner = SnapshotRunner(delegate: self, directory: directory, captureWindows: options.captureWindows, perfOnly: options.perfOnly, scenes: options.scenes)
            Task { await runner.run() }
            return
        }
        if let directory = options.liveSnapshotDirectory {
            let runner = LiveSnapshotRunner(delegate: self, directory: directory, baseURL: options.liveURL)
            Task { await runner.run() }
            return
        }

        AppSettings.shared.specRefetchOverride = options.specRefetchSeconds
        model.selectOnOpen = options.selectOperation
        didFinishLaunching = true
        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            handleOpenedURLs(urls)
            return
        }
        if let tab = options.settingsTab {
            DispatchQueue.main.async { SettingsWindowController.shared.show(tab: tab) }
        }
        if options.showRunner {
            showMainWindow(nil)
            DispatchQueue.main.async { [weak self] in
                self?.mainWindow?.showRunner()
            }
            activateUnlessScripted()
            return
        }
        if let url = options.openURL, model.isLive {
            showMainWindow(nil)
            mainWindow?.pendingImportTab = options.importTab
            mainWindow?.presentOpenServer(instant: false, url: url, autoStart: true)
            activateUnlessScripted()
            return
        }
        if let stepName = options.onboardingStep {
            let step: OnboardingModel.Step = switch stepName.lowercased() {
            case "howitworks", "2": .howItWorks
            case "livecheck", "3": .liveCheck
            case "connectai", "mcp", "4": .connectAI
            case "ready", "5": .ready
            default: .hero
            }
            ensureOnboarding().showAtStep(step, activate: !SecretStoreChoice.inMemory)
            activateUnlessScripted()
            return
        }
        switch options.screen {
        case "main":
            showMainWindow(nil)
        default:
            let shouldShowOnboarding = !AppSettings.shared.onboardingCompleted
                && !options.mock
                && options.snapshotDirectory == nil
                && options.liveSnapshotDirectory == nil
                && options.openURL == nil
            if shouldShowOnboarding {
                showOnboarding(nil)
            } else {
                showWelcome(nil)
            }
        }
        activateUnlessScripted()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isTerminating = true
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        BuiltInSampleServer.shared.stop()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !didFinishLaunching {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        handleOpenedURLs(urls)
    }

    private func handleOpenedURLs(_ urls: [URL]) {
        if let deepLink = urls.first(where: { $0.scheme?.lowercased() == "specly" }) {
            handleDeepLink(deepLink)
            return
        }
        guard let url = urls.first(where: \.isFileURL) else { return }
        welcomeWindow?.orderOut(nil)
        onboardingController?.dismissSilently()
        showMainWindow(nil)
        activateUnlessScripted()

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return }

        // 1. Folder containing collection.yaml -> open as Specly YAML collection
        if isDir.boolValue {
            if fm.fileExists(atPath: url.appendingPathComponent("collection.yaml").path) {
                mainWindow?.openFolder(at: url)
            } else {
                mainWindow?.presentOpenServer(instant: false, url: url.path, autoStart: true)
            }
            return
        }

        let ext = url.pathExtension.lowercased()

        // 2. Paw / RapidAPI document -> Import sheet (auto-detects .paw)
        if ext == "paw" {
            ImportSheet.launchFile = url
            mainWindow?.showImport(kind: .paw)
            return
        }

        // 3. collection.yaml or request YAML inside a Specly collection folder -> open parent collection
        if ext == "yaml" || ext == "yml" {
            if url.lastPathComponent.lowercased() == "collection.yaml" {
                mainWindow?.openFolder(at: url.deletingLastPathComponent())
                return
            }
            if let root = Self.enclosingSpeclyCollectionRoot(for: url) {
                mainWindow?.openFolder(at: root)
                return
            }
        }

        // 4. Postman v2.x JSON export -> Import sheet (Postman tab)
        if ext == "json", Self.looksLikePostmanCollection(url) {
            ImportSheet.launchFile = url
            mainWindow?.showImport(kind: .postman)
            return
        }

        // 5. OpenAPI / Swagger .yaml / .yml / .json -> Open Server directly against local spec file
        mainWindow?.presentOpenServer(instant: false, url: url.path, autoStart: true)
    }

    private func handleDeepLink(_ url: URL) {
        let host = (url.host ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []

        switch host {
        case "activate", "redeem":
            if let key = queryItems.first(where: { $0.name == "key" })?.value,
               !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LicenseManager.shared.activateAndRecordFeedback(rawKey: key)
            }
            SettingsWindowController.shared.open(tab: .license)
            activateUnlessScripted()
        case "license", "account":
            SettingsWindowController.shared.open(tab: .license)
            activateUnlessScripted()
        case "sync":
            SettingsWindowController.shared.open(tab: .sync)
            activateUnlessScripted()
        default:
            break
        }
    }

    private static func enclosingSpeclyCollectionRoot(for fileURL: URL) -> URL? {
        let fm = FileManager.default
        var dir = fileURL.deletingLastPathComponent()
        for _ in 0..<4 {
            if fm.fileExists(atPath: dir.appendingPathComponent("collection.yaml").path) {
                return dir
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    private static func looksLikePostmanCollection(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4096),
              let text = String(data: head, encoding: .utf8) else { return false }
        return text.contains("schema.getpostman.com") || text.contains("\"_postman_id\"")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWelcome(nil) }
        return true
    }

    // MARK: Windows

    @discardableResult
    func ensureMainWindow() -> MainWindowController {
        if let mainWindow { return mainWindow }
        let controller = MainWindowController(model: model)
        mainWindow = controller
        return controller
    }

    @objc func showMainWindow(_ sender: Any?) {
        welcomeWindow?.orderOut(nil)
        onboardingController?.dismissSilently()
        ensureMainWindow().showWindow(nil)
        ensureMainWindow().window?.makeKeyAndOrderFront(nil)
    }

    @objc func showOnboarding(_ sender: Any?) {
        welcomeWindow?.orderOut(nil)
        ensureOnboarding().showFromStart()
    }

    func ensureOnboarding() -> OnboardingWindowController {
        let controller = onboardingController ?? makeOnboarding()
        onboardingController = controller
        return controller
    }

    @objc func openSampleAPI(_ sender: Any?) {
        welcomeWindow?.orderOut(nil)
        onboardingController?.dismissSilently()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sampleURL = try await BuiltInSampleServer.shared.start()
                self.model.setSampleServerRunning(true, url: sampleURL)
                self.showMainWindow(nil)
                self.mainWindow?.presentOpenServer(instant: false, url: sampleURL.absoluteString, autoStart: true)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Could not start the sample API")
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: String(localized: "OK"))
                alert.runModal()
            }
        }
    }

    private func makeOnboarding() -> OnboardingWindowController {
        OnboardingWindowController(actions: .init(
            onImport: { [weak self] in
                self?.showImportFromAnywhere(nil)
            },
            onSkip: { [weak self] in
                self?.showWelcome(nil)
            },
            onOpenSampleInApp: { [weak self] in
                self?.openSampleAPI(nil)
            },
            onOpenServer: { [weak self] in
                self?.openServerFromAnywhere(nil)
            },
            onOpenFolder: { [weak self] in
                self?.openFolderFromAnywhere(nil)
            },
            onNewCollection: { [weak self] in
                self?.newCollectionFromAnywhere(nil)
            },
            onWindowCloseWithoutAction: { [weak self] in
                guard let self else { return }
                let hasVisibleMain = self.mainWindow?.window?.isVisible == true
                if !hasVisibleMain {
                    self.showWelcome(nil)
                }
            }
        ))
    }

    @objc func showWelcome(_ sender: Any?) {
        let window = welcomeWindow ?? makeWelcome()
        welcomeWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWelcome() -> NSWindow {
        let view = WelcomeView(
            onOpenServer: { [weak self] in
                self?.openServerFromAnywhere(nil)
            },
            onQuickRequest: { [weak self] in
                self?.openScratchpadFromAnywhere(nil)
            },
            onOpenFolder: { [weak self] in
                self?.openFolderFromAnywhere(nil)
            },
            onImport: { [weak self] in
                self?.showImportFromAnywhere(nil)
            },
            onNewCollection: { [weak self] in
                self?.newCollectionFromAnywhere(nil)
            },
            onTrySample: { [weak self] in
                self?.openSampleAPI(nil)
            },
            recents: model.isLive ? nil : MockData.recents,
            recentsStore: RecentsStore.shared,
            onOpenRecent: { [weak self] recent in
                guard let self else { return }
                self.openRecent(recent)
            },
            onOpenICloudCollection: { [weak self] collectionID in
                guard let self else { return }
                self.openICloudCollection(id: collectionID)
            })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 524),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.title = String(localized: "Welcome to Specly")
        window.contentViewController = NSHostingController(rootView: view.speclyTheme())
        window.setContentSize(NSSize(width: 780, height: 524))
        return window
    }

    @objc func toggleSampleServer(_ sender: Any?) {
        if BuiltInSampleServer.shared.baseURL != nil {
            BuiltInSampleServer.shared.stop()
            model.setSampleServerRunning(false)
        } else {
            openSampleAPI(sender)
        }
    }

    func openICloudCollection(id: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let mirrorURL = try await CloudSyncCoordinator.shared.materializeCollection(id: id)
                self.dismissWelcomeSheet()
                let controller = self.ensureMainWindow()
                try controller.openDiskCollectionOrThrow(at: mirrorURL)
                self.showMainWindow(nil)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Could not open iCloud collection")
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: String(localized: "OK"))
                alert.runModal()
            }
        }
    }

    func openRecentFromPalette(_ recent: RecentCollection) {
        openRecent(recent)
    }

    private func openRecent(_ recent: RecentCollection) {
        guard model.isLive else {
            showMainWindow(nil)
            return
        }
        guard let entry = RecentsStore.shared.entry(matching: recent) else {
            showMainWindow(nil)
            mainWindow?.presentOpenServer(instant: false, url: recent.location, autoStart: true)
            return
        }
        switch entry.kind {
        case .server:
            showMainWindow(nil)
            mainWindow?.presentOpenServer(instant: false, url: entry.target, autoStart: true)
        case .folder:
            let folderURL = URL(fileURLWithPath: entry.target, isDirectory: true)
            showMainWindow(nil)
            mainWindow?.openFolder(at: folderURL)
        case .specFile:
            let fileURL = URL(fileURLWithPath: entry.target)
            showMainWindow(nil)
            mainWindow?.presentOpenLocalSpec(at: fileURL)
        }
    }

    // MARK: Welcome window sheet helpers (avoid showing an empty collection window before creation/import)

    private var shouldPresentOnWelcome: Bool {
        mainWindow?.window?.isVisible != true
    }

    private func presentOnWelcome<V: View>(_ view: V) {
        onboardingController?.dismissSilently()
        showWelcome(nil)
        dismissWelcomeSheet()
        guard let content = welcomeWindow?.contentViewController else { return }
        let controller = NSHostingController(rootView: view.speclyTheme())
        controller.sizingOptions = [.preferredContentSize]
        welcomeSheetController = controller
        content.presentAsSheet(controller)
    }

    private func dismissWelcomeSheet() {
        guard let sheet = welcomeSheetController, let content = welcomeWindow?.contentViewController else { return }
        content.dismiss(sheet)
        welcomeSheetController = nil
        welcomeOpenServerModel = nil
    }

    // MARK: Menu actions that need no main window

    @objc func openServerFromAnywhere(_ sender: Any?) {
        if shouldPresentOnWelcome {
            let serverModel = OpenServerModel(isLive: model.isLive)
            welcomeOpenServerModel = serverModel
            let view = OpenServerSheet(
                model: serverModel,
                onClose: { [weak self] in self?.dismissWelcomeSheet() },
                onOpen: { [weak self] in
                    guard let self else { return }
                    let foundAPI = serverModel.api
                    let headers = foundAPI.map { serverModel.specHeaders(for: $0.specURL) } ?? []
                    self.dismissWelcomeSheet()
                    if let foundAPI {
                        let controller = self.ensureMainWindow()
                        self.model.open(foundAPI, specHeaders: headers)
                        controller.window?.title = foundAPI.title
                        controller.window?.subtitle = self.model.baseURL
                        controller.refreshLivePopUps()
                        self.showMainWindow(nil)
                    }
                }
            )
            presentOnWelcome(view)
            return
        }
        showMainWindow(nil)
        mainWindow?.presentOpenServer(instant: false)
    }

    @objc func openFolderFromAnywhere(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Open Folder")
        panel.message = String(localized: "Choose a Specly YAML collection folder containing collection.yaml.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let controller = ensureMainWindow()
        controller.openFolder(at: url)
        showMainWindow(nil)
    }

    @objc func openScratchpadFromAnywhere(_ sender: Any?) {
        do {
            try model.openScratchpad()
            dismissWelcomeSheet()
            let controller = ensureMainWindow()
            controller.window?.title = model.live?.title ?? String(localized: "Scratchpad")
            controller.window?.subtitle = model.baseURL
            controller.refreshLivePopUps()
            showMainWindow(nil)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not open Scratchpad")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc func newCollectionFromAnywhere(_ sender: Any?) {
        if shouldPresentOnWelcome {
            let view = NewCollectionSheet(
                onCreate: { [weak self] root, name, firstRequest in
                    guard let self else { return }
                    try self.model.createDiskCollection(at: root, name: name, firstRequest: firstRequest)
                    self.dismissWelcomeSheet()
                    let controller = self.ensureMainWindow()
                    controller.window?.title = self.model.live?.title ?? name
                    controller.window?.subtitle = self.model.baseURL
                    controller.refreshLivePopUps()
                    self.showMainWindow(nil)
                },
                onClose: { [weak self] in self?.dismissWelcomeSheet() }
            )
            presentOnWelcome(view)
            return
        }
        showMainWindow(nil)
        mainWindow?.presentNewCollection()
    }

    @objc func newRequestFromAnywhere(_ sender: Any?) {
        if model.isDiskCollection, mainWindow?.window?.isVisible == true {
            showMainWindow(nil)
            mainWindow?.presentNewRequest()
        } else {
            newCollectionFromAnywhere(sender)
        }
    }

    @objc func showImportFromAnywhere(_ sender: Any?) {
        if shouldPresentOnWelcome {
            let view = ImportSheet(
                model: model,
                initialKind: .postman,
                onOpenCollection: { [weak self] root in
                    guard let self else { return }
                    let controller = self.ensureMainWindow()
                    try controller.openDiskCollectionOrThrow(at: root)
                    self.dismissWelcomeSheet()
                    self.showMainWindow(nil)
                },
                onClose: { [weak self] in self?.dismissWelcomeSheet() }
            )
            presentOnWelcome(view)
            return
        }
        showMainWindow(nil)
        mainWindow?.showImport(kind: .postman)
    }

    @objc func toggleGlassFallback(_ sender: Any?) {
        Theme.shared.glassMode = Theme.shared.glassMode == .automatic ? .forceFallback : .automatic
    }

    @objc func toggleSimulatedSolid(_ sender: Any?) {
        Theme.shared.simulateSolidSurfaces.toggle()
    }

    @objc func selectAccent(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let choice = AccentChoice(rawValue: raw) else { return }
        Theme.shared.accentChoice = choice
    }

    @objc func selectAppearance(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: NSApp.appearance = NSAppearance(named: .aqua)
        case 2: NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    @objc func showAbout(_ sender: Any?) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.7.0"
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Specly",
            .applicationVersion: version,
        ])
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleGlassFallback(_:)):
            item.state = Theme.shared.glassMode == .forceFallback ? .on : .off
        case #selector(toggleSimulatedSolid(_:)):
            item.state = Theme.shared.simulateSolidSurfaces ? .on : .off
        case #selector(selectAccent(_:)):
            item.state = (item.representedObject as? String) == Theme.shared.accentChoice.rawValue ? .on : .off
        default:
            break
        }
        return true
    }
}
