import AppKit
import Foundation
import Observation
import SpeclyAuth
import SpeclyCore
import SpeclyHTTP
import SpeclyImport
import SpeclyOpenAPI
import SpeclyScript

/// State of the main window. Live mode drives the real core (discovery, transport, validator);
/// mock mode (`--mock`, `--snapshot`) keeps the prototype's fixed content.
@MainActor
@Observable
final class AppModel {
    enum Mode { case live, mock }

    enum ResponseState {
        case idle
        case sending
        case loaded(ResponseDisplay, JSONDocument)
        /// The transport failed: DNS, TLS, timeout, refused... `code` is `TransportError.Code`.
        case failed(code: String, message: String, url: String)
        /// Live Server-Sent Events (`text/event-stream`) stream.
        case streaming(SSEStreamSession)
        /// The 5 MB performance body.
        case large(JSONDocument, LargeJSON.Result, loadSeconds: Double)
    }

    enum ResponseTab: String, CaseIterable, Hashable {
        case body, headers, timeline, spec, tests, console

        var title: String {
            switch self {
            case .body: "Body"
            case .headers: "Headers"
            case .timeline: "Timeline"
            case .spec: "Spec"
            case .tests: "Tests"
            case .console: "Console"
            }
        }
    }

    enum RequestTab: String, CaseIterable, Hashable {
        case params, headers, auth, body, schema, captures, tests

        var title: String {
            switch self {
            case .params: "Params"
            case .headers: "Headers"
            case .auth: "Auth"
            case .body: "Body"
            case .schema: "Schema"
            case .captures: "Captures"
            case .tests: "Tests"
            }
        }
    }

    enum SidebarModule: String, CaseIterable, Hashable {
        case collections, environments, history

        var title: String {
            switch self {
            case .collections: String(localized: "Collections")
            case .environments: String(localized: "Environments")
            case .history: String(localized: "History")
            }
        }

        var shortTitle: String {
            switch self {
            case .collections: String(localized: "API")
            case .environments: String(localized: "Envs")
            case .history: String(localized: "History")
            }
        }

        var symbol: String {
            switch self {
            case .collections: "square.stack.3d.up"
            case .environments: "server.rack"
            case .history: "clock.arrow.circlepath"
            }
        }

        var activeSymbol: String {
            switch self {
            case .collections: "square.stack.3d.up.fill"
            case .environments: "server.rack"
            case .history: "clock.arrow.circlepath"
            }
        }
    }

    enum PostSendAction: Equatable {
        case none
        case saveResponse
        case copyForAI
        case compareWithPrevious
    }

    enum SpecSync: Equatable {
        /// Mock mode only: a fixed label.
        case inSync(ago: String)
        /// Live: the first check after opening is running.
        case checking
        /// Live: the last real check found the same operations, at this time.
        case checked(at: Date)
        /// The spec has changed operations waiting for review.
        case changed(count: Int)
        /// Live: the last check, or a send, could not reach the server or read the spec.
        case notChecked(SpecRefetchFailure)
        /// Live: the open collection links no spec, so there is nothing to check.
        case notLinked
    }

    let mode: Mode
    var selectedRequestID: String = "getUser" {
        didSet {
            guard mode == .live, oldValue != selectedRequestID else { return }
            ensureDraft()
            // Each request keeps its own last response; another request's body is never shown.
            response = responses[selectedRequestID] ?? .idle
            syncWebSocketDraftContext()
        }
    }
    var backend: BackendMode = .drifting
    var response: ResponseState = .idle
    var responseTab: ResponseTab = .body
    var requestTab: RequestTab = .params
    var environment: EnvironmentItem = MockData.environments[0]
    var identity: IdentityItem = MockData.identities[1]
    var specSync: SpecSync = .inSync(ago: "2 min ago")
    var specChangesApplied = false
    /// Text in the sidebar filter field.
    var sidebarFilter = ""
    /// Active left sidebar module (Collections, Environments, History).
    var sidebarModule: SidebarModule = .collections
    /// Text in the History sidebar filter field.
    var historyFilter = ""
    /// Currently selected row in the History sidebar module.
    var selectedHistoryID: UUID?
    /// Persisted request history metadata and in-memory recent response snapshots.
    let historyStore: RequestHistoryStore
    /// Callback invoked when the user switches environment from the sidebar module so window chrome stays synced.
    @ObservationIgnored var onEnvironmentSelected: (() -> Void)?
    /// Standalone JSON Schemas in mock/in-memory mode (live mode persists via `authStore`).
    var customSchemas: [String: String] = [:]
    /// Pending secondary action attached to a split-button `Send ▾` invocation.
    private var pendingPostSendAction: PostSendAction = .none
    /// Sidebar tag groups the user collapsed.
    var collapsedGroups: Set<String> = []
    private var lastSendResult: SpecStatus?

    // MARK: Live state

    /// The opened spec and its in-memory collection. `nil` until Open server or Open folder succeeds.
    var live: LiveAPI?
    /// Open YAML collection folder on disk (`File > Open Folder…`, `New Collection`), nil for server-only OpenAPI mode.
    private(set) var diskStore: DiskCollectionStore?
    /// True when the open workspace is backed by a YAML collection folder on disk.
    var isDiskCollection: Bool { diskStore != nil }
    /// Window-level toast stack for collection reload notifications.
    let reloadToasts = StateToastCenter()
    /// Active reload conflict waiting for user resolution in `ReloadConflictSheet`.
    var pendingReloadConflict: PendingReloadConflict?
    /// Watches the open disk collection folder for outside YAML changes.
    let reloadCoordinator = CollectionReloadCoordinator()
    /// Subscribes to remote CloudKit Private DB pulls for the currently open disk collection.
    var cloudSyncTask: Task<Void, Never>?
    /// Hooks for `MainWindowController` to open the conflict sheet or refresh chrome after reload.
    @ObservationIgnored var onReloadConflictDetected: (() -> Void)?
    @ObservationIgnored var onDiskCollectionReloaded: (() -> Void)?
    /// Live spec checks (``startSpecChecks()``): the loop, the validators of the copy in use, the headers the
    /// first open used (sent again to the spec's origin only), and a change waiting for review.
    var specCheckTask: Task<Void, Never>?
    var specValidators: SpecValidators?
    var specHeaders: [HTTPHeader] = []
    /// The spec fetched from the URL an open disk collection links, kept while the collection is edited or reloaded.
    var linkedSpec: (url: URL, parsed: ParsedSpec)?
    var pendingSpecChange: PendingSpecChange?
    /// The authorize URL of a browser sign-in in progress (OAuth 2 authorization code), for "Open again" and Cancel.
    var awaitingBrowser: URL?
    /// The session of the send in flight, so Cancel can stop a browser sign-in.
    var activeSession: AuthSession?
    /// Base URL requests go to; one of `live.baseURLs`.
    var baseURL = ""
    /// Edited requests by row id, created from the spec on first selection.
    var drafts: [String: RequestDraft] = [:]
    /// Values captured with `scope: run`: in memory for this API until it is closed or the app quits.
    var runVariables = RunVariables()
    /// What each request's captures did on its last send (or Save as variable).
    var captureRuns: [String: CaptureRun] = [:]
    /// Sandboxed QuickJS-NG runner shared across live sends.
    @ObservationIgnored let scriptRunner = ScriptRunner()
    /// Last pre-request and post-response script results per request.
    var scriptRuns: [String: ScriptRunSummary] = [:]
    /// Save as variable was chosen on a response value: the sheet asking for its name and scope.
    var saveVariable: SaveVariableRequest?
    /// Last status code and spec result per row.
    private var lastResults: [String: (status: Int, spec: SpecStatus)] = [:]
    private var sendTask: Task<Void, Never>?
    /// Last response per row (live), so switching requests shows each one's own result.
    var responses: [String: ResponseState] = [:]
    /// Rolling in-memory ring buffer of redacted response snapshots (most recent first) for Response Diff.
    var responseSnapshots: [ResponseSnapshot] = []
    /// Pinned baseline snapshot per endpoint key so switching environments compares immediately.
    var pinnedBaselines: [String: ResponseSnapshot] = [:]
    /// Latest recorded snapshot ID per request ID.
    var currentResponseSnapshotIDs: [String: UUID] = [:]
    /// Protocol toggle for the dedicated WebSocket workbench pane.
    var isWebSocketMode = false
    /// Active WebSocket workbench session.
    var webSocketSession = WebSocketSession()
    /// Auth settings of the opened spec: levels, environments, identities (live).
    private(set) var authStore: AuthSettingsStore?
    /// Where secrets go: the Keychain (`dev.specly.secrets`), or memory only with `--in-memory-secrets`
    /// and in scripted runs (``SecretStoreChoice``).
    var secrets: SecretStore = SecretStoreChoice.shared
    /// Token state and cookie jar per (spec, server, identity).
    private var authSessions = AuthSessions(transport: NIOHTTPTransport(), secrets: InMemorySecretStore())
    /// Sessions used since the last config change, so their cached tokens (in the Keychain) can
    /// be dropped with them.
    private var usedSessionKeys: Set<AuthSessionKey> = []

    private func session(for key: AuthSessionKey) async -> AuthSession {
        usedSessionKeys.insert(key)
        return await authSessions.session(for: key)
    }
    /// Which level the Auth tab edits; Set up points it at the level it filled.
    var authEditorLevel: AuthLevel = .request

    init(mode: Mode = .live) {
        self.mode = mode
        self.historyStore = RequestHistoryStore(seedMock: mode == .mock)
        if mode == .live { selectedRequestID = "" }
    }

    var isLive: Bool { mode == .live }

    var isSending: Bool {
        switch response {
        case .sending: true
        case let .streaming(session): session.status.isActive
        default: false
        }
    }

    /// Groups shown in the sidebar, with the live status of the selected request.
    var groups: [RequestGroup] {
        if mode == .live {
            guard let live else { return [] }
            return live.groups.map { group in
                var group = group
                group.items = group.items.map { item in
                    var item = item
                    if let result = lastResults[item.id] {
                        item.lastStatus = result.status
                        item.status = result.spec
                    }
                    return item
                }
                return group
            }
        }
        let base = specChangesApplied ? MockData.groupsAfterSpecChange : MockData.groups
        guard let lastSendResult else { return base }
        return base.map { group in
            var group = group
            group.items = group.items.map { item in
                var item = item
                if item.id == "getUser" { item.status = lastSendResult }
                return item
            }
            return group
        }
    }

    /// Sidebar groups after the filter field; empty groups are hidden.
    var filteredGroups: [RequestGroup] {
        let query = sidebarFilter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return groups }
        return groups.compactMap { group in
            var group = group
            group.items = group.items.filter {
                "\($0.method.rawValue) \($0.path) \($0.title ?? "") \(group.tag)".lowercased().contains(query)
            }
            return group.items.isEmpty ? nil : group
        }
    }

    var selectedRequest: RequestItem? {
        groups.lazy.flatMap(\.items).first { $0.id == selectedRequestID }
    }

    /// The first path segment every request shares (`/api`), or "" (also in mock mode and
    /// for a single request). The sidebar shows it once in its header.
    var sharedPathPrefix: String { mode == .live ? (live?.sharedPathPrefix ?? "") : "" }

    var endpointCount: Int { groups.reduce(0) { $0 + $1.items.count } }

    // MARK: Actions

    /// Sends the selected request: for real in live mode, to the fake backend in mock mode.
    /// `instant` skips the mock network delay (snapshots).
    func send(instant: Bool = false) {
        if mode == .live {
            sendLive()
            return
        }
        response = .sending
        let mode = backend
        Task { @MainActor in
            if !instant { try? await Task.sleep(for: .milliseconds(380)) }
            let baseSample = MockData.response(for: mode)
            let customSchema = self.currentCustomSchema.trimmingCharacters(in: .whitespacesAndNewlines)
            let sample: ResponseDisplay
            let document: JSONDocument
            if !customSchema.isEmpty {
                (sample, document) = ExchangePresenter.revalidate(display: baseSample, schemaText: customSchema)
            } else {
                sample = baseSample
                document = JSONDocument(text: baseSample.body, annotations: baseSample.annotations)
            }
            let spec: SpecStatus = sample.issues.isEmpty ? .ok : .bad
            self.lastSendResult = spec
            self.recordResponseSnapshot(for: self.selectedRequestID, sample: sample)
            let item = self.selectedRequest
            let path = item?.path ?? "/users/{id}"
            self.historyStore.record(
                operationID: self.selectedRequestID,
                method: item?.method ?? .GET,
                path: path,
                url: "http://\(MockData.serverURL)\(path)",
                title: item?.title,
                environmentName: self.environment.name,
                statusCode: sample.statusCode,
                durationMs: sample.durationMs,
                sizeBytes: sample.sizeBytes,
                specStatus: spec,
                snapshot: (sample, document)
            )
            withMotion(Motion.fast) {
                self.response = .loaded(sample, document)
            }
            self.completePostSendAction(with: sample)
        }
    }

    // MARK: Live actions

    /// Shows a spec found by Open server (or a local OpenAPI file): builds the collection and selects the first request.
    func open(_ api: LiveAPI, specHeaders: [HTTPHeader] = []) {
        sendTask?.cancel()
        stopWatchingDiskCollection()
        stopObservingCloudSync()
        diskStore = nil
        linkedSpec = nil
        live = api
        self.specHeaders = specHeaders
        specValidators = nil
        pendingSpecChange = nil
        drafts = [:]
        runVariables = RunVariables()
        captureRuns = [:]
        scriptRuns = [:]
        lastResults = [:]
        responses = [:]
        responseSnapshots = []
        pinnedBaselines = [:]
        currentResponseSnapshotIDs = [:]
        collapsedGroups = []
        baseURL = api.baseURLs.first ?? ""
        authStore = AuthSettingsStore(source: api.specURL, secrets: secrets)
        authSessions = AuthSessions(transport: NIOHTTPTransport(), secrets: secrets, options: Self.sessionOptions())
        usedSessionKeys = []
        activeCookieCount = 0
        authEditorLevel = .request
        selectedRequestID = api.groups.first?.items.first?.id ?? ""
        // `--select "METHOD /path"` (manual and AX checks).
        if let wanted = selectOnOpen,
           let id = api.operations.first(where: { "\($0.value.method.rawValue.uppercased()) \($0.value.path)" == wanted })?.key {
            selectedRequestID = id
        }
        ensureDraft()
        response = .idle
        responseTab = .body
        if mode == .live {
            if api.specURL.isFileURL {
                RecentsStore.shared.recordSpecFile(name: api.title, fileURL: api.specURL)
            } else {
                RecentsStore.shared.recordServer(name: api.title, url: api.sourceURL)
            }
        }
        // No made-up "just now": the pill says In sync only after a real check.
        startSpecChecks()
    }

    /// Closes the currently open API or disk collection cleanly so the user can return to the Welcome screen.
    func closeWorkspace() {
        sendTask?.cancel()
        stopWatchingDiskCollection()
        stopObservingCloudSync()
        stopSpecChecks()
        BuiltInSampleServer.shared.stop()
        isSampleServerRunning = false
        diskStore = nil
        linkedSpec = nil
        live = nil
        specHeaders = []
        specValidators = nil
        pendingSpecChange = nil
        drafts = [:]
        runVariables = RunVariables()
        captureRuns = [:]
        scriptRuns = [:]
        lastResults = [:]
        responses = [:]
        responseSnapshots = []
        pinnedBaselines = [:]
        currentResponseSnapshotIDs = [:]
        collapsedGroups = []
        baseURL = ""
        authStore = nil
        usedSessionKeys = []
        activeCookieCount = 0
        selectedRequestID = ""
        response = .idle
        responseTab = .body
    }

    /// Opens an existing YAML collection folder on disk using `SpeclyCore.CollectionReader`.
    func openDiskCollection(at root: URL) throws {
        let store = try DiskCollectionStore.open(at: root)
        activateDiskStore(store)
        if mode == .live {
            RecentsStore.shared.recordFolder(name: store.collection.name, folderURL: root)
        }
    }

    /// Whether the built-in local Sample/Mock API server is currently running.
    var isSampleServerRunning: Bool = false

    /// Syncs `isSampleServerRunning` with `BuiltInSampleServer.shared` and posts a status toast when changed.
    func setSampleServerRunning(_ running: Bool, url: URL? = nil, announce: Bool = true) {
        isSampleServerRunning = running
        guard announce else { return }
        if running {
            reloadToasts.push(
                String(localized: "Sample API server running"),
                detail: url?.absoluteString,
                symbol: "bolt.horizontal.circle.fill",
                tone: .ok,
                key: "sample-server"
            )
        } else {
            reloadToasts.push(
                String(localized: "Sample API server stopped"),
                symbol: "stop.circle.fill",
                tone: .neutral,
                key: "sample-server"
            )
        }
    }

    /// Default local Scratchpad collection folder (`~/Library/Application Support/dev.specly.app/Scratchpad`)
    /// so users can test ad-hoc URLs or cURL commands in 1 click without choosing a folder first.
    static var scratchpadURL: URL {
        if SecretStoreChoice.inMemory {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("specly-scratchpad-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("dev.specly.app", isDirectory: true)
            .appendingPathComponent("Scratchpad", isDirectory: true)
    }

    /// Opens (or initializes on first use) the built-in YAML Scratchpad collection for instant URL/cURL testing.
    func openScratchpad() throws {
        let root = Self.scratchpadURL
        let collectionFile = root.appendingPathComponent(CollectionFiles.collectionFileName)
        if FileManager.default.fileExists(atPath: collectionFile.path) {
            try openDiskCollection(at: root)
        } else {
            let starter = SpeclyCore.Request(
                name: "quick-request",
                method: "GET",
                url: "https://httpbin.org/get"
            )
            try createDiskCollection(at: root, name: "Scratchpad", firstRequest: starter)
        }
    }

    /// Writes a copy of the currently open disk collection into a chosen folder (e.g. a Git repo) and switches to it.
    func exportOpenDiskCollection(to root: URL) throws {
        guard let diskStore else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "no collection folder is open")
        }
        var copy = diskStore.collection
        if copy.name == "Scratchpad", !root.lastPathComponent.isEmpty {
            copy.name = root.lastPathComponent
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try CollectionWriter().write(copy, to: root)
        try openDiskCollection(at: root)
    }

    /// Creates a new empty YAML collection folder on disk (`collection.yaml` + optional starter request) and opens it.
    func createDiskCollection(at root: URL, name: String, firstRequest: SpeclyCore.Request? = nil) throws {
        let store = try DiskCollectionStore.createEmpty(at: root, name: name, firstRequest: firstRequest)
        activateDiskStore(store)
        if mode == .live {
            RecentsStore.shared.recordFolder(name: store.collection.name, folderURL: root)
        }
    }

    private func activateDiskStore(_ store: DiskCollectionStore) {
        sendTask?.cancel()
        stopSpecChecks()
        let flat = store.flattened()
        diskStore = store
        linkedSpec = nil
        live = diskLiveAPI(for: store, groups: flat.groups)
        specHeaders = []
        specValidators = nil
        pendingSpecChange = nil
        drafts = [:]
        runVariables = RunVariables()
        captureRuns = [:]
        scriptRuns = [:]
        lastResults = [:]
        responses = [:]
        responseSnapshots = []
        pinnedBaselines = [:]
        currentResponseSnapshotIDs = [:]
        collapsedGroups = []
        baseURL = store.activeEnvironmentName ?? ""
        authStore = AuthSettingsStore(collection: store.collection, secrets: secrets,
                                      requests: flat.requests, folders: flat.folders,
                                      onSave: { [weak self] in self?.persistAuthStoreToDisk() })
        authSessions = AuthSessions(transport: NIOHTTPTransport(), secrets: secrets, options: Self.sessionOptions())
        usedSessionKeys = []
        activeCookieCount = 0
        authEditorLevel = .request
        selectedRequestID = flat.groups.first?.items.first?.id ?? ""
        ensureDraft()
        response = .idle
        responseTab = .body
        startSpecChecks()
        startWatchingDiskCollection(store)
        startObservingCloudSync()
    }

    /// Materializes a synced iCloud collection into its local YAML mirror folder and opens it.
    func openICloudCollection(id: String) async throws {
        let mirrorURL = try await CloudSyncCoordinator.shared.materializeCollection(id: id)
        try openDiskCollection(at: mirrorURL)
    }

    func replaceDiskStore(_ store: DiskCollectionStore) {
        diskStore = store
    }

    func rebuildAuthStoreForDisk(
        _ store: DiskCollectionStore,
        requests: [DiskCollectionStore.RequestEntry],
        folders: [DiskCollectionStore.FolderEntry]
    ) {
        authStore = AuthSettingsStore(
            collection: store.collection,
            secrets: secrets,
            requests: requests,
            folders: folders,
            onSave: { [weak self] in self?.persistAuthStoreToDisk() }
        )
    }

    private func persistAuthStoreToDisk() {
        guard let diskStore, let authStore else { return }
        performDiskSelfWrite {
            try? diskStore.sync(from: authStore)
        }
    }

    private func refreshDiskLiveAPI() {
        guard let diskStore else { return }
        live = diskLiveAPI(for: diskStore, groups: diskStore.flattened().groups)
    }

    /// A disk collection as the panes see it: its own requests, plus the linked spec once that has been read.
    func diskLiveAPI(for store: DiskCollectionStore, groups: [RequestGroup]) -> LiveAPI {
        let source = store.linkedSpecSource
        let parsed: ParsedSpec? = switch source {
        case .file?: store.loadLinkedLocalSpec()?.parsed
        case let .url(url)?: linkedSpec?.url == url ? linkedSpec?.parsed : nil
        case nil: nil
        }
        return LiveAPI(collection: store.collection, rootURL: store.rootURL, groups: groups,
                       parsedSpec: parsed, specURL: source?.location)
    }

    /// Adds a new request to the open disk collection, saves its YAML file, and selects it.
    @discardableResult
    func addDiskRequest(name: String, method: String, url: String, folder: String? = nil) throws -> String {
        guard let diskStore else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "no collection folder is open")
        }
        let id = try performDiskSelfWrite {
            try diskStore.addRequest(name: name, method: method, url: url, folderPath: folder)
        }
        refreshDiskLiveAPI()
        selectedRequestID = id
        ensureDraft()
        return id
    }

    /// Adds a fully populated `SpeclyCore.Request` (for example from the Capture Proxy) to the open
    /// disk collection, saves its YAML file, refreshes the sidebar, and selects it.
    @discardableResult
    func addDiskRequest(_ request: SpeclyCore.Request, folder: String? = nil) throws -> String {
        guard let diskStore else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "no collection folder is open")
        }
        let id = try performDiskSelfWrite {
            try diskStore.addRequest(request, folderPath: folder)
        }
        refreshDiskLiveAPI()
        selectedRequestID = id
        ensureDraft()
        return id
    }

    /// Creates a new folder in the open disk collection and refreshes the sidebar.
    @discardableResult
    func addDiskFolder(path: String) throws -> String {
        guard let diskStore else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "no collection folder is open")
        }
        let folderPath = try performDiskSelfWrite {
            try diskStore.addFolder(path: path)
        }
        refreshDiskLiveAPI()
        return folderPath
    }

    /// Duplicates a request in the open disk collection and selects the copy.
    @discardableResult
    func duplicateDiskRequest(id: String) throws -> String {
        guard let diskStore else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "no collection folder is open")
        }
        let copyID = try performDiskSelfWrite {
            try diskStore.duplicateRequest(id: id)
        }
        if let authStore {
            if let auth = authStore.settings.operations[id] {
                authStore.settings.operations[copyID] = auth
            }
            if let vars = authStore.settings.operationVariables?[id] {
                var all = authStore.settings.operationVariables ?? [:]
                all[copyID] = vars
                authStore.settings.operationVariables = all
            }
            if let caps = authStore.settings.captures?[id] {
                var all = authStore.settings.captures ?? [:]
                all[copyID] = caps
                authStore.settings.captures = all
            }
            if let scripts = authStore.settings.operationScripts?[id] {
                var all = authStore.settings.operationScripts ?? [:]
                all[copyID] = scripts
                authStore.settings.operationScripts = all
            }
            if let schema = authStore.settings.operationSchemas?[id] {
                var all = authStore.settings.operationSchemas ?? [:]
                all[copyID] = schema
                authStore.settings.operationSchemas = all
            }
        }
        refreshDiskLiveAPI()
        selectedRequestID = copyID
        ensureDraft()
        return copyID
    }

    /// Deletes a request from the open disk collection, removes its YAML file, and selects a neighbour.
    func deleteDiskRequest(id: String) throws {
        guard let diskStore, !id.isEmpty else { return }
        let nextSelection: String = {
            if selectedRequestID != id { return selectedRequestID }
            if let down = neighbourRequest(of: id, down: true), down != id { return down }
            if let up = neighbourRequest(of: id, down: false), up != id { return up }
            return ""
        }()
        try performDiskSelfWrite {
            try diskStore.deleteRequest(id: id)
        }
        drafts.removeValue(forKey: id)
        responses.removeValue(forKey: id)
        lastResults.removeValue(forKey: id)
        captureRuns.removeValue(forKey: id)
        scriptRuns.removeValue(forKey: id)
        refreshDiskLiveAPI()
        selectedRequestID = nextSelection
        ensureDraft()
    }

    /// Updates the selected disk request's name, method, and URL on disk and refreshes its draft.
    func updateSelectedDiskRequest(name: String, method: String, url: String) throws {
        guard let diskStore, !selectedRequestID.isEmpty else { return }
        let oldID = selectedRequestID
        let newID = try performDiskSelfWrite {
            try diskStore.updateRequestMetadata(id: oldID, name: name, method: method, url: url)
        }
        if newID != oldID {
            if let oldResp = responses.removeValue(forKey: oldID) { responses[newID] = oldResp }
            if let oldRes = lastResults.removeValue(forKey: oldID) { lastResults[newID] = oldRes }
            if let oldCap = captureRuns.removeValue(forKey: oldID) { captureRuns[newID] = oldCap }
            if let oldScr = scriptRuns.removeValue(forKey: oldID) { scriptRuns[newID] = oldScr }
            if let authStore {
                if let auth = authStore.settings.operations.removeValue(forKey: oldID) { authStore.settings.operations[newID] = auth }
                if let vars = authStore.settings.operationVariables?.removeValue(forKey: oldID) {
                    var all = authStore.settings.operationVariables ?? [:]
                    all[newID] = vars
                    authStore.settings.operationVariables = all
                }
                if let caps = authStore.settings.captures?.removeValue(forKey: oldID) {
                    var all = authStore.settings.captures ?? [:]
                    all[newID] = caps
                    authStore.settings.captures = all
                }
                if let scripts = authStore.settings.operationScripts?.removeValue(forKey: oldID) {
                    var all = authStore.settings.operationScripts ?? [:]
                    all[newID] = scripts
                    authStore.settings.operationScripts = all
                }
            }
            drafts.removeValue(forKey: oldID)
        }
        refreshDiskLiveAPI()
        if let updated = diskStore.request(id: newID)?.request {
            drafts[newID] = RequestDraft(operationID: newID, diskRequest: updated)
        }
        selectedRequestID = newID
    }

    /// All server base URLs available in Live Mode: spec-declared servers plus any saved custom overrides.
    var liveServerURLs: [String] {
        var out = live?.baseURLs ?? []
        for custom in authStore?.customServers ?? [] where !out.contains(custom) {
            out.append(custom)
        }
        return out
    }

    /// Switches the active environment (disk collection) or base URL (OpenAPI server).
    func selectEnvironment(_ name: String) {
        if let diskStore {
            diskStore.selectEnvironment(name)
            baseURL = diskStore.activeEnvironmentName ?? name
        } else {
            baseURL = name
        }
        onEnvironmentSelected?()
        Task { await refreshTokenStatus() }
    }

    /// Resolves the actual target URL string (for example `https://rauhuyhung.com` or `http://localhost:3000`)
    /// for Production Guard checks, avoiding misclassifying disk environment names like `"Default"`.
    var effectiveTargetURLForGuard: String {
        if let diskStore {
            if let activeEnv = diskStore.activeEnvironment,
               let baseVar = activeEnv.variables.first(where: {
                   let key = $0.name.lowercased()
                   return key == "baseurl" || key == "base_url" || key == "host"
               }),
               let value = baseVar.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
            if let raw = currentDraft?.diskURLTemplate?.trimmingCharacters(in: .whitespacesAndNewlines),
               raw.contains("://") {
                return raw
            }
            return ""
        }
        return baseURL
    }

    /// Adds a custom base URL in Live Mode (persisted per spec) and switches to it immediately.
    @discardableResult
    func addLiveCustomServer(_ rawURL: String) throws -> String {
        let normalized: String
        if let authStore {
            normalized = try authStore.addCustomServer(rawURL)
        } else {
            normalized = try AuthSettingsStore.normalizeCustomServerURL(rawURL)
        }
        baseURL = normalized
        Task { await refreshTokenStatus() }
        return normalized
    }

    /// Saves the currently open Live OpenAPI spec as a `format: 1` Git YAML collection folder
    /// with `{{baseUrl}}` on every request, environments from all servers, and an offline spec copy.
    @discardableResult
    func saveLiveAsCollection(to root: URL) throws -> OpenAPICollectionBuilder.BuildResult {
        guard let live, live.hasSpec else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "no OpenAPI spec is open")
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: root.path) {
            let entries = (try? fm.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }) ?? []
            guard entries.isEmpty else {
                throw ImportResult.WriteError.folderNotEmpty(root.path)
            }
        } else {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }

        let specFileName = "openapi.json"
        let filesDir = root.appendingPathComponent(CollectionFiles.filesDirectory, isDirectory: true)
        try fm.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let specJSON = live.parsed.document.root.jsonText(pretty: true)
        try Data(specJSON.utf8).write(to: filesDir.appendingPathComponent(specFileName), options: .atomic)

        let built = OpenAPICollectionBuilder.build(
            from: live.parsed,
            specURL: live.specURL,
            openAPISource: "\(CollectionFiles.filesDirectory)/\(specFileName)",
            extraBaseURLs: authStore?.customServers ?? []
        )
        try CollectionWriter().write(built.collection, to: root)
        try openDiskCollection(at: root)
        return built
    }

    /// Adds a new environment file (`environments/<name>.yaml`) to the open disk collection and selects it.
    @discardableResult
    func addDiskEnvironment(named name: String, baseURL envBaseURL: String? = nil) throws -> String {
        guard let diskStore else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "no collection folder is open")
        }
        let created = try performDiskSelfWrite {
            try diskStore.addEnvironment(named: name, baseURL: envBaseURL)
        }
        if let env = diskStore.collection.environment(named: created), let authStore {
            authStore.updateEnvironment(created) { liveEnv in
                liveEnv.variables = env.variables
                liveEnv.identities = env.identities
                liveEnv.defaultIdentity = env.defaultIdentity
            }
        }
        refreshDiskLiveAPI()
        selectEnvironment(created)
        return created
    }

    /// The editable request for the selected row (created from the spec or disk YAML on first use).
    var currentDraft: RequestDraft? {
        get { drafts[selectedRequestID] }
        set {
            guard let newValue else { return }
            let old = drafts[newValue.operationID]
            drafts[newValue.operationID] = newValue
            if let diskStore {
                if old != newValue, pendingReloadConflict == nil {
                    try? performDiskSelfWrite {
                        try diskStore.updateRequest(id: newValue.operationID, from: newValue)
                    }
                    if old?.method != newValue.method || old?.diskURLTemplate != newValue.diskURLTemplate {
                        refreshDiskLiveAPI()
                    }
                }
            } else if old?.storedBody != newValue.storedBody || old?.bodyKind != newValue.bodyKind {
                // Multipart and file bodies are kept in the live settings (paths only).
                authStore?.setStoredBody(newValue.storedBody, operation: newValue.operationID)
            }
        }
    }

    /// Upload progress of the send in flight (bytes of the request body), nil when not uploading.
    private(set) var uploadProgress: (sent: Int64, total: Int64?)?

    /// Creates the draft for the selected row from the spec or disk collection, once. Called on selection,
    /// never from a view read, so views do not mutate state while rendering.
    func ensureDraft() {
        let id = selectedRequestID
        guard !id.isEmpty, drafts[id] == nil else { return }
        if let diskStore, let entry = diskStore.request(id: id) {
            drafts[id] = RequestDraft(operationID: id, diskRequest: entry.request)
            return
        }
        guard let live, let operation = live.operations[id] else { return }
        var draft = RequestDraft(operationID: id, operation: operation, generator: live.generator, root: live.parsed.document.root,
                                 templates: live.uploads.templates(for: operation))
        if let stored = authStore?.storedBody(operation: id) { draft.restore(stored) }
        drafts[id] = draft
    }

    /// Sets one parameter's value in the selected draft (live request editor and scripted runs).
    func setParam(_ name: String, to value: String) {
        guard var draft = currentDraft, let index = draft.params.firstIndex(where: { $0.name == name }) else { return }
        draft.params[index].value = value
        draft.params[index].enabled = true
        currentDraft = draft
    }

    /// The selected operation, live mode.
    var currentOperation: APIOperation? { live?.operations[selectedRequestID] }

    /// Note for the selected operation when it declares auth and nothing is set up for it.
    var authNote: String? {
        guard let live, let operation = live.operations[selectedRequestID], effectiveAuth.auth == .none else { return nil }
        return live.authNote(for: operation)
    }

    // MARK: Auth (live)

    /// The sidebar tag (folder) of the selected request.
    var currentTag: String? {
        // Untagged requests of a spec without tags have no folder level.
        groups.first { $0.items.contains { $0.id == selectedRequestID } }?.tag.nilIfEmpty
    }

    /// OpenAPI security requirement for the selected operation, or `nil` when no spec operation backs it.
    var currentSpecAuthRequirement: OperationAuthRequirement? {
        live?.authRequirement(for: selectedRequestID)
    }

    /// Whether the OpenAPI spec requires auth for the selected operation (`nil` when no spec operation applies).
    var currentSpecRequiresAuth: Bool? {
        currentSpecAuthRequirement?.requiresAuth
    }

    /// Full auth resolution for the selected request, including whether API auth was skipped for a public endpoint.
    var effectiveAuthResult: EffectiveAuthResult {
        authStore?.resolveEffectiveAuth(operation: selectedRequestID, tag: currentTag, specRequiresAuth: currentSpecRequiresAuth)
            ?? EffectiveAuthResult(auth: .none, level: nil, reason: .noneConfigured, skippedAPIAuth: nil)
    }

    /// The auth the selected request sends with, and the level it comes from.
    var effectiveAuth: (auth: Auth, level: AuthLevel?) {
        let resolved = effectiveAuthResult
        return (resolved.auth, resolved.level)
    }

    /// Opts a public or anonymous-optional OpenAPI endpoint into (or out of) inheriting Whole API auth.
    func setPublicEndpointInheritsAPIAuth(_ enabled: Bool) {
        guard let authStore else { return }
        authStore.setInheritsAPIAuth(enabled, for: selectedRequestID)
        Task { await refreshTokenStatus() }
    }

    /// The identity requests run as on the current server (`nil`: none).
    var activeIdentity: String? {
        guard let authStore else { return nil }
        let name = authStore.environment(baseURL).defaultIdentity
        return authStore.identities(in: baseURL).contains { $0.name == name } ? name : nil
    }

    /// Switches identity on the current server. Each identity has its own session and cookies.
    func selectIdentity(_ name: String?) {
        authStore?.selectIdentity(name, in: baseURL)
        Task { await refreshTokenStatus() }
    }

    /// The spec's suggestions for the selected operation (from `securitySchemes`).
    var authSuggestions: [LiveAuthSuggestions.Suggestion] {
        guard let live, let operation = currentOperation else { return [] }
        return LiveAuthSuggestions.suggestions(for: operation, api: live)
    }

    /// "Set up": fills auth from the spec's first suggestion at the level the spec declares it
    /// (the whole API for global `security`, else this request) and opens the Auth tab there.
    func setUpAuthFromSpec() {
        guard let authStore, let operation = currentOperation, let suggestion = authSuggestions.first else {
            requestTab = .auth
            return
        }
        // The whole API when the spec declares it globally, or when every secured operation
        // accepts this scheme; else only this request.
        let secured = live?.spec.operations.compactMap { live?.spec.effectiveSecurity(for: $0) }.filter { !$0.isEmpty } ?? []
        let everywhere = !secured.isEmpty && secured.allSatisfy { requirements in requirements.contains { $0.schemes.contains { $0.key == suggestion.scheme } } }
        let level: AuthLevel = operation.security == nil || everywhere ? .api : .request
        authStore.setAuth(suggestion.auth, at: level, operation: selectedRequestID)
        if level == .api, currentSpecRequiresAuth == false {
            authStore.setInheritsAPIAuth(true, for: selectedRequestID)
        }
        authEditorLevel = level
        requestTab = .auth
    }

    /// Signs in now with `flow` as the active identity and returns the token state (Test login).
    /// The token is kept for the next sends.
    func testLogin(_ flow: Auth) async throws -> TokenState {
        guard let authStore else { throw AuthError(.invalidFlow, String(localized: "Open an API first")) }
        // A sign-in is a write (POST): scripted runs only sign in to servers on this Mac.
        if localWritesOnly, !Self.isLocalHost(baseURL) {
            let note = "BLOCKED sign-in (\(LiveAuth.shortTitle(flow))) on \(baseURL): scripted runs send writes only to servers on this Mac"
            blockedWrites.append(note)
            throw AuthError(.invalidFlow, note)
        }
        let identity = activeIdentity
        let session = await session(for: AuthSessionKey(source: authStore.sourceID, environment: baseURL, identity: identity))
        return try await session.login(flow: flow, resolver: authStore.resolver(identity: identity, environment: baseURL, run: runVariables, operation: selectedRequestID, tag: currentTag))
    }

    /// Drops tokens after the auth config changed, so the next send signs in with the new one.
    func authChanged() {
        let sessions = authSessions
        let keys = usedSessionKeys
        usedSessionKeys = []
        loginTest = .idle
        Task {
            // Tokens of the old config go from memory and from the Keychain cache.
            for key in keys { await sessions.session(for: key).invalidate(flow: nil) }
            await sessions.removeAll()
        }
    }

    /// What `{{name}}` resolves to where requests run now (identity, then server).
    func variableInfo(_ name: String) -> VariableInfo {
        authStore?.variableInfo(name, identity: activeIdentity, environment: baseURL, run: runVariables,
                                operation: selectedRequestID, tag: currentTag) ?? .undefined(baseURL)
    }

    /// Token state of the selected request's session auth, for the status row. Refreshed after
    /// sends, sign-in and sign-out.
    private(set) var tokenStatus: TokenState?
    /// Number of non-expired cookies currently held in the active identity/session cookie jar.
    var activeCookieCount: Int = 0

    private var currentSessionKey: AuthSessionKey? {
        authStore.map { AuthSessionKey(source: $0.sourceID, environment: baseURL, identity: activeIdentity) }
    }

    /// Returns the active session's cookie jar and refreshes ``activeCookieCount``.
    func activeCookieJar() async -> CookieJar? {
        let key: AuthSessionKey
        if let currentSessionKey {
            key = currentSessionKey
        } else if let live {
            key = AuthSessionKey(source: live.specURL.absoluteString, environment: baseURL, identity: activeIdentity)
        } else {
            return nil
        }
        let jar = await session(for: key).cookieJar
        activeCookieCount = jar.allCookies().count
        return jar
    }

    func refreshCookieCount() async {
        _ = await activeCookieJar()
    }

    func refreshTokenStatus() async {
        await refreshCookieCount()
        let auth = effectiveAuth.auth
        guard auth.needsSession, let key = currentSessionKey else { tokenStatus = nil; return }
        let session = await session(for: key)
        tokenStatus = await session.state(for: auth)
    }

    /// Signs out of the current identity's session: tokens and cookies dropped.
    func signOut() async {
        guard let key = currentSessionKey else { return }
        let session = await session(for: key)
        await session.logout()
        loginTest = .idle
        await refreshTokenStatus()
    }

    /// Signs out of every account of this spec (tokens, their Keychain cache, cookies) and
    /// forgets its auth settings and secrets.
    func forgetAllAuth() async {
        guard let store = authStore else { return }
        var keys = usedSessionKeys
        for environment in store.settings.environments {
            for identity in [nil] + environment.identities.map(\.name) as [String?] {
                keys.insert(AuthSessionKey(source: store.sourceID, environment: environment.name, identity: identity))
            }
        }
        usedSessionKeys = []
        for key in keys { await authSessions.session(for: key).logout() }
        await authSessions.removeAll()
        store.removeAll()
        authChanged()
        tokenStatus = nil
    }

    /// Moves this request's own auth to the whole API ("Move to Whole API").
    func moveAuthToAPI() {
        authStore?.moveToAPI(operation: selectedRequestID)
        authEditorLevel = .request
        authChanged()
    }

    /// Drops this request's own auth so it inherits again ("Use inherited" / "Use spec default").
    func useInheritedAuth() {
        authStore?.setAuth(.inherit, at: .request, operation: selectedRequestID)
        authStore?.setDisabled(false, at: .request, operation: selectedRequestID)
        authStore?.setInheritsAPIAuth(false, for: selectedRequestID)
        authEditorLevel = .request
        authChanged()
    }

    /// Short text for the Auth tab: `Login flow`, `Inherit · Login flow`, `None`, `Off`.
    var authTabSummary: String {
        guard let store = authStore else { return String(localized: "None") }
        let own = store.auth(at: .request, operation: selectedRequestID)
        if own != .inherit {
            return store.isDisabled(.request, operation: selectedRequestID) ? String(localized: "\(LiveAuth.shortTitle(own)), off") : LiveAuth.shortTitle(own)
        }
        let effective = effectiveAuth
        guard let level = effective.level else { return String(localized: "None") }
        let inherited = store.isDisabled(level, operation: selectedRequestID) ? String(localized: "off") : LiveAuth.shortTitle(effective.auth)
        return String(localized: "Inherit · \(inherited)")
    }

    /// Result of Test login on the Auth tab.
    enum LoginTest {
        case idle, running
        case done(TokenState)
        case failed(String)
    }

    var loginTest: LoginTest = .idle

    /// Runs Test login and keeps the result for the Auth tab.
    func runTestLogin(_ flow: Auth) async {
        loginTest = .running
        let identity = activeIdentity
        do {
            loginTest = .done(try await testLogin(flow))
            await refreshTokenStatus()
        } catch {
            loginTest = .failed(LiveAuth.message(for: error, identity: identity))
        }
    }

    /// Cancels an in-flight send (⌘.).
    func cancelSend() {
        pendingPostSendAction = .none
        sendTask?.cancel()
        cancelActiveSSEStream()
        // A browser sign-in waits on its own: stop it too.
        if let session = activeSession { Task { await session.cancelAuthorization() } }
        awaitingBrowser = nil
    }

    /// OAuth 2 `authorization_code` opens the authorize URL in the default browser. Test and scripted runs
    /// (`--in-memory-secrets`) never open a browser: such a sign-in fails with "browser unavailable".
    static func sessionOptions() -> AuthSessionOptions {
        let transportOptions = AppSettings.shared.transportOptions()
        guard !SecretStoreChoice.inMemory else { return AuthSessionOptions(transportOptions: transportOptions) }
        return AuthSessionOptions(transportOptions: transportOptions, openURL: { url in
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
        })
    }

    /// What the effective-headers preview needs: the resolver for this server and account, the
    /// account's cookie jar, and the names of the spec's header rows (plus the Accept added from it).
    func previewContext() async -> (resolver: VariableResolver?, cookieJar: CookieJar?, specHeaders: Set<String>) {
        var spec = Set(currentDraft?.params.filter { $0.location == .header && $0.fromSpec }.map { $0.name.lowercased() } ?? [])
        spec.insert("accept")
        guard let authStore else { return (nil, nil, spec) }
        let key = AuthSessionKey(source: authStore.sourceID, environment: baseURL, identity: activeIdentity)
        let jar = await session(for: key).cookieJar
        return (authStore.resolver(identity: activeIdentity, environment: baseURL, run: runVariables, operation: selectedRequestID, tag: currentTag), jar, spec)
    }

    /// Headers the transport refused on the last send (`invalidHeader`), by lower-cased name.
    var headerSendIssues: [String: String] = [:]

    /// The operation to select when an API opens (`--select`).
    var selectOnOpen: String?

    /// Set when Send found a JSON body that does not parse; the pane asks once per body text.
    var invalidJSONWarning: String?
    /// The body text the user chose to send anyway.
    private var sendAnywayBody: String?

    /// Sends the body as it is after the invalid-JSON warning.
    func sendAnyway() {
        sendAnywayBody = currentDraft?.body
        invalidJSONWarning = nil
        send()
    }

    private func sendLive() {
        // Like a form: required values must be filled before sending.
        guard let live, let draft = currentDraft, draft.missingRequired.isEmpty else { return }
        // A JSON body that does not parse: warn once for this text, then send as written.
        if draft.bodyKind == .text, MediaTypeInfo.isJSON(draft.textMediaType), draft.body != sendAnywayBody,
           let error = JSONBridge.readError(draft.body) {
            invalidJSONWarning = String(localized: "Line \(error.line), column \(error.column): \(error.message)")
            return
        }
        sendTask?.cancel()
        let id = draft.operationID
        let identity = activeIdentity
        // Auth is never required to send: a declared scheme with nothing set up only shows a note.
        let auth = effectiveAuth.auth
        let sessionKey = AuthSessionKey(source: authStore?.sourceID ?? live.specURL.absoluteString, environment: baseURL, identity: identity)
        let sessions = authSessions
        usedSessionKeys.insert(sessionKey)
        uploadProgress = nil
        headerSendIssues = [:]
        setResponse(.sending, for: id)
        // The app's one model (it lives as long as the app), for progress events off the main actor.
        let model = self
        let fallbackRequest = draft.resolved(baseURL: baseURL)
        sendTask = Task { [weak self] in
            var activeRequest = fallbackRequest
            let attachedSSE = AttachedSSEBox()
            do {
                guard let self else { return }
                // 1. Run enabled pre-request scripts (collection -> folder -> request) before resolving templates.
                let (prerequestResult, prerequestChanges) = await self.runPrerequestScripts(for: id, initialRequest: fallbackRequest)
                guard !Task.isCancelled else { return }

                // 2. Resolve dynamic template functions (enabled plugins) and variables, apply request mutations, and send.
                let resolver = self.authStore?.resolver(identity: identity, environment: self.baseURL, run: self.runVariables, operation: id, tag: self.currentTag)
                let pluginRegistry = PluginManager.shared.registry
                let expandedDraft = await Self.expandDynamicTemplates(in: draft, registry: pluginRegistry, resolver: resolver)
                let request = try expandedDraft.resolvingPathValues { value in
                    try resolver.map { try $0.resolve(value, location: "path") } ?? value
                }.resolved(baseURL: self.baseURL)
                activeRequest = request

                var templated = await Self.expandDynamicTemplates(in: request, registry: pluginRegistry, resolver: resolver)
                if let resolver {
                    // `{{variables}}` typed in the URL, query, headers and body.
                    if templated.url.contains("{{") { templated.url = try resolver.resolve(templated.url, location: "url") }
                    templated.headers = try templated.headers.map { header in
                        header.value.contains("{{") ? HTTPHeader(header.name, try resolver.resolve(header.value, location: "header \(header.name)")) : header
                    }
                    templated.body = try Self.resolveBodyTemplates(templated.body, resolver: resolver)
                    // Second pass in case an environment/collection variable expanded into a dynamic function call.
                    templated = await Self.expandDynamicTemplates(in: templated, registry: pluginRegistry, resolver: resolver)
                }
                if let mutations = prerequestResult?.requestMutations, !mutations.isEmpty {
                    templated = mutations.applying(to: templated)
                }
                activeRequest = templated

                var (prepared, flow) = (templated, Auth?.none)
                if let resolver {
                    (prepared, flow) = try LiveAuth.prepare(templated, auth: auth, resolver: resolver)
                }
                activeRequest = prepared

                // The one gate for scripted runs: no write (and no sign-in, which POSTs) leaves this Mac.
                if self.localWritesOnly, let refusal = Self.writeRefusal(method: prepared.method, url: prepared.url, signsIn: auth.needsSession) {
                    self.blockedWrites.append(refusal)
                    self.setResponse(.failed(code: "blocked", message: refusal, url: prepared.url), for: id)
                    return
                }

                let session = await sessions.session(for: sessionKey)
                let lowerURL = prepared.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lowerURL.hasPrefix("ws://") || lowerURL.hasPrefix("wss://") {
                    self.connectWebSocket(from: prepared)
                    self.setResponse(.idle, for: id)
                    return
                }
                if Self.requestsEventStream(prepared) {
                    var streamReq = prepared
                    if let flow, flow.needsSession {
                        streamReq = try await session.authorize(prepared, flow: flow, resolver: resolver ?? VariableResolver(scopes: [], secrets: InMemorySecretStore()))
                    }
                    self.startSSEStream(streamReq, for: id, cookieJar: session.cookieJar)
                    return
                }
                self.activeSession = session
                let startedAtNanos = DispatchTime.now().uptimeNanoseconds
                let requestForStream = prepared
                let result = try await session.send(prepared, flow: flow, resolver: resolver ?? VariableResolver(scopes: [], secrets: InMemorySecretStore()),
                                                    options: AppSettings.shared.transportOptions(), onEvent: { event in
                    if case let .awaitingBrowser(url) = event {
                        Task { @MainActor in model.awaitingBrowser = url }
                        return
                    }
                    if case let .transport(transportEvent) = event {
                        switch transportEvent {
                        case .responseHead, .bodyChunk:
                            Task { @MainActor in
                                model.handleStreamingTransportEvent(event, for: id, request: requestForStream, startedAtNanos: startedAtNanos, attached: attachedSSE)
                            }
                        default:
                            break
                        }
                    }
                    // Progress of the request body; a resend after 401 starts again from 0.
                    guard let progress = UploadBridge.progress(event) else { return }
                    Task { @MainActor in
                        guard model.selectedRequestID == id, model.isSending else { return }
                        model.uploadProgress = progress
                    }
                })
                if let sseSession = attachedSSE.get() {
                    sseSession.finishAttached()
                    await self.refreshTokenStatus()
                    return
                }
                let record = result.response
                let customSchema = self.currentCustomSchema.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                var (display, document) = await Task.detached(priority: .userInitiated) {
                    ExchangePresenter.present(record: record, operationID: id, api: live, customSchema: customSchema)
                }.value
                display.authSteps = result.authExchanges.enumerated().map { AuthStep(index: $0.offset, exchange: $0.element) }
                display.resent = result.resent
                display.stillUnauthorized = result.unauthorizedAfterResend
                guard !Task.isCancelled else { return }
                // Save from response: the request's capture rules run on every response.
                if let run = self.runCaptures(on: record, operation: id) { display.captures = run.lines }
                // 3. Run enabled post-response test scripts (collection -> folder -> request).
                if let scriptSummary = await self.runPostResponseScripts(
                    for: id,
                    record: record,
                    prerequestResult: prerequestResult,
                    prerequestChanges: prerequestChanges
                ) {
                    display.scriptSummary = scriptSummary
                }
                let spec: SpecStatus = display.unchecked && display.issues.isEmpty ? .none
                    : display.mismatchCount > 0 ? .bad : display.issues.isEmpty ? .ok : .warn
                self.lastResults[id] = (record.status, spec)
                self.recordResponseSnapshot(for: id, sample: display, durationMs: record.timings.total)
                let item = self.groups.lazy.flatMap(\.items).first { $0.id == id }
                let historyMethod = HTTPMethod(rawValue: activeRequest.method.uppercased()) ?? item?.method ?? .GET
                self.historyStore.record(
                    operationID: id,
                    method: historyMethod,
                    path: item?.path ?? URL(string: activeRequest.url)?.path.nilIfEmpty ?? activeRequest.url,
                    url: activeRequest.url,
                    title: item?.title,
                    environmentName: self.snapshotEnvironmentLabel() ?? self.baseURL,
                    statusCode: record.status,
                    durationMs: display.durationMs,
                    sizeBytes: display.sizeBytes,
                    specStatus: spec,
                    snapshot: (display, document)
                )
                if live.hasSpec, spec != .none {
                    let target = live.specURL.isFileURL ? live.specURL.standardizedFileURL.path : live.sourceURL.absoluteString
                    RecentsStore.shared.updateStatus(spec, forTarget: target)
                }
                withMotion(Motion.fast) { self.setResponse(.loaded(display, document), for: id) }
                self.completePostSendAction(with: display)
                await self.refreshTokenStatus()
            } catch let error as TransportError {
                self?.pendingPostSendAction = .none
                if let sseSession = attachedSSE.get() {
                    sseSession.failAttached(message: error.message, cancelled: error.code == .cancelled)
                    return
                }
                if let issue = HeaderErrorBridge.issue(error, request: activeRequest), !issue.name.isEmpty {
                    self?.headerSendIssues[issue.name.lowercased()] = issue.message
                }
                let message = Self.bodyFileMessage(error) ?? error.message
                if let self, error.code != .cancelled {
                    let item = self.groups.lazy.flatMap(\.items).first { $0.id == id }
                    self.historyStore.record(
                        operationID: id,
                        method: HTTPMethod(rawValue: activeRequest.method.uppercased()) ?? item?.method ?? .GET,
                        path: item?.path ?? activeRequest.url,
                        url: activeRequest.url,
                        title: item?.title,
                        environmentName: self.snapshotEnvironmentLabel() ?? self.baseURL,
                        statusCode: nil,
                        durationMs: nil,
                        sizeBytes: nil,
                        specStatus: .none,
                        errorMessage: message
                    )
                }
                self?.setResponse(.failed(code: error.code.rawValue, message: message, url: activeRequest.url), for: id)
                self?.noteSendCouldNotConnect(error, url: activeRequest.url)
            } catch let error as AuthError {
                self?.pendingPostSendAction = .none
                self?.setResponse(.failed(code: "auth." + error.code.rawValue, message: error.message, url: error.response?.sent.url ?? activeRequest.url), for: id)
            } catch let error as ResolutionError {
                self?.pendingPostSendAction = .none
                self?.setResponse(.failed(code: "auth.missing", message: LiveAuth.message(for: error, identity: identity), url: activeRequest.url), for: id)
            } catch {
                self?.pendingPostSendAction = .none
                self?.setResponse(.failed(code: "error", message: String(describing: error), url: activeRequest.url), for: id)
            }
        }
    }

    /// Resolves `{{variables}}` inside text, form, and multipart text bodies.
    private nonisolated static func resolveBodyTemplates(_ body: Body, resolver: VariableResolver) throws -> Body {
        switch body {
        case .none, .file:
            return body
        case let .json(text):
            return text.contains("{{") ? .json(try resolver.resolve(text, location: "body")) : body
        case let .raw(content, contentType):
            return content.contains("{{") ? .raw(content: try resolver.resolve(content, location: "body"), contentType: contentType) : body
        case let .formURLEncoded(fields):
            return .formURLEncoded(try fields.map { field in
                guard field.enabled, field.value.contains("{{") else { return field }
                var copy = field
                copy.value = try resolver.resolve(field.value, location: "body \(field.name)")
                return copy
            })
        case let .multipart(parts):
            return .multipart(try parts.map { part in
                guard part.enabled, case let .text(text) = part.content, text.contains("{{") else { return part }
                var copy = part
                copy.content = .text(try resolver.resolve(text, location: "body \(part.name)"))
                return copy
            })
        case let .graphql(query, variables, operationName):
            let resolvedQuery = query.contains("{{") ? try resolver.resolve(query, location: "body") : query
            let resolvedVariables: String?
            if let variables, variables.contains("{{") {
                resolvedVariables = try resolver.resolve(variables, location: "body variables")
            } else {
                resolvedVariables = variables
            }
            let resolvedOp: String?
            if let operationName, operationName.contains("{{") {
                resolvedOp = try resolver.resolve(operationName, location: "body operationName")
            } else {
                resolvedOp = operationName
            }
            return .graphql(query: resolvedQuery, variables: resolvedVariables, operationName: resolvedOp)
        }
    }

    // MARK: GraphQL Introspection

    /// Resolved endpoint URL for the given draft, used as the in-memory schema cache key.
    func graphqlEndpointURL(for draft: RequestDraft) -> String {
        let resolver = authStore?.resolver(identity: activeIdentity, environment: baseURL, run: runVariables, operation: draft.operationID, tag: currentTag)
        let resolvedDraft: RequestDraft
        if let resolver,
           let substituted = try? draft.resolvingPathValues({ try resolver.resolve($0, location: "path") }) {
            resolvedDraft = substituted
        } else {
            resolvedDraft = draft
        }
        var url = resolvedDraft.resolved(baseURL: baseURL).url
        if let resolver, url.contains("{{") {
            if let resolved = try? resolver.resolve(url, location: "url") {
                url = resolved
            }
        }
        return url
    }

    /// Sends the standard GraphQL Introspection POST against the current request's resolved URL & headers
    /// using Specly's live HTTP transport and active auth session.
    func sendGraphQLIntrospection(for draft: RequestDraft) async throws -> (endpoint: String, schema: GraphQLSchema) {
        let identity = activeIdentity
        let resolver = authStore?.resolver(identity: identity, environment: baseURL, run: runVariables, operation: draft.operationID, tag: currentTag)
        let baseRequest = try draft.resolvingPathValues { value in
            try resolver.map { try $0.resolve(value, location: "path") } ?? value
        }.resolved(baseURL: baseURL)

        var introspectionRequest = ResolvedRequest(
            method: "POST",
            url: baseRequest.url,
            headers: baseRequest.headers.filter { $0.name.lowercased() != "content-length" },
            body: .graphql(query: GraphQLIntrospection.query, variables: nil, operationName: nil)
        )
        if !introspectionRequest.headers.contains(named: "Accept") {
            introspectionRequest.headers.append(HTTPHeader("Accept", "application/json"))
        }

        let auth = effectiveAuth.auth
        var (prepared, flow) = (introspectionRequest, Auth?.none)
        if let resolver {
            if introspectionRequest.url.contains("{{") {
                introspectionRequest.url = try resolver.resolve(introspectionRequest.url, location: "url")
            }
            introspectionRequest.headers = try introspectionRequest.headers.map { header in
                header.value.contains("{{")
                    ? HTTPHeader(header.name, try resolver.resolve(header.value, location: "header \(header.name)"))
                    : header
            }
            (prepared, flow) = try LiveAuth.prepare(introspectionRequest, auth: auth, resolver: resolver)
        }

        let sourceID = authStore?.sourceID ?? live?.specURL.absoluteString ?? prepared.url
        let sessionKey = AuthSessionKey(source: sourceID, environment: baseURL, identity: identity)
        let session = await session(for: sessionKey)
        let result = try await session.send(
            prepared,
            flow: flow,
            resolver: resolver ?? VariableResolver(scopes: [], secrets: InMemorySecretStore()),
            options: AppSettings.shared.transportOptions()
        )
        let response = result.response
        guard (200..<300).contains(response.status) else {
            throw GraphQLIntrospectionError.graphqlErrors(["HTTP \(response.status) from \(prepared.url)"])
        }
        let schema = try GraphQLIntrospection.decode(from: response.body)
        return (prepared.url, schema)
    }

    // MARK: Write guard (scripted runs)

    /// Set by the snapshot runners: refuse every request that is not GET or HEAD, and every
    /// sign-in, unless the host is this Mac (`localhost`, `127.0.0.1`, `::1`).
    var localWritesOnly = false
    /// What the guard refused, in order (a run fails when it has any it did not expect).
    var blockedWrites: [String] = []

    /// Why a request must not be sent in a scripted run, or nil when it may go.
    nonisolated static func writeRefusal(method: String, url: String, signsIn: Bool) -> String? {
        let method = method.uppercased()
        if isLocalHost(url) { return nil }
        if method != "GET" && method != "HEAD" {
            return "BLOCKED \(method) \(url): scripted runs send writes only to servers on this Mac"
        }
        if signsIn { return "BLOCKED sign-in before GET \(url): sign-in calls are writes; only servers on this Mac" }
        return nil
    }

    /// True for `localhost` and loopback addresses.
    nonisolated static func isLocalHost(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    /// Plain words for a body file error (`bodyFileMissing`...), with the path as written.
    static func bodyFileMessage(_ error: TransportError) -> String? {
        let path = UploadBridge.path(of: error) ?? ""
        switch error.code.rawValue {
        case "bodyFileMissing":
            return path.isEmpty ? String(localized: "No file chosen. Choose one on the Body tab, or turn the row off.")
                : String(localized: "File not found: \(path). It was moved or deleted; choose it again on the Body tab.")
        case "bodyFileIsDirectory": return String(localized: "This is a folder, not a file: \(path)")
        case "bodyFileUnreadable": return String(localized: "Specly cannot read this file: \(path). Check its permissions.")
        case "bodyFileChanged": return String(localized: "The file changed while it was being sent, so the upload stopped: \(path)")
        default: return nil
        }
    }

    /// Records a live response for a row; shows it only if that row is still selected.
    private func setResponse(_ state: ResponseState, for id: String) {
        if case .sending = state {} else {
            if id == selectedRequestID { uploadProgress = nil }
            awaitingBrowser = nil
            activeSession = nil
        }
        responses[id] = state
        if id == selectedRequestID { response = state }
    }

    /// The row above or below `id` in the visible sidebar order (arrow keys), skipping
    /// collapsed groups.
    func neighbourRequest(of id: String, down: Bool) -> String? {
        let visible = filteredGroups.flatMap { group in
            collapsedGroups.contains(group.tag) && sidebarFilter.isEmpty ? [] : group.items.map(\.id)
        }
        guard let index = visible.firstIndex(of: id) else { return visible.first }
        let next = down ? index + 1 : index - 1
        return visible.indices.contains(next) ? visible[next] : nil
    }

    /// Loads a synthetic body of `bytes` for the performance check. Returns when it is shown.
    @discardableResult
    func loadLargeResponse(bytes: Int = 5 * 1024 * 1024) async -> Double {
        response = .sending
        responseTab = .body
        let started = Date()
        let large = await Task.detached(priority: .userInitiated) { LargeJSON.make(targetBytes: bytes) }.value
        let document = await JSONDocument.make(text: large.text, annotations: large.annotations)
        let seconds = Date().timeIntervalSince(started)
        response = .large(document, large, loadSeconds: seconds)
        return seconds
    }

    /// Simulates the dev server publishing a new `openapi.json`.
    func simulateSpecChange() {
        specChangesApplied = false
        specSync = .changed(count: MockData.specChanges.count)
    }

    func applySpecChanges() {
        withMotion(Motion.gentle) {
            specChangesApplied = true
            specSync = .inSync(ago: String(localized: "just now"))
        }
    }

    // MARK: Response Snapshots & Diff

    private static let maxSnapshotsPerEndpoint = 20
    private static let maxTotalSnapshots = 100
    private static let maxSnapshotBodyBytes = 512 * 1024

    private static let snapshotTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Stable human-readable endpoint key (e.g. `GET /users/{id}`) that stays identical across environments.
    var currentEndpointKey: String {
        endpointKey(for: selectedRequestID)
    }

    func endpointKey(for requestID: String) -> String {
        if let item = groups.lazy.flatMap(\.items).first(where: { $0.id == requestID }) {
            return "\(item.method.rawValue) \(item.path)"
        }
        return requestID
    }

    /// Snapshot corresponding to the currently displayed response, if one was recorded.
    var currentResponseSnapshot: ResponseSnapshot? {
        if let id = currentResponseSnapshotIDs[selectedRequestID],
           let found = responseSnapshots.first(where: { $0.id == id })
        {
            return found
        }
        let key = currentEndpointKey
        return responseSnapshots.first(where: { $0.endpointKey == key })
    }

    /// Pinned baseline snapshot for the currently selected endpoint.
    var pinnedBaselineForCurrentEndpoint: ResponseSnapshot? {
        pinnedBaselines[currentEndpointKey]
    }

    /// True when the currently displayed response is pinned as baseline for its endpoint.
    var isCurrentResponsePinnedAsBaseline: Bool {
        guard let current = currentResponseSnapshot, let pinned = pinnedBaselineForCurrentEndpoint else {
            return false
        }
        return current.id == pinned.id
    }

    /// Snapshots ordered for comparison pickers: pinned baseline + current endpoint runs first,
    /// followed by other workspace snapshots.
    var snapshotsForCurrentComparison: [ResponseSnapshot] {
        let key = currentEndpointKey
        var ordered: [ResponseSnapshot] = []
        var seen: Set<UUID> = []

        if let pinned = pinnedBaselines[key], seen.insert(pinned.id).inserted {
            ordered.append(pinned)
        }
        for snap in responseSnapshots where snap.endpointKey == key {
            if seen.insert(snap.id).inserted { ordered.append(snap) }
        }
        for snap in pinnedBaselines.values where seen.insert(snap.id).inserted {
            ordered.append(snap)
        }
        for snap in responseSnapshots where seen.insert(snap.id).inserted {
            ordered.append(snap)
        }
        return ordered
    }

    /// True when at least two distinct snapshots are available to compare.
    var canCompareCurrentResponse: Bool {
        snapshotsForCurrentComparison.count >= 2
    }

    /// Selects the most useful default (baseline, current) pair for the diff sheet.
    func defaultDiffPair() -> (left: ResponseSnapshot, right: ResponseSnapshot)? {
        let candidates = snapshotsForCurrentComparison
        guard candidates.count >= 2 else { return nil }
        let right = currentResponseSnapshot ?? candidates[0]
        let key = currentEndpointKey

        if let pinned = pinnedBaselines[key], pinned.id != right.id {
            return (pinned, right)
        }
        if let previousSameEndpoint = candidates.first(where: { $0.endpointKey == key && $0.id != right.id }) {
            return (previousSameEndpoint, right)
        }
        if let other = candidates.first(where: { $0.id != right.id }) {
            return (other, right)
        }
        return nil
    }

    /// Pins or unpins the current response as the baseline for this endpoint. Returns `true` if now pinned.
    @discardableResult
    func togglePinCurrentResponseAsBaseline() -> Bool {
        guard let current = currentResponseSnapshot else { return false }
        let key = current.endpointKey
        if pinnedBaselines[key]?.id == current.id {
            pinnedBaselines.removeValue(forKey: key)
            return false
        }
        pinnedBaselines[key] = current
        return true
    }

    /// Records a redacted snapshot in the rolling ring buffer.
    func recordResponseSnapshot(for requestID: String, sample: ResponseDisplay, durationMs: Double? = nil) {
        let key = endpointKey(for: requestID)
        let now = Date()
        let envLabel = snapshotEnvironmentLabel()
        let identityLabel: String? = isLive ? activeIdentity : identity.name
        let timeText = Self.snapshotTimeFormatter.string(from: now)

        var labelParts: [String] = []
        if let envLabel, !envLabel.isEmpty {
            labelParts.append(envLabel)
        }
        if !isLive {
            labelParts.append(backend == .matching ? "matching" : "drifting")
        } else if let identityLabel, !identityLabel.isEmpty {
            labelParts.append(identityLabel)
        }
        labelParts.append(timeText)
        let label = labelParts.joined(separator: " · ")

        let bodyText: String?
        if let rawData = sample.rawData {
            if rawData.isEmpty {
                bodyText = ""
            } else if let decoded = String(data: rawData.prefix(Self.maxSnapshotBodyBytes), encoding: .utf8) {
                bodyText = decoded
            } else {
                // Binary payload (image/PDF/octet-stream): omit body text so diff tracks metadata cleanly.
                bodyText = nil
            }
        } else {
            let text = sample.rawBody ?? JSONDocument.strippingGhostLines(sample.body)
            bodyText = text.utf8.count > Self.maxSnapshotBodyBytes
                ? String(decoding: Data(text.utf8.prefix(Self.maxSnapshotBodyBytes)), as: UTF8.self)
                : text
        }

        let snapshot = ResponseSnapshot.redacted(
            endpointKey: key,
            label: label,
            environment: envLabel,
            identity: identityLabel,
            timestamp: now,
            statusCode: sample.statusCode,
            statusText: sample.statusText.isEmpty ? HTTPStatusText.phrase(sample.statusCode) : sample.statusText,
            durationMs: durationMs ?? Double(sample.durationMs),
            byteCount: sample.sizeBytes,
            headers: sample.headers.map { HTTPHeader($0.0, $0.1) },
            contentType: sample.contentTypeHeader,
            bodyText: bodyText,
            secrets: AICopyBridge.collectSecrets(model: self)
        )

        responseSnapshots.insert(snapshot, at: 0)
        currentResponseSnapshotIDs[requestID] = snapshot.id
        trimResponseSnapshots()
    }

    private func snapshotEnvironmentLabel() -> String? {
        if !isLive {
            return environment.name.lowercased()
        }
        if let activeEnv = diskStore?.activeEnvironmentName, !activeEnv.isEmpty {
            return activeEnv
        }
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            if host == "localhost" || host == "127.0.0.1" || host == "::1" {
                return url.port.map { "local:\($0)" } ?? "local"
            }
            return host
        }
        return trimmed
    }

    private func trimResponseSnapshots() {
        var countsByEndpoint: [String: Int] = [:]
        var kept: [ResponseSnapshot] = []
        kept.reserveCapacity(min(responseSnapshots.count, Self.maxTotalSnapshots))

        for snap in responseSnapshots {
            let count = countsByEndpoint[snap.endpointKey, default: 0]
            if count < Self.maxSnapshotsPerEndpoint && kept.count < Self.maxTotalSnapshots {
                kept.append(snap)
                countsByEndpoint[snap.endpointKey] = count + 1
            }
        }
        responseSnapshots = kept
    }

    // MARK: Standalone JSON Schema

    var currentCustomSchema: String {
        get {
            guard !selectedRequestID.isEmpty else { return "" }
            if let authStore {
                return authStore.customSchema(operation: selectedRequestID)
            }
            return customSchemas[selectedRequestID] ?? ""
        }
        set {
            guard !selectedRequestID.isEmpty else { return }
            if let authStore {
                authStore.setCustomSchema(newValue, operation: selectedRequestID)
            } else {
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    customSchemas.removeValue(forKey: selectedRequestID)
                } else {
                    customSchemas[selectedRequestID] = newValue
                }
            }
        }
    }

    var hasCustomSchemaForSelectedRequest: Bool {
        !currentCustomSchema.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Re-validates the currently displayed response against the standalone JSON Schema immediately.
    func validateCurrentResponseWithCustomSchema() {
        guard case let .loaded(sample, _) = response else { return }
        let schemaText = currentCustomSchema.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !schemaText.isEmpty else { return }
        let (updated, document) = ExchangePresenter.revalidate(display: sample, schemaText: schemaText)
        let spec: SpecStatus = updated.unchecked && updated.issues.isEmpty ? .none
            : updated.mismatchCount > 0 ? .bad : updated.issues.isEmpty ? .ok : .warn
        if isLive, !selectedRequestID.isEmpty {
            lastResults[selectedRequestID] = (updated.statusCode, spec)
            responses[selectedRequestID] = .loaded(updated, document)
        } else {
            lastSendResult = spec
        }
        withMotion(Motion.fast) {
            response = .loaded(updated, document)
        }
    }

    // MARK: History Sidebar

    var filteredHistoryEntries: [RequestHistoryEntry] {
        let query = historyFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return historyStore.entries }
        return historyStore.entries.filter { entry in
            let codeText = entry.statusCode.map(String.init) ?? ""
            return "\(entry.methodRaw) \(entry.path) \(entry.url) \(entry.title ?? "") \(entry.environmentName) \(codeText)"
                .lowercased()
                .contains(query)
        }
    }

    func selectHistoryEntry(_ entry: RequestHistoryEntry) {
        selectedHistoryID = entry.id
        if groups.lazy.flatMap(\.items).contains(where: { $0.id == entry.operationID }) {
            selectedRequestID = entry.operationID
        }
        if let snapshot = historyStore.snapshot(for: entry.id) {
            withMotion(Motion.fast) {
                response = .loaded(snapshot.0, snapshot.1)
            }
        } else if let errorMessage = entry.errorMessage {
            withMotion(Motion.fast) {
                response = .failed(code: "history", message: errorMessage, url: entry.url)
            }
        }
    }

    // MARK: Split-Button Send Secondary Actions

    /// True when this endpoint already has a recorded response snapshot to compare a new send against.
    var hasComparableResponse: Bool {
        currentResponseSnapshot != nil || !snapshotsForCurrentComparison.isEmpty
    }

    func sendAndSaveResponse() {
        pendingPostSendAction = .saveResponse
        send()
    }

    func sendAndCopyForAI() {
        pendingPostSendAction = .copyForAI
        send()
    }

    func sendAndCompareWithPrevious() {
        pendingPostSendAction = .compareWithPrevious
        send()
    }

    private func completePostSendAction(with sample: ResponseDisplay) {
        let action = pendingPostSendAction
        pendingPostSendAction = .none
        switch action {
        case .none:
            break
        case .saveResponse:
            let baseName = selectedRequest?.path ?? selectedRequestID
            if let filename = ResponseFileSaver.save(sample: sample, suggestedBaseName: baseName) {
                reloadToasts.push(
                    String(localized: "Saved response"),
                    detail: filename,
                    symbol: "square.and.arrow.down",
                    tone: .ok,
                    key: "save-response"
                )
            }
        case .copyForAI:
            if AICopyBridge.copyForAI(model: self, sample: sample) {
                reloadToasts.push(
                    String(localized: "Copied for AI"),
                    detail: String(localized: "Secrets redacted"),
                    symbol: "doc.on.doc",
                    tone: .ok,
                    key: "copy-for-ai"
                )
            }
        case .compareWithPrevious:
            if canCompareCurrentResponse {
                NotificationCenter.default.post(name: .speclyOpenResponseDiff, object: nil)
            } else {
                reloadToasts.push(
                    String(localized: "Saved baseline snapshot"),
                    detail: String(localized: "Send again to compare with previous"),
                    symbol: "arrow.left.arrow.right",
                    tone: .neutral,
                    key: "compare-baseline"
                )
            }
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
