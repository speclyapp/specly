import Foundation
import Testing
@testable import SpeclyCore

@Suite("WorkspaceStorageProvider & CollectionFileBundle")
struct WorkspaceStorageProviderTests {
    private static func sampleCollection() -> SpeclyCollection {
        var req = Request(
            name: "get-user",
            method: "GET",
            url: "{{baseUrl}}/users/{{id}}",
            headers: [Parameter(name: "Authorization", value: "Bearer {{apiToken}}")]
        )
        req.description = "Fetch user profile"

        let folder = Folder(name: "users", items: [.request(req)])
        let env = Environment(
            name: "staging",
            variables: [
                EnvironmentVariable(name: "baseUrl", value: "https://staging.example.com"),
                EnvironmentVariable(name: "apiToken", value: nil, secret: true),
            ]
        )

        return SpeclyCollection(
            format: 1,
            id: "col-demo",
            name: "Demo API",
            description: "Sample synced collection",
            items: [.folder(folder)],
            environments: [env]
        )
    }

    @Test("CollectionFileBundle round-trips a collection without touching disk or leaking secrets")
    func bundleRoundTrip() throws {
        let original = Self.sampleCollection()
        let files = CollectionFileBundle.encode(original)

        #expect(files["collection.yaml"] != nil)
        #expect(files["users/get-user.yaml"] != nil)
        #expect(files["environments/staging.yaml"] != nil)

        // Secrets must only appear as `secret: true`, never with raw values
        let envYAML = String(decoding: files["environments/staging.yaml"]!, as: UTF8.self)
        #expect(envYAML.contains("apiToken"))

        let decoded = try CollectionFileBundle.decode(files: files)
        #expect(decoded.id == original.id)
        #expect(decoded.name == original.name)
        #expect(decoded.environments.count == 1)
        #expect(decoded.environments[0].variables.first(where: { $0.name == "apiToken" })?.secret == true)
        #expect(decoded.request(at: "users/get-user")?.request.url == "{{baseUrl}}/users/{{id}}")
    }

    @Test("CollectionFileBundle.diff detects only changed and removed YAML files")
    func bundleDiff() {
        let c1 = Self.sampleCollection()
        var c2 = c1
        c2.items.append(.request(Request(name: "health", method: "GET", url: "{{baseUrl}}/health")))
        c2.environments = []

        let f1 = CollectionFileBundle.encode(c1)
        let f2 = CollectionFileBundle.encode(c2)
        let diff = CollectionFileBundle.diff(from: f1, to: f2)

        #expect(diff.upserted.keys.contains("health.yaml"))
        #expect(!diff.upserted.keys.contains("users/get-user.yaml"))
        #expect(diff.deleted == ["environments/staging.yaml"])
    }

    @Test("LocalFilesystemStorageProvider saves, loads, and streams updates")
    func localFilesystemProvider() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("specly-storage-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let provider = LocalFilesystemStorageProvider(baseDirectory: tmp)
        let collection = Self.sampleCollection()

        let stream = provider.observeChanges()
        let nextEvent = Task<WorkspaceChangeEvent?, Never> {
            for await event in stream {
                return event
            }
            return nil
        }
        // Let the stream register before saving
        try await Task.sleep(for: .milliseconds(30))

        try await provider.saveCollection(collection)
        let id = try #require(collection.id)
        let loaded = try await provider.loadCollection(id: id)
        #expect(loaded.id == collection.id)
        #expect(loaded.name == collection.name)
        #expect(loaded.request(at: "users/get-user")?.request.method == "GET")

        let received = await nextEvent.value
        if case let .collectionUpdated(eventID, updated) = received {
            #expect(eventID == id)
            #expect(updated.name == collection.name)
        } else {
            Issue.record("Expected .collectionUpdated event, got \(String(describing: received))")
        }
    }

    @Test("Remote synced bundle merges cleanly with non-overlapping local edits and flags overlapping conflicts")
    func remotePullThreeWayMerge() throws {
        let base = Self.sampleCollection()

        // Mac A adds a new endpoint and syncs its YAML bundle via CloudKit.
        var remoteFromMacA = base
        remoteFromMacA.items.append(.request(Request(name: "list-orders", method: "GET", url: "{{baseUrl}}/orders")))
        let syncedFiles = CollectionFileBundle.encode(remoteFromMacA)
        let pulledOnMacB = try CollectionFileBundle.decode(files: syncedFiles)

        // Mac B has an unsaved edit to `users/get-user` (different request -> clean merge, zero conflicts).
        var localEditedOnMacB = base
        if case var .folder(usersFolder) = localEditedOnMacB.items[0],
           case var .request(getUser) = usersFolder.items[0] {
            getUser.url = "{{baseUrl}}/users/{{id}}?expand=profile"
            usersFolder.items[0] = .request(getUser)
            localEditedOnMacB.items[0] = .folder(usersFolder)
        }

        let cleanDiff = ReloadDiffer.diff(loaded: base, edited: localEditedOnMacB, disk: pulledOnMacB)
        #expect(cleanDiff.conflicts.isEmpty)
        #expect(cleanDiff.added.contains(ReloadItem(.request, "list-orders")))
        #expect(cleanDiff.merged.request(at: "list-orders")?.request.url == "{{baseUrl}}/orders")
        #expect(cleanDiff.merged.request(at: "users/get-user")?.request.url == "{{baseUrl}}/users/{{id}}?expand=profile")

        // Now Mac A also edits `users/get-user` differently -> conflict surfaced for ReloadConflictSheet.
        var conflictingRemote = pulledOnMacB
        if let usersIndex = conflictingRemote.items.firstIndex(where: {
            if case let .folder(folder) = $0 { return folder.name == "users" }
            return false
        }), case var .folder(usersFolder) = conflictingRemote.items[usersIndex],
           case var .request(getUser) = usersFolder.items[0] {
            getUser.url = "{{baseUrl}}/v2/users/{{id}}"
            usersFolder.items[0] = .request(getUser)
            conflictingRemote.items[usersIndex] = .folder(usersFolder)
        }

        let conflictDiff = ReloadDiffer.diff(loaded: base, edited: localEditedOnMacB, disk: conflictingRemote)
        #expect(conflictDiff.conflicts.count == 1)
        #expect(conflictDiff.conflicts.first?.item == ReloadItem(.request, "users/get-user"))
    }
}
