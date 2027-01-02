import CloudKit
import Foundation
import Observation
import Security
import SpeclyCore

/// Runtime entitlement probe so ad-hoc signed local builds never crash by invoking `CKContainer`
/// without `com.apple.developer.icloud-container-identifiers` or `keychain-access-groups`.
enum CloudKitEntitlementProbe {
    static let defaultContainerIdentifier = "iCloud.dev.specly.app"

    static func hasCloudKitEntitlement(containerID: String = defaultContainerIdentifier) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        guard let raw = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-container-identifiers" as CFString,
            nil
        ) else {
            return false
        }
        if let containers = raw as? [String] {
            return containers.contains(containerID) || !containers.isEmpty
        }
        return false
    }

    static func hasKeychainAccessGroupEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        guard let raw = SecTaskCopyValueForEntitlement(
            task,
            "keychain-access-groups" as CFString,
            nil
        ) else {
            return false
        }
        if let groups = raw as? [String] {
            return !groups.isEmpty
        }
        return false
    }
}

/// Lightweight summary of a collection cached/synced via CloudKit Private DB for UI lists.
struct SyncedCollectionSummary: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let requestCount: Int
    let environmentCount: Int
    let updatedAt: Date
}

/// Remote-only change events emitted exclusively when CloudKit pulls changes from another device
/// (never echoed from local `saveCollection` pushes).
enum RemoteCloudChange: Sendable {
    case collectionUpdated(id: String, collection: SpeclyCollection)
    case collectionRemoved(id: String)
    case settingsUpdated(Data)
    case historyUpdated(Data)
}

/// Layer 2 `WorkspaceStorageProvider` using Apple CloudKit Private Database (`CKSyncEngine`, macOS 14+)
/// for Individual Pro iCloud Sync at $0 backend cost.
///
/// Sync scope:
/// - YAML collection files & non-secret environment definitions (`SpeclyCollectionFile` records)
/// - Workspace settings (`SpeclyWorkspaceSettings` record)
/// - Request history metadata (`SpeclyRequestHistory` record; never stores headers, bodies, or secrets)
///
/// Secrets remain strictly in local macOS Keychain by default (with opt-in iCloud Keychain sync via
/// `KeychainSecretStore(synchronizable: true)`).
final class CloudKitStorageProvider: WorkspaceStorageProvider, @unchecked Sendable {
    static let zoneID = CKRecordZone.ID(zoneName: "SpeclyWorkspaceZone", ownerName: CKCurrentUserDefaultName)

    /// Returns the stable identifier used to match local YAML collections with CloudKit records.
    static func canonicalCollectionID(for collection: SpeclyCollection) -> String {
        let explicit = (collection.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        let name = collection.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "collection" : name
    }

    enum RecordType {
        static let collectionFile = "SpeclyCollectionFile"
        static let workspaceSettings = "SpeclyWorkspaceSettings"
        static let requestHistory = "SpeclyRequestHistory"
    }

    enum Field {
        static let collectionID = "collectionID"
        static let relativePath = "relativePath"
        static let yamlData = "yamlData"
        static let sha256 = "sha256"
        static let payloadJSON = "payloadJSON"
        static let updatedAt = "updatedAt"
    }

    private static let settingsRecordName = "workspace.settings"
    private static let historyRecordName = "workspace.history"

    let containerIdentifier: String
    private let cacheRoot: URL
    private let stateFileURL: URL
    private let lock = NSLock()

    private var syncEngine: CKSyncEngine?
    private var delegateBridge: SyncEngineDelegateBridge?
    private var cachedFilesByCollection: [String: [String: Data]] = [:]
    private var updatedAtByCollection: [String: Date] = [:]
    private var pendingSettingsPayload: Data?
    private var pendingHistoryPayload: Data?
    private var continuations: [UUID: AsyncStream<WorkspaceChangeEvent>.Continuation] = [:]
    private var remoteContinuations: [UUID: AsyncStream<RemoteCloudChange>.Continuation] = [:]
    private var currentSyncState: WorkspaceSyncState = .idle

    init(
        containerIdentifier: String = CloudKitEntitlementProbe.defaultContainerIdentifier,
        cacheRoot: URL? = nil
    ) {
        self.containerIdentifier = containerIdentifier
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let root = cacheRoot ?? appSupport.appendingPathComponent("Specly/CloudKitCache", isDirectory: true)
        self.cacheRoot = root
        self.stateFileURL = root.appendingPathComponent("ck-sync-engine-state.bin")
        loadLocalCacheFromDisk()
    }

    /// Starts `CKSyncEngine` against `CKContainer(identifier:).privateCloudDatabase`.
    /// Safe to call in ad-hoc dev builds: returns `.unavailable` instead of triggering an ObjC `NSException`.
    @discardableResult
    func start() async -> WorkspaceSyncState {
        guard CloudKitEntitlementProbe.hasCloudKitEntitlement(containerID: containerIdentifier) else {
            let state = WorkspaceSyncState.unavailable(
                reason: "iCloud Sync requires an Apple Developer signed build with the CloudKit entitlement (\(containerIdentifier))."
            )
            updateSyncState(state)
            return state
        }

        let alreadyRunning = lock.withLock { syncEngine != nil }
        if alreadyRunning {
            return lock.withLock { currentSyncState }
        }

        let container = CKContainer(identifier: containerIdentifier)
        do {
            let accountStatus = try await container.accountStatus()
            guard accountStatus == .available else {
                let reason: String
                switch accountStatus {
                case .noAccount:
                    reason = "Sign in to iCloud in System Settings to sync Specly workspaces."
                case .restricted:
                    reason = "iCloud access is restricted on this Mac."
                case .temporarilyUnavailable:
                    reason = "iCloud is temporarily unavailable."
                default:
                    reason = "Unable to verify iCloud account status."
                }
                let state = WorkspaceSyncState.unavailable(reason: reason)
                updateSyncState(state)
                return state
            }
        } catch {
            let state = WorkspaceSyncState.failed(message: error.localizedDescription)
            updateSyncState(state)
            return state
        }

        let persistedState = loadPersistedEngineState()
        let bridge = SyncEngineDelegateBridge(owner: self)
        let config = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: persistedState,
            delegate: bridge
        )
        let engine = CKSyncEngine(config)

        lock.withLock {
            self.delegateBridge = bridge
            self.syncEngine = engine
        }

        // Ensure our private workspace zone exists and enqueue initial fetch.
        engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        updateSyncState(.syncing)
        do {
            try await engine.fetchChanges()
            updateSyncState(.synced(Date()))
        } catch {
            updateSyncState(.failed(message: error.localizedDescription))
        }
        return lock.withLock { currentSyncState }
    }

    func stop() {
        lock.withLock {
            syncEngine = nil
            delegateBridge = nil
        }
        updateSyncState(.idle)
    }

    /// Triggers an immediate CloudKit push/fetch cycle.
    func syncNow() async {
        let engine = lock.withLock { syncEngine }
        guard let engine else {
            _ = await start()
            return
        }
        updateSyncState(.syncing)
        do {
            try await engine.sendChanges()
            try await engine.fetchChanges()
            updateSyncState(.synced(Date()))
        } catch {
            updateSyncState(.failed(message: error.localizedDescription))
        }
    }

    // MARK: WorkspaceStorageProvider

    func loadCollection(id: String) async throws -> SpeclyCollection {
        let files = lock.withLock { cachedFilesByCollection[id] }
        guard let files, !files.isEmpty else {
            throw WorkspaceStorageError.collectionNotFound(id)
        }
        return try CollectionFileBundle.decode(files: files)
    }

    func saveCollection(_ collection: SpeclyCollection) async throws {
        let id = Self.canonicalCollectionID(for: collection)
        guard !id.isEmpty else {
            throw WorkspaceStorageError.invalidCollectionID(id)
        }
        let nextFiles = CollectionFileBundle.encode(collection)
        let now = Date()
        let (diff, engine): (CollectionFileBundle.Diff, CKSyncEngine?) = lock.withLock {
            let previous = cachedFilesByCollection[id] ?? [:]
            let d = CollectionFileBundle.diff(from: previous, to: nextFiles)
            cachedFilesByCollection[id] = nextFiles
            updatedAtByCollection[id] = now
            return (d, syncEngine)
        }

        try persistCollectionCacheToDisk(id: id, files: nextFiles, updatedAt: now)
        emit(.collectionUpdated(id: id, collection: collection))

        guard let engine, !diff.isEmpty else { return }

        var zoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        for path in diff.upserted.keys.sorted() {
            let recordID = Self.collectionFileRecordID(collectionID: id, relativePath: path)
            zoneChanges.append(.saveRecord(recordID))
        }
        for path in diff.deleted {
            let recordID = Self.collectionFileRecordID(collectionID: id, relativePath: path)
            zoneChanges.append(.deleteRecord(recordID))
        }
        engine.state.add(pendingRecordZoneChanges: zoneChanges)
    }

    /// Lists all collections currently present in the CloudKit offline cache, sorted most recently updated first.
    func listCachedCollections() -> [SyncedCollectionSummary] {
        let snapshot: [(id: String, files: [String: Data], updatedAt: Date)] = lock.withLock {
            cachedFilesByCollection.map { (id: $0.key, files: $0.value, updatedAt: updatedAtByCollection[$0.key] ?? .distantPast) }
        }
        var summaries: [SyncedCollectionSummary] = []
        for entry in snapshot {
            guard !entry.files.isEmpty, let collection = try? CollectionFileBundle.decode(files: entry.files) else {
                continue
            }
            summaries.append(SyncedCollectionSummary(
                id: entry.id,
                name: collection.name,
                requestCount: Self.countRequests(in: collection.items),
                environmentCount: collection.environments.count,
                updatedAt: entry.updatedAt
            ))
        }
        return summaries.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Streams remote changes pulled from CloudKit (excluding local `saveCollection` pushes to prevent echo loops).
    func observeRemoteChanges() -> AsyncStream<RemoteCloudChange> {
        let token = UUID()
        return AsyncStream { continuation in
            lock.withLock {
                remoteContinuations[token] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.remoteContinuations.removeValue(forKey: token)
                }
            }
        }
    }

    func observeChanges() -> AsyncStream<WorkspaceChangeEvent> {
        let token = UUID()
        return AsyncStream { continuation in
            let state = lock.withLock { () -> WorkspaceSyncState in
                continuations[token] = continuation
                return currentSyncState
            }
            continuation.yield(.syncStateChanged(state))
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.continuations.removeValue(forKey: token)
                }
            }
        }
    }

    // MARK: Workspace Settings & Request History Sync

    func saveWorkspaceSettings(_ payloadJSON: Data) {
        let engine = lock.withLock { () -> CKSyncEngine? in
            pendingSettingsPayload = payloadJSON
            return syncEngine
        }
        guard let engine else { return }
        let recordID = CKRecord.ID(recordName: Self.settingsRecordName, zoneID: Self.zoneID)
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
    }

    func saveRequestHistory(_ payloadJSON: Data) {
        let engine = lock.withLock { () -> CKSyncEngine? in
            pendingHistoryPayload = payloadJSON
            return syncEngine
        }
        guard let engine else { return }
        let recordID = CKRecord.ID(recordName: Self.historyRecordName, zoneID: Self.zoneID)
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
    }

    // MARK: CKSyncEngine Event Handling

    fileprivate func handleSyncEvent(_ event: CKSyncEngine.Event) {
        switch event {
        case let .stateUpdate(update):
            persistEngineState(update.stateSerialization)

        case let .accountChange(change):
            switch change.changeType {
            case .signIn:
                updateSyncState(.syncing)
            case .signOut, .switchAccounts:
                let removedIDs = lock.withLock { () -> [String] in
                    let ids = Array(cachedFilesByCollection.keys)
                    cachedFilesByCollection.removeAll()
                    updatedAtByCollection.removeAll()
                    return ids
                }
                try? FileManager.default.removeItem(at: stateFileURL)
                try? FileManager.default.removeItem(at: cacheRoot.appendingPathComponent("collections", isDirectory: true))
                for id in removedIDs {
                    emit(.collectionRemoved(id: id))
                }
                updateSyncState(.unavailable(reason: "iCloud account changed or signed out."))
            @unknown default:
                break
            }

        case let .fetchedRecordZoneChanges(changes):
            applyRemoteZoneChanges(changes)

        case let .sentRecordZoneChanges(sent):
            handleSentZoneChanges(sent)

        case .willFetchChanges, .willSendChanges:
            updateSyncState(.syncing)

        case .didFetchChanges, .didSendChanges:
            updateSyncState(.synced(Date()))

        case .fetchedDatabaseChanges, .sentDatabaseChanges, .willFetchRecordZoneChanges, .didFetchRecordZoneChanges:
            break

        @unknown default:
            break
        }
    }

    fileprivate func makeNextRecordZoneChangeBatch(
        context: CKSyncEngine.SendChangesContext
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard let engine = lock.withLock({ syncEngine }) else { return nil }
        let scope = context.options.scope
        let changes = engine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        guard !changes.isEmpty else { return nil }

        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: changes) { [weak self] recordID in
            self?.buildRecord(for: recordID)
        }
    }

    private func buildRecord(for recordID: CKRecord.ID) -> CKRecord? {
        if recordID.recordName == Self.settingsRecordName {
            guard let data = lock.withLock({ pendingSettingsPayload }) else { return nil }
            let record = CKRecord(recordType: RecordType.workspaceSettings, recordID: recordID)
            record[Field.payloadJSON] = data as CKRecordValue
            record[Field.updatedAt] = Date() as CKRecordValue
            return record
        }

        if recordID.recordName == Self.historyRecordName {
            guard let data = lock.withLock({ pendingHistoryPayload }) else { return nil }
            let record = CKRecord(recordType: RecordType.requestHistory, recordID: recordID)
            record[Field.payloadJSON] = data as CKRecordValue
            record[Field.updatedAt] = Date() as CKRecordValue
            return record
        }

        guard let (collectionID, relativePath) = Self.parseCollectionFileRecordName(recordID.recordName),
              let data = lock.withLock({ cachedFilesByCollection[collectionID]?[relativePath] }) else {
            return nil
        }

        let record = CKRecord(recordType: RecordType.collectionFile, recordID: recordID)
        record[Field.collectionID] = collectionID as CKRecordValue
        record[Field.relativePath] = relativePath as CKRecordValue
        record[Field.yamlData] = data as CKRecordValue
        record[Field.sha256] = CollectionFileBundle.sha256Hex(of: data) as CKRecordValue
        record[Field.updatedAt] = Date() as CKRecordValue
        return record
    }

    private func applyRemoteZoneChanges(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) {
        var touchedCollections = Set<String>()

        for modification in changes.modifications {
            let record = modification.record
            switch record.recordType {
            case RecordType.collectionFile:
                guard let collectionID = record[Field.collectionID] as? String,
                      let relativePath = record[Field.relativePath] as? String,
                      let yamlData = record[Field.yamlData] as? Data else {
                    continue
                }
                lock.withLock {
                    cachedFilesByCollection[collectionID, default: [:]][relativePath] = yamlData
                }
                touchedCollections.insert(collectionID)

            case RecordType.workspaceSettings:
                if let data = record[Field.payloadJSON] as? Data {
                    lock.withLock { pendingSettingsPayload = data }
                    emit(.settingsUpdated(data))
                    emitRemote(.settingsUpdated(data))
                }

            case RecordType.requestHistory:
                if let data = record[Field.payloadJSON] as? Data {
                    lock.withLock { pendingHistoryPayload = data }
                    emit(.historyUpdated(data))
                    emitRemote(.historyUpdated(data))
                }

            default:
                break
            }
        }

        for deletion in changes.deletions {
            if let (collectionID, relativePath) = Self.parseCollectionFileRecordName(deletion.recordID.recordName) {
                lock.withLock {
                    cachedFilesByCollection[collectionID]?.removeValue(forKey: relativePath)
                }
                touchedCollections.insert(collectionID)
            }
        }

        let now = Date()
        for collectionID in touchedCollections {
            let files = lock.withLock { () -> [String: Data] in
                let current = cachedFilesByCollection[collectionID] ?? [:]
                if current.isEmpty {
                    cachedFilesByCollection.removeValue(forKey: collectionID)
                    updatedAtByCollection.removeValue(forKey: collectionID)
                } else {
                    updatedAtByCollection[collectionID] = now
                }
                return current
            }
            if files.isEmpty {
                emit(.collectionRemoved(id: collectionID))
                emitRemote(.collectionRemoved(id: collectionID))
                removeCollectionCacheFromDisk(id: collectionID)
            } else {
                try? persistCollectionCacheToDisk(id: collectionID, files: files, updatedAt: now)
                if let collection = try? CollectionFileBundle.decode(files: files) {
                    emit(.collectionUpdated(id: collectionID, collection: collection))
                    emitRemote(.collectionUpdated(id: collectionID, collection: collection))
                }
            }
        }
    }

    private func handleSentZoneChanges(_ sent: CKSyncEngine.Event.SentRecordZoneChanges) {
        guard let engine = lock.withLock({ syncEngine }) else { return }
        var retryChanges: [CKSyncEngine.PendingRecordZoneChange] = []

        for failedSave in sent.failedRecordSaves {
            if failedSave.error.code == .serverRecordChanged, let serverRecord = failedSave.error.serverRecord {
                // Accept latest server YAML if different, emit to ReloadDiffer / UI, and avoid losing edits.
                if serverRecord.recordType == RecordType.collectionFile,
                   let collectionID = serverRecord[Field.collectionID] as? String,
                   let relativePath = serverRecord[Field.relativePath] as? String,
                   let remoteData = serverRecord[Field.yamlData] as? Data {
                    let now = Date()
                    lock.withLock {
                        cachedFilesByCollection[collectionID, default: [:]][relativePath] = remoteData
                        updatedAtByCollection[collectionID] = now
                    }
                    let files = lock.withLock { cachedFilesByCollection[collectionID] ?? [:] }
                    try? persistCollectionCacheToDisk(id: collectionID, files: files, updatedAt: now)
                    if let collection = try? CollectionFileBundle.decode(files: files) {
                        emit(.collectionUpdated(id: collectionID, collection: collection))
                        emitRemote(.collectionUpdated(id: collectionID, collection: collection))
                    }
                }
            } else if failedSave.error.code == .zoneNotFound {
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                retryChanges.append(.saveRecord(failedSave.record.recordID))
            }
        }

        if !retryChanges.isEmpty {
            engine.state.add(pendingRecordZoneChanges: retryChanges)
        }
    }

    // MARK: Record ID Encoding

    static func collectionFileRecordID(collectionID: String, relativePath: String) -> CKRecord.ID {
        let encodedCollection = LicenseBase64URL.encode(Data(collectionID.utf8))
        let encodedPath = LicenseBase64URL.encode(Data(relativePath.utf8))
        return CKRecord.ID(recordName: "file|\(encodedCollection)|\(encodedPath)", zoneID: Self.zoneID)
    }

    static func parseCollectionFileRecordName(_ recordName: String) -> (collectionID: String, relativePath: String)? {
        let parts = recordName.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "file",
              let colData = LicenseBase64URL.decode(String(parts[1])),
              let pathData = LicenseBase64URL.decode(String(parts[2])),
              let col = String(data: colData, encoding: .utf8),
              let path = String(data: pathData, encoding: .utf8) else {
            return nil
        }
        return (col, path)
    }

    // MARK: Local Offline Cache & Engine State Persistence

    private func loadPersistedEngineState() -> CKSyncEngine.State.Serialization? {
        guard let data = try? Data(contentsOf: stateFileURL) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    private func persistEngineState(_ state: CKSyncEngine.State.Serialization) {
        do {
            try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: stateFileURL, options: .atomic)
        } catch {
            // Non-fatal: CKSyncEngine will re-fetch cleanly on next launch if state cannot be persisted.
        }
    }

    private func collectionCacheFileURL(id: String) -> URL {
        let safe = LicenseBase64URL.encode(Data(id.utf8))
        return cacheRoot.appendingPathComponent("collections/\(safe).json")
    }

    private func persistCollectionCacheToDisk(id: String, files: [String: Data], updatedAt: Date = Date()) throws {
        let fileURL = collectionCacheFileURL(id: id)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoded = Dictionary(uniqueKeysWithValues: files.map { ($0.key, $0.value.base64EncodedString()) })
        let payload: [String: Any] = [
            "id": id,
            "updatedAt": updatedAt.timeIntervalSince1970,
            "files": encoded,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: fileURL, options: .atomic)
    }

    private func removeCollectionCacheFromDisk(id: String) {
        try? FileManager.default.removeItem(at: collectionCacheFileURL(id: id))
    }

    private func loadLocalCacheFromDisk() {
        let dir = cacheRoot.appendingPathComponent("collections", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return
        }
        for url in entries where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String,
                  let rawFiles = obj["files"] as? [String: String] else {
                continue
            }
            var decoded: [String: Data] = [:]
            for (path, b64) in rawFiles {
                if let fileData = Data(base64Encoded: b64) {
                    decoded[path] = fileData
                }
            }
            cachedFilesByCollection[id] = decoded
            if let ts = obj["updatedAt"] as? TimeInterval {
                updatedAtByCollection[id] = Date(timeIntervalSince1970: ts)
            } else if let modDate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                updatedAtByCollection[id] = modDate
            } else {
                updatedAtByCollection[id] = Date()
            }
        }
    }

    private func updateSyncState(_ next: WorkspaceSyncState) {
        lock.withLock { currentSyncState = next }
        emit(.syncStateChanged(next))
    }

    private func emit(_ event: WorkspaceChangeEvent) {
        let active = lock.withLock { Array(continuations.values) }
        for continuation in active {
            continuation.yield(event)
        }
    }

    private func emitRemote(_ change: RemoteCloudChange) {
        let active = lock.withLock { Array(remoteContinuations.values) }
        for continuation in active {
            continuation.yield(change)
        }
    }

    private static func countRequests(in items: [CollectionItem]) -> Int {
        var total = 0
        for item in items {
            switch item {
            case .request:
                total += 1
            case let .folder(folder):
                total += countRequests(in: folder.items)
            }
        }
        return total
    }
}

private final class SyncEngineDelegateBridge: CKSyncEngineDelegate, @unchecked Sendable {
    private weak var owner: CloudKitStorageProvider?

    init(owner: CloudKitStorageProvider) {
        self.owner = owner
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        owner?.handleSyncEvent(event)
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await owner?.makeNextRecordZoneChangeBatch(context: context)
    }
}

/// Observable coordinator bridging `CloudKitStorageProvider`, `LicenseManager`, and Settings > iCloud Sync.
@MainActor
@Observable
final class CloudSyncCoordinator {
    static let shared = CloudSyncCoordinator()

    let provider: CloudKitStorageProvider
    private(set) var syncState: WorkspaceSyncState = .idle
    private(set) var syncedCollections: [SyncedCollectionSummary] = []
    private var observerTask: Task<Void, Never>?

    init(provider: CloudKitStorageProvider = CloudKitStorageProvider()) {
        self.provider = provider
        self.syncedCollections = provider.listCachedCollections()
        startObserving()
    }

    var isEligibleForICloudSync: Bool {
        LicenseManager.shared.canUseICloudSync
    }

    var hasCloudKitEntitlement: Bool {
        CloudKitEntitlementProbe.hasCloudKitEntitlement(containerID: provider.containerIdentifier)
    }

    var hasICloudKeychainEntitlement: Bool {
        CloudKitEntitlementProbe.hasKeychainAccessGroupEntitlement()
    }

    /// Local YAML mirror directory where iCloud-synced collections are materialized for editing,
    /// FSEvents reload, Collection Runner, and offline access.
    static func mirrorDirectory(for collectionID: String) -> URL {
        let base: URL
        if SecretStoreChoice.inMemory {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("specly-icloud-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            base = appSupport
                .appendingPathComponent("dev.specly.app", isDirectory: true)
                .appendingPathComponent("iCloudCollections", isDirectory: true)
        }
        let slug = DiskCollectionStore.sanitiseFileName(collectionID, fallback: "collection", reserved: [])
        let shortHash = String(CollectionFileBundle.sha256Hex(of: Data(collectionID.utf8)).prefix(8))
        return base.appendingPathComponent("\(slug)-\(shortHash)", isDirectory: true)
    }

    func startIfEnabled() {
        guard AppSettings.shared.iCloudSyncEnabled, isEligibleForICloudSync else {
            provider.stop()
            return
        }
        Task {
            _ = await provider.start()
            refreshSyncedCollections()
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEligibleForICloudSync || !enabled else { return }
        AppSettings.shared.iCloudSyncEnabled = enabled
        if enabled {
            Task {
                _ = await provider.start()
                refreshSyncedCollections()
            }
        } else {
            provider.stop()
        }
    }

    func syncNow() {
        guard AppSettings.shared.iCloudSyncEnabled, isEligibleForICloudSync else { return }
        Task {
            await provider.syncNow()
            refreshSyncedCollections()
        }
    }

    func refreshSyncedCollections() {
        syncedCollections = provider.listCachedCollections()
    }

    func observeRemoteChanges() -> AsyncStream<RemoteCloudChange> {
        provider.observeRemoteChanges()
    }

    /// Materializes a synced iCloud collection into its local YAML mirror directory and returns that folder URL.
    func materializeCollection(id: String) async throws -> URL {
        let collection = try await provider.loadCollection(id: id)
        let mirrorURL = Self.mirrorDirectory(for: id)
        try FileManager.default.createDirectory(at: mirrorURL, withIntermediateDirectories: true)
        try CollectionWriter().write(collection, to: mirrorURL)
        return mirrorURL
    }

    /// Mirrors a saved local collection into CloudKit Private DB when Individual Pro iCloud Sync is active.
    func enqueueCollectionSave(_ collection: SpeclyCollection) {
        guard AppSettings.shared.iCloudSyncEnabled, isEligibleForICloudSync else { return }
        var snapshot = collection
        snapshot.id = CloudKitStorageProvider.canonicalCollectionID(for: snapshot)
        Task { [provider] in
            try? await provider.saveCollection(snapshot)
        }
    }

    private func startObserving() {
        observerTask?.cancel()
        observerTask = Task { [weak self] in
            guard let self else { return }
            for await event in provider.observeChanges() {
                switch event {
                case let .syncStateChanged(state):
                    self.syncState = state
                    if case .synced = state {
                        self.refreshSyncedCollections()
                    }
                case .collectionUpdated, .collectionRemoved:
                    self.refreshSyncedCollections()
                case .settingsUpdated, .historyUpdated:
                    break
                }
            }
        }
    }
}
