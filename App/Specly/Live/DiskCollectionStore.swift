import Foundation
import SpeclyCore
import SpeclyOpenAPI

/// Reads, mutates, and persists a Specly YAML collection folder on disk using
/// `SpeclyCore.CollectionReader` and `SpeclyCore.CollectionWriter`.
///
/// Every write passes through `CollectionWriter`, so untouched files keep their exact
/// bytes and timestamps for clean git diffs.
@MainActor
final class DiskCollectionStore {
    let rootURL: URL
    private(set) var collection: SpeclyCollection
    private(set) var activeEnvironmentName: String?

    private let reader = CollectionReader()
    private let writer = CollectionWriter()

    /// Flattened view of one request in the collection, with its sidebar path ID and folder tag.
    struct RequestEntry: Sendable {
        let id: String
        let tag: String?
        let request: SpeclyCore.Request
        let folders: [SpeclyCore.Folder]
    }

    /// Flattened view of one folder in the collection, keyed by its sidebar tag path.
    struct FolderEntry: Sendable {
        let tag: String
        let folder: SpeclyCore.Folder
    }

    init(rootURL: URL, collection: SpeclyCollection) {
        self.rootURL = rootURL
        self.collection = collection
        self.activeEnvironmentName = collection.environments.first?.name
    }

    // MARK: Open and create

    /// Reads an existing YAML collection folder (`collection.yaml` at root).
    static func open(at root: URL) throws -> DiskCollectionStore {
        let collection = try CollectionReader().read(at: root)
        return DiskCollectionStore(rootURL: root, collection: collection)
    }

    /// Initializes a new YAML collection folder on disk with `collection.yaml` and an optional starter request.
    static func createEmpty(at root: URL, name: String, firstRequest: SpeclyCore.Request? = nil) throws -> DiskCollectionStore {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = cleanName.isEmpty ? (root.lastPathComponent.isEmpty ? "Collection" : root.lastPathComponent) : cleanName
        var collection = SpeclyCollection.create(name: title)
        if let firstRequest {
            let safe = Self.sanitiseFileName(firstRequest.name, fallback: "request", reserved: ["collection"])
            var request = firstRequest
            request.name = safe
            collection.items = [.request(request)]
            collection.order = [CollectionItem.request(request).entryName]
        }
        try CollectionWriter().write(collection, to: root)
        return DiskCollectionStore(rootURL: root, collection: collection)
    }

    // MARK: Reading into UI models

    /// Flattens every request and folder in display order (`orderedItems`).
    func flattened() -> (groups: [RequestGroup], requests: [RequestEntry], folders: [FolderEntry]) {
        var rootItems: [RequestItem] = []
        var folderGroups: [RequestGroup] = []
        var requests: [RequestEntry] = []
        var folders: [FolderEntry] = []

        func walk(_ items: [CollectionItem], folderTrail: [SpeclyCore.Folder]) {
            let tag = folderTrail.map(\.name).joined(separator: " / ")
            var localRequests: [RequestItem] = []
            for item in items {
                switch item {
                case let .request(request):
                    let id = (folderTrail.map(\.name) + [request.name]).joined(separator: "/")
                    requests.append(RequestEntry(id: id, tag: tag.isEmpty ? nil : tag, request: request, folders: folderTrail))
                    let row = Self.requestItem(id: id, request: request)
                    if folderTrail.isEmpty {
                        rootItems.append(row)
                    } else {
                        localRequests.append(row)
                    }
                case let .folder(folder):
                    let nextTrail = folderTrail + [folder]
                    let nextTag = nextTrail.map(\.name).joined(separator: " / ")
                    folders.append(FolderEntry(tag: nextTag, folder: folder))
                    walk(folder.orderedItems, folderTrail: nextTrail)
                }
            }
            if !folderTrail.isEmpty && !localRequests.isEmpty {
                folderGroups.append(RequestGroup(tag: tag, items: localRequests))
            }
        }

        walk(collection.orderedItems, folderTrail: [])

        var groups: [RequestGroup] = []
        if !rootItems.isEmpty {
            groups.append(RequestGroup(tag: "", items: rootItems))
        }
        groups.append(contentsOf: folderGroups)
        return (groups, requests, folders)
    }

    /// Returns the display `RequestItem` for a disk `Request`.
    static func requestItem(id: String, request: SpeclyCore.Request) -> RequestItem {
        let method = HTTPMethod(rawValue: request.method.uppercased()) ?? .OTHER
        let displayPath = Self.displayPath(for: request.url)
        return RequestItem(
            id: id,
            method: method,
            path: displayPath,
            status: .none,
            title: request.name)
    }

    /// Short path shown under the request name in the sidebar: strips leading `{{baseUrl}}` when present.
    nonisolated static func displayPath(for url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        for prefix in ["{{baseUrl}}", "{{base_url}}", "{{BASE_URL}}"] where trimmed.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count))
            return rest.isEmpty ? "/" : rest
        }
        return trimmed
    }

    /// Existing folder paths (for the New Request folder picker).
    var folderPaths: [String] {
        var out: [String] = []
        func walk(_ items: [CollectionItem], prefix: [String]) {
            for item in items {
                if case let .folder(folder) = item {
                    let next = prefix + [folder.name]
                    out.append(next.joined(separator: "/"))
                    walk(folder.orderedItems, prefix: next)
                }
            }
        }
        walk(collection.orderedItems, prefix: [])
        return out
    }

    /// Looks up a request by its relative path ID (`users/get-user`).
    func request(id: String) -> (request: SpeclyCore.Request, folders: [SpeclyCore.Folder])? {
        collection.request(at: id)
    }

    /// Loads the local OpenAPI spec referenced by `collection.yaml` (`openapi.source`), if it points to a local file.
    func loadLinkedLocalSpec() -> (parsed: ParsedSpec, url: URL)? {
        guard let source = collection.openAPI?.source.trimmingCharacters(in: .whitespacesAndNewlines),
              !source.isEmpty,
              !source.contains("://") || source.hasPrefix("file://") else {
            return nil
        }
        let fileURL: URL
        if source.hasPrefix("file://"), let parsedURL = URL(string: source) {
            fileURL = parsedURL
        } else if source.hasPrefix("/") {
            fileURL = URL(fileURLWithPath: source)
        } else {
            fileURL = rootURL.appendingPathComponent(source).standardizedFileURL
        }
        guard let data = try? Data(contentsOf: fileURL),
              let parsed = try? SpecParser.parse(data) else {
            return nil
        }
        return (parsed, fileURL)
    }

    // MARK: Environments

    var environmentNames: [String] { collection.environments.map(\.name) }

    var activeEnvironment: SpeclyCore.Environment? {
        guard let activeEnvironmentName else { return nil }
        return collection.environment(named: activeEnvironmentName)
    }

    func selectEnvironment(_ name: String?) {
        if let name, collection.environment(named: name) != nil {
            activeEnvironmentName = name
        } else if name == nil || name?.isEmpty == true {
            activeEnvironmentName = nil
        }
    }

    /// Adds a new environment file (`environments/<name>.yaml`) and selects it.
    @discardableResult
    func addEnvironment(named rawName: String, baseURL: String? = nil) throws -> String {
        let baseName = Self.sanitiseFileName(rawName, fallback: "local", reserved: [])
        let unique = Self.uniqueName(baseName, existing: Set(collection.environments.map(\.name)))
        var vars: [EnvironmentVariable] = []
        if let baseURL = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !baseURL.isEmpty {
            vars.append(EnvironmentVariable(name: "baseUrl", value: baseURL))
        }
        collection.environments.append(SpeclyCore.Environment(name: unique, variables: vars))
        collection.environments.sort { $0.name < $1.name }
        activeEnvironmentName = unique
        try persist()
        return unique
    }

    // MARK: Mutations

    /// Adds a new request to the collection (at root or inside `folderPath`, creating intermediate folders if needed)
    /// and writes it cleanly via `CollectionWriter`. Returns the new request's ID.
    @discardableResult
    func addRequest(name rawName: String, method: String, url: String, folderPath: String? = nil) throws -> String {
        let segments = (folderPath ?? "")
            .split(separator: "/")
            .map { Self.sanitiseFileName(String($0), fallback: "folder", reserved: []) }
            .filter { !$0.isEmpty }
        // Guard reserved root folder names (`environments`, `files`).
        let safeSegments: [String] = segments.enumerated().map { index, segment in
            if index == 0, segment == CollectionFiles.environmentsDirectory || segment == CollectionFiles.filesDirectory {
                return "\(segment)-requests"
            }
            return segment
        }
        let reservedRequestNames: Set<String> = safeSegments.isEmpty ? ["collection"] : ["folder"]
        let baseName = Self.sanitiseFileName(rawName, fallback: "new-request", reserved: reservedRequestNames)
        let cleanMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)

        let existing = existingRequestNames(in: safeSegments)
        let finalName = Self.uniqueName(baseName, existing: existing.union(reservedRequestNames))
        let newRequest = SpeclyCore.Request(
            name: finalName,
            method: cleanMethod.isEmpty ? "GET" : cleanMethod,
            url: cleanURL.isEmpty ? "{{baseUrl}}/" : cleanURL)

        let previous = collection
        insertRequest(newRequest, into: safeSegments)
        do {
            try persist()
        } catch {
            collection = previous
            throw error
        }
        return (safeSegments + [finalName]).joined(separator: "/")
    }

    /// Adds a fully populated `SpeclyCore.Request` (preserving query, headers, auth, and body) to the
    /// collection and writes it cleanly via `CollectionWriter`. Returns the new request's ID.
    @discardableResult
    func addRequest(_ request: SpeclyCore.Request, folderPath: String? = nil) throws -> String {
        let segments = (folderPath ?? "")
            .split(separator: "/")
            .map { Self.sanitiseFileName(String($0), fallback: "folder", reserved: []) }
            .filter { !$0.isEmpty }
        let safeSegments: [String] = segments.enumerated().map { index, segment in
            if index == 0, segment == CollectionFiles.environmentsDirectory || segment == CollectionFiles.filesDirectory {
                return "\(segment)-requests"
            }
            return segment
        }
        let reservedRequestNames: Set<String> = safeSegments.isEmpty ? ["collection"] : ["folder"]
        let baseName = Self.sanitiseFileName(request.name, fallback: "captured-request", reserved: reservedRequestNames)
        let existing = existingRequestNames(in: safeSegments)
        let finalName = Self.uniqueName(baseName, existing: existing.union(reservedRequestNames))

        var saved = request
        saved.name = finalName
        let cleanMethod = saved.method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        saved.method = cleanMethod.isEmpty ? "GET" : cleanMethod
        let cleanURL = saved.url.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.url = cleanURL.isEmpty ? "{{baseUrl}}/" : cleanURL

        let previous = collection
        insertRequest(saved, into: safeSegments)
        do {
            try persist()
        } catch {
            collection = previous
            throw error
        }
        return (safeSegments + [finalName]).joined(separator: "/")
    }

    /// Creates an empty folder (and any intermediate parent folders) in the collection and persists it.
    @discardableResult
    func addFolder(path rawPath: String) throws -> String {
        let segments = rawPath
            .split(separator: "/")
            .map { Self.sanitiseFileName(String($0), fallback: "folder", reserved: []) }
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else {
            throw CollectionError(.unreadable, file: CollectionFiles.folderFileName, "Folder name cannot be empty.")
        }
        let safeSegments: [String] = segments.enumerated().map { index, segment in
            if index == 0, segment == CollectionFiles.environmentsDirectory || segment == CollectionFiles.filesDirectory {
                return "\(segment)-requests"
            }
            return segment
        }
        let previous = collection
        ensureFolder(segments: safeSegments)
        do {
            try persist()
        } catch {
            collection = previous
            throw error
        }
        return safeSegments.joined(separator: "/")
    }

    /// Duplicates an existing request inside its same folder with a unique name and persists it.
    @discardableResult
    func duplicateRequest(id: String) throws -> String {
        guard let existing = request(id: id) else {
            throw CollectionError(.unreadable, file: "\(id).yaml", "Request not found.")
        }
        let folderNames = existing.folders.map(\.name)
        let folderPath = folderNames.isEmpty ? nil : folderNames.joined(separator: "/")
        var copy = existing.request
        copy.name = "\(existing.request.name)-copy"
        return try addRequest(copy, folderPath: folderPath)
    }

    /// Deletes a request from the collection model and removes its YAML file on disk.
    func deleteRequest(id: String) throws {
        let parts = id.split(separator: "/").map(String.init)
        guard let targetName = parts.last else { return }
        let folderSegments = Array(parts.dropLast())

        guard removeRequest(named: targetName, in: folderSegments) else { return }

        let dir = folderSegments.reduce(rootURL) { $0.appendingPathComponent($1, isDirectory: true) }
        let fm = FileManager.default
        for ext in ["yaml", "yml"] {
            let fileURL = dir.appendingPathComponent("\(targetName).\(ext)")
            if fm.fileExists(atPath: fileURL.path) {
                try? fm.removeItem(at: fileURL)
            }
        }
        try persist()
    }

    /// Updates a request's method, query, headers, body, and URL from an edited `RequestDraft`.
    /// Only writes to disk when the model actually changed.
    func updateRequest(id: String, from draft: RequestDraft) throws {
        let before = collection
        guard mutateRequest(id: id, { request in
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
        }) else {
            return
        }
        guard collection != before else { return }
        try persist()
    }

    /// Updates a request's name, method, and URL (e.g. from Edit Request), returning the (possibly renamed) request ID.
    @discardableResult
    func updateRequestMetadata(id: String, name rawName: String, method: String, url: String) throws -> String {
        let parts = id.split(separator: "/").map(String.init)
        guard let oldName = parts.last else { return id }
        let folderSegments = Array(parts.dropLast())
        let reserved: Set<String> = folderSegments.isEmpty ? ["collection"] : ["folder"]
        let proposed = Self.sanitiseFileName(rawName, fallback: oldName, reserved: reserved)
        var siblings = existingRequestNames(in: folderSegments)
        siblings.remove(oldName)
        let newName = proposed == oldName ? oldName : Self.uniqueName(proposed, existing: siblings.union(reserved))
        let cleanMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)

        let before = collection
        guard mutateRequest(id: id, { request in
            request.name = newName
            if !cleanMethod.isEmpty { request.method = cleanMethod }
            if !cleanURL.isEmpty { request.url = cleanURL }
        }) else {
            return id
        }
        if newName != oldName {
            renameOrderEntry(in: folderSegments, oldName: oldName, newName: newName)
        }
        if collection != before {
            try persist()
        }
        return (folderSegments + [newName]).joined(separator: "/")
    }

    /// Syncs auth, variables, captures, environments, and identities from `AuthSettingsStore` back to the YAML collection.
    func sync(from authStore: AuthSettingsStore) throws {
        let before = collection
        let settings = authStore.settings

        collection.auth = settings.api == .inherit ? .none : settings.api
        collection.variables = settings.apiVariables ?? []
        collection.scripts = settings.apiScripts ?? []

        // Sync environments & identities (never writes secret values: `EnvironmentVariable` keeps `value: nil, secret: true`).
        var envByName = Dictionary(uniqueKeysWithValues: collection.environments.map { ($0.name, $0) })
        for liveEnv in settings.environments where !liveEnv.name.isEmpty {
            if var existing = envByName[liveEnv.name] {
                existing.variables = liveEnv.variables
                existing.identities = liveEnv.identities
                existing.defaultIdentity = liveEnv.defaultIdentity
                envByName[liveEnv.name] = existing
            } else {
                envByName[liveEnv.name] = SpeclyCore.Environment(
                    name: liveEnv.name,
                    variables: liveEnv.variables,
                    identities: liveEnv.identities,
                    defaultIdentity: liveEnv.defaultIdentity)
            }
        }
        collection.environments = envByName.values.sorted { $0.name < $1.name }

        // Sync folder-level and request-level auth, variables, and captures.
        func syncItems(_ items: inout [CollectionItem], folderTrail: [String]) {
            for index in items.indices {
                switch items[index] {
                case var .request(request):
                    let id = (folderTrail + [request.name]).joined(separator: "/")
                    if let auth = settings.operations[id] {
                        request.auth = auth
                    } else if request.auth != .inherit {
                        request.auth = .inherit
                    }
                    request.variables = settings.operationVariables?[id] ?? []
                    request.captures = settings.captures?[id] ?? []
                    request.scripts = settings.operationScripts?[id] ?? []
                    items[index] = .request(request)
                case var .folder(folder):
                    let nextTrail = folderTrail + [folder.name]
                    let tag = nextTrail.joined(separator: " / ")
                    if let auth = settings.tags[tag] {
                        folder.auth = auth
                    } else if folder.auth != .inherit {
                        folder.auth = .inherit
                    }
                    folder.variables = settings.tagVariables?[tag] ?? []
                    folder.scripts = settings.tagScripts?[tag] ?? []
                    syncItems(&folder.items, folderTrail: nextTrail)
                    items[index] = .folder(folder)
                }
            }
        }
        syncItems(&collection.items, folderTrail: [])

        guard collection != before else { return }
        try persist()
    }

    @discardableResult
    func persist() throws -> WriteReport {
        try writer.write(collection, to: rootURL)
    }

    // MARK: Tree helpers

    private func existingRequestNames(in folderSegments: [String]) -> Set<String> {
        var items = collection.items
        for segment in folderSegments {
            guard case let .folder(folder)? = items.first(where: { if case let .folder(f) = $0 { f.name == segment } else { false } }) else {
                return []
            }
            items = folder.items
        }
        return Set(items.compactMap { if case let .request(r) = $0 { r.name } else { nil } })
    }

    private func insertRequest(_ request: SpeclyCore.Request, into folderSegments: [String]) {
        func insert(into items: inout [CollectionItem], order: inout [String], remaining: ArraySlice<String>) {
            guard let head = remaining.first else {
                let item = CollectionItem.request(request)
                items.append(item)
                items.sort { $0.entryName < $1.entryName }
                if !order.isEmpty && !order.contains(item.entryName) {
                    order.append(item.entryName)
                }
                return
            }
            if let index = items.firstIndex(where: { if case let .folder(f) = $0 { f.name == head } else { false } }),
               case var .folder(folder) = items[index] {
                var subItems = folder.items
                var subOrder = folder.order
                insert(into: &subItems, order: &subOrder, remaining: remaining.dropFirst())
                folder.items = subItems
                folder.order = subOrder
                items[index] = .folder(folder)
            } else {
                var folder = SpeclyCore.Folder(name: head)
                var subItems = folder.items
                var subOrder = folder.order
                insert(into: &subItems, order: &subOrder, remaining: remaining.dropFirst())
                folder.items = subItems
                folder.order = subOrder
                let folderItem = CollectionItem.folder(folder)
                items.append(folderItem)
                items.sort { $0.entryName < $1.entryName }
                if !order.isEmpty && !order.contains(folderItem.entryName) {
                    order.append(folderItem.entryName)
                }
            }
        }
        var items = collection.items
        var order = collection.order
        insert(into: &items, order: &order, remaining: folderSegments[...])
        collection.items = items
        collection.order = order
    }

    private func ensureFolder(segments: [String]) {
        func walk(into items: inout [CollectionItem], order: inout [String], remaining: ArraySlice<String>) {
            guard let head = remaining.first else { return }
            if let index = items.firstIndex(where: { if case let .folder(f) = $0 { f.name == head } else { false } }),
               case var .folder(folder) = items[index] {
                var subItems = folder.items
                var subOrder = folder.order
                walk(into: &subItems, order: &subOrder, remaining: remaining.dropFirst())
                folder.items = subItems
                folder.order = subOrder
                items[index] = .folder(folder)
            } else {
                var folder = SpeclyCore.Folder(name: head)
                var subItems = folder.items
                var subOrder = folder.order
                walk(into: &subItems, order: &subOrder, remaining: remaining.dropFirst())
                folder.items = subItems
                folder.order = subOrder
                let folderItem = CollectionItem.folder(folder)
                items.append(folderItem)
                items.sort { $0.entryName < $1.entryName }
                if !order.isEmpty && !order.contains(folderItem.entryName) {
                    order.append(folderItem.entryName)
                }
            }
        }
        var items = collection.items
        var order = collection.order
        walk(into: &items, order: &order, remaining: segments[...])
        collection.items = items
        collection.order = order
    }

    @discardableResult
    private func removeRequest(named targetName: String, in folderSegments: [String]) -> Bool {
        func walk(_ items: inout [CollectionItem], order: inout [String], remaining: ArraySlice<String>) -> Bool {
            guard let head = remaining.first else {
                guard let index = items.firstIndex(where: { if case let .request(r) = $0 { r.name == targetName } else { false } }) else {
                    return false
                }
                items.remove(at: index)
                order.removeAll { $0 == "\(targetName).yaml" || $0 == "\(targetName).yml" }
                return true
            }
            guard let index = items.firstIndex(where: { if case let .folder(f) = $0 { f.name == head } else { false } }),
                  case var .folder(folder) = items[index] else {
                return false
            }
            var subItems = folder.items
            var subOrder = folder.order
            let removed = walk(&subItems, order: &subOrder, remaining: remaining.dropFirst())
            folder.items = subItems
            folder.order = subOrder
            items[index] = .folder(folder)
            return removed
        }
        var items = collection.items
        var order = collection.order
        let removed = walk(&items, order: &order, remaining: folderSegments[...])
        if removed {
            collection.items = items
            collection.order = order
        }
        return removed
    }

    @discardableResult
    private func mutateRequest(id: String, _ mutate: (inout SpeclyCore.Request) -> Void) -> Bool {
        let parts = id.split(separator: "/").map(String.init)
        guard let targetName = parts.last else { return false }
        let folderSegments = Array(parts.dropLast())

        func walk(_ items: inout [CollectionItem], remaining: ArraySlice<String>) -> Bool {
            guard let head = remaining.first else {
                guard let index = items.firstIndex(where: { if case let .request(r) = $0 { r.name == targetName } else { false } }),
                      case var .request(request) = items[index] else {
                    return false
                }
                mutate(&request)
                items[index] = .request(request)
                items.sort { $0.entryName < $1.entryName }
                return true
            }
            guard let index = items.firstIndex(where: { if case let .folder(f) = $0 { f.name == head } else { false } }),
                  case var .folder(folder) = items[index] else {
                return false
            }
            let updated = walk(&folder.items, remaining: remaining.dropFirst())
            items[index] = .folder(folder)
            return updated
        }
        return walk(&collection.items, remaining: folderSegments[...])
    }

    private func renameOrderEntry(in folderSegments: [String], oldName: String, newName: String) {
        func replace(in order: inout [String]) {
            for index in order.indices {
                if order[index] == "\(oldName).yaml" { order[index] = "\(newName).yaml" }
                else if order[index] == "\(oldName).yml" { order[index] = "\(newName).yml" }
            }
        }
        if folderSegments.isEmpty {
            replace(in: &collection.order)
            return
        }
        func walk(_ items: inout [CollectionItem], remaining: ArraySlice<String>) {
            guard let head = remaining.first,
                  let index = items.firstIndex(where: { if case let .folder(f) = $0 { f.name == head } else { false } }),
                  case var .folder(folder) = items[index] else { return }
            if remaining.count == 1 {
                replace(in: &folder.order)
            } else {
                walk(&folder.items, remaining: remaining.dropFirst())
            }
            items[index] = .folder(folder)
        }
        walk(&collection.items, remaining: folderSegments[...])
    }

    // MARK: Name sanitisation

    /// Produces a valid YAML entry name (`CollectionWriter` rejects empty, leading `.`, `/`, `\`, `\0`, and reserved names).
    nonisolated static func sanitiseFileName(_ raw: String, fallback: String, reserved: Set<String>) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: "\0", with: "")
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.hasSuffix(".yaml") { cleaned = String(cleaned.dropLast(5)) }
        else if cleaned.hasSuffix(".yml") { cleaned = String(cleaned.dropLast(4)) }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || reserved.contains(cleaned) { return fallback }
        return cleaned
    }

    nonisolated static func uniqueName(_ base: String, existing: Set<String>) -> String {
        guard existing.contains(base) else { return base }
        var index = 2
        while existing.contains("\(base)-\(index)") { index += 1 }
        return "\(base)-\(index)"
    }
}
