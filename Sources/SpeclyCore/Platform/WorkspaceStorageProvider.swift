import Crypto
import Foundation

/// Lifecycle state emitted by remote-capable `WorkspaceStorageProvider` implementations (e.g. CloudKit).
public enum WorkspaceSyncState: Equatable, Sendable {
    case idle
    case syncing
    case synced(Date)
    case offline
    case unavailable(reason: String)
    case failed(message: String)
}

/// Change events pushed by a `WorkspaceStorageProvider` to keep UI and `SpeclyRunner` synchronized.
public enum WorkspaceChangeEvent: Equatable, Sendable {
    case collectionUpdated(id: String, collection: SpeclyCollection)
    case collectionRemoved(id: String)
    case settingsUpdated(Data)
    case historyUpdated(Data)
    case syncStateChanged(WorkspaceSyncState)
}

/// Storage abstraction decoupling Specly UI and `SpeclyRunner` from the underlying persistence layer:
/// - Layer 1: Local + Plain YAML in Git (`LocalFilesystemStorageProvider`)
/// - Layer 2: iCloud Sync via CloudKit Private DB (`CloudKitStorageProvider`, Individual Pro)
/// - Layer 3: Zero-Knowledge E2EE Team Storage (`TeamStorageProvider`, Phase 3)
public protocol WorkspaceStorageProvider: Sendable {
    func loadCollection(id: String) async throws -> SpeclyCollection
    func saveCollection(_ collection: SpeclyCollection) async throws
    func observeChanges() -> AsyncStream<WorkspaceChangeEvent>
}

/// Errors thrown by `WorkspaceStorageProvider` implementations.
public enum WorkspaceStorageError: Error, Equatable, Sendable {
    case collectionNotFound(String)
    case invalidCollectionID(String)
    case syncUnavailable(String)
    case licenseRequired(String)
    case ioFailure(String)
}

/// Deterministic, filesystem-free codec converting between `SpeclyCollection` and relative YAML file maps.
///
/// Guarantees that secrets are never serialized (matching `CollectionWriter`) and provides SHA-256
/// diffing so sync backends (CloudKit / Team E2EE) only transfer modified YAML files.
public enum CollectionFileBundle: Sendable {
    public struct Diff: Equatable, Sendable {
        public let upserted: [String: Data]
        public let deleted: [String]

        public init(upserted: [String: Data], deleted: [String]) {
            self.upserted = upserted
            self.deleted = deleted
        }

        public var isEmpty: Bool {
            upserted.isEmpty && deleted.isEmpty
        }
    }

    /// Serializes a collection into deterministic `[relativePath: yamlBytes]`.
    public static func encode(_ collection: SpeclyCollection) -> [String: Data] {
        CollectionWriter.files(for: collection)
    }

    /// Computes minimal file-level changes from `previous` to `next`.
    public static func diff(from previous: [String: Data], to next: [String: Data]) -> Diff {
        var upserted: [String: Data] = [:]
        for (path, data) in next {
            if previous[path] != data {
                upserted[path] = data
            }
        }
        let deleted = previous.keys.filter { next[$0] == nil }.sorted()
        return Diff(upserted: upserted, deleted: deleted)
    }

    /// Hex-encoded SHA-256 digest of a YAML file payload for sync deduplication and conflict detection.
    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Reconstructs a `SpeclyCollection` from an in-memory `[relativePath: yamlBytes]` map.
    public static func decode(files: [String: Data]) throws -> SpeclyCollection {
        guard let rootData = files[CollectionFiles.collectionFileName] else {
            throw CollectionError(.unreadable, file: CollectionFiles.collectionFileName, "missing collection.yaml in synced bundle")
        }
        let header = try CollectionFiles.decodeCollection(rootData)

        var environments: [Environment] = []
        var envNames = Set<String>()
        var folderMetaByPath: [String: Data] = [:]
        var requestsByFolder: [String: [(name: String, ext: String?, relPath: String, data: Data)]] = [:]
        var allFolderPaths = Set<String>()

        for path in files.keys.sorted() {
            guard let data = files[path] else { continue }
            if path == CollectionFiles.collectionFileName { continue }

            let components = path.split(separator: "/").map(String.init)
            guard let fileName = components.last else { continue }

            if components.count == 2, components[0] == CollectionFiles.environmentsDirectory {
                guard let (envName, ext) = CollectionFiles.splitYAMLName(fileName) else { continue }
                guard envNames.insert(envName).inserted else {
                    throw CollectionError(.duplicateName, file: path, "duplicate environment '\(envName)'")
                }
                var env = try CollectionFiles.decodeEnvironment(data, name: envName, file: path)
                env.fileExtension = ext
                environments.append(env)
                continue
            }

            if components.first == CollectionFiles.filesDirectory { continue }

            let folderComponents = Array(components.dropLast())
            if !folderComponents.isEmpty {
                for depth in 1...folderComponents.count {
                    allFolderPaths.insert(folderComponents.prefix(depth).joined(separator: "/"))
                }
            }
            let folderKey = folderComponents.joined(separator: "/")

            if !folderComponents.isEmpty && fileName == CollectionFiles.folderFileName {
                folderMetaByPath[folderKey] = data
            } else if let (reqName, ext) = CollectionFiles.splitYAMLName(fileName) {
                requestsByFolder[folderKey, default: []].append((reqName, ext, path, data))
            }
        }

        func buildItems(forFolderPath folderPath: String) throws -> [CollectionItem] {
            var items: [CollectionItem] = []

            // Direct requests in this folder
            let directRequests = requestsByFolder[folderPath] ?? []
            var seenRequests = Set<String>()
            for entry in directRequests {
                guard seenRequests.insert(entry.name).inserted else {
                    throw CollectionError(.duplicateName, file: entry.relPath, "duplicate request '\(entry.name)'")
                }
                var req = try CollectionFiles.decodeRequest(entry.data, name: entry.name, file: entry.relPath)
                req.fileExtension = entry.ext
                items.append(.request(req))
            }

            // Immediate child folders
            let prefix = folderPath.isEmpty ? "" : folderPath + "/"
            let childFolderNames = Set(allFolderPaths.compactMap { candidate -> String? in
                guard candidate.hasPrefix(prefix) else { return nil }
                let rest = String(candidate.dropFirst(prefix.count))
                guard !rest.isEmpty else { return nil }
                return rest.split(separator: "/").first.map(String.init)
            })

            for childName in childFolderNames.sorted() {
                let childPath = prefix + childName
                var folder = Folder(name: childName)
                if let metaData = folderMetaByPath[childPath] {
                    let metaRel = childPath + "/" + CollectionFiles.folderFileName
                    folder = try CollectionFiles.decodeFolder(metaData, name: childName, file: metaRel)
                }
                folder.items = try buildItems(forFolderPath: childPath)
                items.append(.folder(folder))
            }

            return items.sorted { $0.entryName < $1.entryName }
        }

        let items = try buildItems(forFolderPath: "")
        return SpeclyCollection(
            format: header.format,
            id: header.id,
            name: header.name,
            description: header.description,
            variables: header.variables,
            auth: header.auth,
            openAPI: header.openAPI,
            order: header.order,
            items: items,
            environments: environments.sorted { $0.name < $1.name },
            scripts: header.scripts
        )
    }
}

/// Layer 1 `WorkspaceStorageProvider` backed by local YAML collection folders on disk (Git-native default).
public final class LocalFilesystemStorageProvider: WorkspaceStorageProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let baseDirectory: URL
    private let reader = CollectionReader()
    private let writer = CollectionWriter()
    private var continuations: [UUID: AsyncStream<WorkspaceChangeEvent>.Continuation] = [:]

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    public func loadCollection(id: String) async throws -> SpeclyCollection {
        let dir = try directoryURL(for: id)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(CollectionFiles.collectionFileName).path) else {
            throw WorkspaceStorageError.collectionNotFound(id)
        }
        return try reader.read(at: dir)
    }

    public func saveCollection(_ collection: SpeclyCollection) async throws {
        let id = (collection.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = try directoryURL(for: id)
        try writer.write(collection, to: dir)
        emit(.collectionUpdated(id: id, collection: collection))
    }

    public func observeChanges() -> AsyncStream<WorkspaceChangeEvent> {
        let token = UUID()
        return AsyncStream { continuation in
            lock.withLock {
                continuations[token] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.continuations.removeValue(forKey: token)
                }
            }
        }
    }

    private func emit(_ event: WorkspaceChangeEvent) {
        let active = lock.withLock { Array(continuations.values) }
        for continuation in active {
            continuation.yield(event)
        }
    }

    private func directoryURL(for id: String) throws -> URL {
        guard !id.isEmpty, !id.contains("/"), !id.contains("\\"), !id.contains(".."), !id.hasPrefix(".") else {
            throw WorkspaceStorageError.invalidCollectionID(id)
        }
        return baseDirectory.appendingPathComponent(id, isDirectory: true)
    }
}
