import Foundation
import SpeclyCore

/// Live file watching and three-way `ReloadDiffer` integration for open disk YAML collections.
@MainActor
extension AppModel {
    /// Starts watching the open disk collection folder for external YAML edits (e.g. `git pull`
    /// or edits in another editor). Replaces any previously running watcher.
    func startWatchingDiskCollection(_ store: DiskCollectionStore) {
        guard mode == .live else { return }
        pendingReloadConflict = nil
        reloadCoordinator.startWatching(
            root: store.rootURL,
            loaded: store.collection,
            localProvider: { [weak self] in self?.currentEditedDiskCollection() },
            onOutcome: { [weak self] outcome in self?.handleReloadOutcome(outcome) }
        )
    }

    /// Stops watching the active disk collection (called when switching workspaces or closing the window).
    func stopWatchingDiskCollection() {
        reloadCoordinator.stop()
        withMotion(Motion.fast) {
            pendingReloadConflict = nil
        }
    }

    /// Restarts watching when a previously closed window is shown again with an open disk collection.
    func resumeWatchingDiskCollectionIfNeeded() {
        guard mode == .live, let diskStore, !reloadCoordinator.isWatching else { return }
        startWatchingDiskCollection(diskStore)
    }

    /// Runs an in-app disk write with self-write suppression so our own Save never triggers a false reload.
    func performDiskSelfWrite<T>(_ work: () throws -> T) rethrows -> T {
        reloadCoordinator.beginSelfWrite()
        do {
            let result = try work()
            if let diskStore {
                reloadCoordinator.endSelfWrite(collection: diskStore.collection)
            }
            return result
        } catch {
            if let diskStore {
                reloadCoordinator.endSelfWrite(collection: reloadCoordinator.loadedCollection ?? diskStore.collection)
            }
            throw error
        }
    }

    /// Applies the user's choices from `ReloadConflictSheet` ("Keep my edits" vs "Use disk version"),
    /// reconciles memory and disk, clears the conflict banner, and pushes a confirmation toast.
    func applyReloadConflictResolution(choices: [ReloadItem: ReloadConflictChoice]) {
        guard let pending = pendingReloadConflict, let diskStore else { return }
        let (resolved, needsDiskPersist) = ReloadConflictResolver.resolve(pending: pending, choices: choices)
        let keptEdits = Set(pending.diff.keptEdits)
        let conflictCount = pending.conflictCount

        let updatedStore = makeReloadedStore(rootURL: diskStore.rootURL, collection: resolved, preferredEnvironment: diskStore.activeEnvironmentName)
        replaceDiskStore(updatedStore)

        if needsDiskPersist {
            performDiskSelfWrite {
                _ = try? updatedStore.persist(syncToCloud: true)
            }
        } else {
            performDiskSelfWrite {
                _ = try? updatedStore.persist(syncToCloud: false)
            }
            reloadCoordinator.updateLoadedSnapshot(pending.diskCollection)
        }

        syncWorkspaceAfterReload(updatedStore, keptEdits: keptEdits, forceRefreshItems: Set(pending.diff.conflicts.map(\.item)))

        withMotion(Motion.fast) {
            pendingReloadConflict = nil
        }

        let title = conflictCount == 1
            ? String(localized: "Resolved 1 reload conflict")
            : String(localized: "Resolved \(conflictCount) reload conflicts")
        reloadToasts.push(title, symbol: "checkmark.circle.fill", tone: .ok, key: "disk-reload-resolved")
    }

    // MARK: Internal reload pipeline

    private func handleReloadOutcome(_ outcome: ReloadOutcome) {
        switch outcome {
        case let .cleanReload(diff, disk):
            guard let diskStore else { return }
            let updatedStore = makeReloadedStore(
                rootURL: diskStore.rootURL,
                collection: diff.merged,
                preferredEnvironment: diskStore.activeEnvironmentName
            )
            replaceDiskStore(updatedStore)
            reloadCoordinator.updateLoadedSnapshot(disk)
            syncWorkspaceAfterReload(updatedStore, keptEdits: Set(diff.keptEdits), forceRefreshItems: [])

            if pendingReloadConflict != nil {
                withMotion(Motion.fast) {
                    pendingReloadConflict = nil
                }
            }

            let totalChanged = diff.added.count + diff.removed.count + diff.changed.count
            let title = totalChanged == 1
                ? String(localized: "Reloaded 1 file from disk")
                : String(localized: "Reloaded \(totalChanged) files from disk")
            let detail = Self.cleanReloadDetail(for: diff)
            reloadToasts.push(title, detail: detail, symbol: "arrow.triangle.2.circlepath", tone: .ok, key: "disk-reload")

        case let .conflict(pending):
            withMotion(Motion.base) {
                pendingReloadConflict = pending
            }
            onReloadConflictDetected?()
        }
    }

    private func makeReloadedStore(
        rootURL: URL,
        collection: SpeclyCollection,
        preferredEnvironment: String?
    ) -> DiskCollectionStore {
        let store = DiskCollectionStore(rootURL: rootURL, collection: collection)
        if let preferredEnvironment, collection.environment(named: preferredEnvironment) != nil {
            store.selectEnvironment(preferredEnvironment)
        }
        return store
    }

    private func syncWorkspaceAfterReload(
        _ store: DiskCollectionStore,
        keptEdits: Set<ReloadItem>,
        forceRefreshItems: Set<ReloadItem>
    ) {
        let flat = store.flattened()
        let previousSpec = (url: live?.specURL, loaded: live?.hasSpec)
        let reloaded = diskLiveAPI(for: store, groups: flat.groups)
        live = reloaded
        // `openapi.source` was edited, or its file appeared or went away: check the new state from the start.
        if previousSpec.url != reloaded.specURL || previousSpec.loaded != reloaded.hasSpec {
            specValidators = nil
            pendingSpecChange = nil
            startSpecChecks()
        }

        baseURL = store.activeEnvironmentName ?? ""
        rebuildAuthStoreForDisk(store, requests: flat.requests, folders: flat.folders)

        let validRequestIDs = Set(flat.requests.map(\.id))
        let keptRequestIDs = Set(keptEdits.filter { $0.kind == .request }.map(\.path))
        let forcedRequestIDs = Set(forceRefreshItems.filter { $0.kind == .request }.map(\.path))

        for id in Array(drafts.keys) {
            if !validRequestIDs.contains(id) {
                drafts.removeValue(forKey: id)
            } else if forcedRequestIDs.contains(id) || !keptRequestIDs.contains(id) {
                if let entry = store.request(id: id) {
                    drafts[id] = RequestDraft(operationID: id, diskRequest: entry.request)
                }
            }
        }

        if selectedRequestID.isEmpty || !validRequestIDs.contains(selectedRequestID) {
            selectedRequestID = flat.groups.first?.items.first?.id ?? ""
        }
        ensureDraft()
        onDiskCollectionReloaded?()
    }

    /// Builds the user's current in-memory collection by overlaying any active `drafts` onto
    /// `diskStore.collection`, so unsaved edits are preserved and compared accurately by `ReloadDiffer`.
    func currentEditedDiskCollection() -> SpeclyCollection? {
        guard let diskStore else { return nil }
        var edited = diskStore.collection
        for (id, draft) in drafts {
            Self.applyDraft(draft, toRequestID: id, in: &edited)
        }
        return edited
    }

    private static func applyDraft(_ draft: RequestDraft, toRequestID id: String, in collection: inout SpeclyCollection) {
        let parts = id.split(separator: "/").map(String.init)
        guard let targetName = parts.last else { return }
        let folderSegments = Array(parts.dropLast())

        func walk(_ items: inout [CollectionItem], remaining: ArraySlice<String>) {
            guard let head = remaining.first else {
                guard let index = items.firstIndex(where: { item in
                    if case let .request(req) = item { return req.name == targetName }
                    return false
                }), case var .request(request) = items[index] else {
                    return
                }
                request.method = draft.method.uppercased()
                if let diskURL = draft.diskURLTemplate {
                    request.url = diskURL
                }
                request.query = draft.params
                    .filter { $0.location == .query && !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
                    .map { SpeclyCore.Parameter(name: $0.name, value: $0.value, enabled: $0.enabled) }
                request.headers = draft.params
                    .filter { $0.location == .header && !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
                    .map { SpeclyCore.Parameter(name: $0.name, value: $0.value, enabled: $0.enabled) }
                request.body = draft.diskBody
                items[index] = .request(request)
                return
            }
            guard let index = items.firstIndex(where: { item in
                if case let .folder(folder) = item { return folder.name == head }
                return false
            }), case var .folder(folder) = items[index] else {
                return
            }
            walk(&folder.items, remaining: remaining.dropFirst())
            items[index] = .folder(folder)
        }

        walk(&collection.items, remaining: folderSegments[...])
    }

    // MARK: iCloud Sync pull-side live reload & merge

    /// Subscribes to remote CloudKit pulls so edits made on another Mac merge cleanly into the
    /// open YAML collection via `ReloadDiffer` (or surface `ReloadConflictSheet` when conflicting
    /// with unsaved local drafts).
    func startObservingCloudSync() {
        guard mode == .live else { return }
        cloudSyncTask?.cancel()
        cloudSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await change in CloudSyncCoordinator.shared.observeRemoteChanges() {
                guard !Task.isCancelled else { break }
                switch change {
                case let .collectionUpdated(id, remote):
                    self.applyRemoteCloudCollectionUpdate(id: id, remote: remote)
                case let .collectionRemoved(id):
                    self.handleRemoteCloudCollectionRemoval(id: id)
                case .settingsUpdated, .historyUpdated:
                    break
                }
            }
        }
    }

    func stopObservingCloudSync() {
        cloudSyncTask?.cancel()
        cloudSyncTask = nil
    }

    /// Reconciles an incoming remote CloudKit collection snapshot against the currently open disk collection.
    func applyRemoteCloudCollectionUpdate(id: String, remote: SpeclyCollection) {
        guard mode == .live,
              AppSettings.shared.iCloudSyncEnabled,
              LicenseManager.shared.canUseICloudSync,
              let diskStore else {
            return
        }

        let openID = CloudKitStorageProvider.canonicalCollectionID(for: diskStore.collection)
        guard openID == id else { return }

        let loaded = reloadCoordinator.loadedCollection ?? diskStore.collection
        let local = currentEditedDiskCollection() ?? diskStore.collection

        // Normalize implicit `id == name` injected during push so header comparison never causes a false diff.
        var normalizedRemote = remote
        if loaded.id == nil, normalizedRemote.id == loaded.name {
            normalizedRemote.id = nil
        }

        if normalizedRemote == loaded {
            return
        }

        let diff = ReloadDiffer.diff(loaded: loaded, edited: local, disk: normalizedRemote)
        guard !diff.isEmpty else { return }

        if diff.conflicts.isEmpty {
            let updatedStore = makeReloadedStore(
                rootURL: diskStore.rootURL,
                collection: diff.merged,
                preferredEnvironment: diskStore.activeEnvironmentName
            )
            replaceDiskStore(updatedStore)
            performDiskSelfWrite {
                _ = try? updatedStore.persist(syncToCloud: false)
            }
            reloadCoordinator.updateLoadedSnapshot(normalizedRemote)
            syncWorkspaceAfterReload(updatedStore, keptEdits: Set(diff.keptEdits), forceRefreshItems: [])

            if pendingReloadConflict != nil {
                withMotion(Motion.fast) {
                    pendingReloadConflict = nil
                }
            }

            let totalChanged = diff.added.count + diff.removed.count + diff.changed.count
            let title = totalChanged == 1
                ? String(localized: "Synced 1 change from iCloud")
                : String(localized: "Synced \(totalChanged) changes from iCloud")
            let detail = Self.cleanReloadDetail(for: diff)
            reloadToasts.push(title, detail: detail, symbol: "icloud.and.arrow.down", tone: .ok, key: "icloud-sync")
        } else {
            let pending = PendingReloadConflict(
                diff: diff,
                diskCollection: normalizedRemote,
                localCollection: local,
                detectedAt: Date()
            )
            withMotion(Motion.base) {
                pendingReloadConflict = pending
            }
            onReloadConflictDetected?()
        }
    }

    private func handleRemoteCloudCollectionRemoval(id: String) {
        guard mode == .live, let diskStore else { return }
        let openID = CloudKitStorageProvider.canonicalCollectionID(for: diskStore.collection)
        guard openID == id else { return }
        reloadToasts.push(
            String(localized: "Collection removed from iCloud"),
            detail: String(localized: "Your local YAML files were kept on disk."),
            symbol: "icloud.slash",
            tone: .neutral,
            key: "icloud-removed"
        )
    }

    private static func cleanReloadDetail(for diff: ReloadDiff) -> String? {
        var parts: [String] = []
        if !diff.changed.isEmpty {
            parts.append(String(localized: "\(diff.changed.count) updated"))
        }
        if !diff.added.isEmpty {
            parts.append(String(localized: "\(diff.added.count) added"))
        }
        if !diff.removed.isEmpty {
            parts.append(String(localized: "\(diff.removed.count) removed"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
