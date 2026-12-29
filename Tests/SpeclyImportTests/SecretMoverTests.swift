import Foundation
import SpeclyCore
import SpeclyTestSupport
import Testing
@testable import SpeclyImport

/// Imported credentials go to the secret store, never into a file, and requests still send what they sent before.
@Suite struct SecretMoverTests {
    /// Every file an import writes, `.specly/import-source.json` included.
    private func files(at root: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        for case let path as String in try #require(FileManager.default.enumerator(atPath: root.path)) {
            let url = root.appendingPathComponent(path)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            out[path] = try String(contentsOf: url, encoding: .utf8)
        }
        return out
    }

    private func written(_ result: ImportResult, _ body: (URL, MemorySecrets, [String: String]) throws -> Void) throws {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecrets()
        try result.write(to: root, secretStore: store)
        let files = try files(at: root)
        #expect(files[ImportSource.relativePath] != nil)
        try body(root, store, files)
    }

    private func postman(_ items: String, extra: String = "") -> Data {
        Data(#"{"info":{"_postman_id":"col","name":"C","schema":"https://schema.getpostman.com/json/collection/v2.1.0/collection.json"}\#(extra),"item":[\#(items)]}"#.utf8)
    }

    private func request(_ c: SpeclyCollection, _ name: String) throws -> Request {
        for item in c.items { if case .request(let r) = item, r.name == name { return r } }
        throw ImportError(.notPostman, "no request \(name)")
    }

    private func resolved(_ result: ImportResult, _ name: String, _ store: SecretStore) throws -> ResolvedRequest {
        let c = result.collection
        let r = try request(c, name)
        return try VariableResolver(request: r, folders: [], collection: c, environment: c.environments.first, secrets: store)
            .resolveRequest(r, folders: [], collection: c)
    }

    @Test func pawFilesHoldNoCredential() throws {
        let raw = ["pet-key-not-real", "basic-pass-not-real", "literal-token-not-real", "oauth-secret-not-real", "local-secret-not-real"]
        let result = try ImportFile.paw(contentsOf: Fixtures.url("import/paw/full-v11/petstore.paw"))
        try written(result) { _, store, files in
            for value in raw {
                for (path, text) in files { #expect(!text.contains(value), "\(value) in \(path)") }
                #expect(store.all.values.contains(value))
            }
        }
        #expect(!String(decoding: try JSONEncoder().encode(result.report), as: UTF8.self).contains("not-real"))
    }

    @Test func anImportedPawRequestSendsItsCredential() throws {
        let c = try ImportFile.paw(contentsOf: Fixtures.url("import/paw/full-v11/petstore.paw"))
        let store = MemorySecrets()
        for s in c.secrets { try store.setSecret(s.value, for: s.key) }
        var pets: Folder?
        for item in c.collection.items { if case .folder(let f) = item, f.name == "Pets" { pets = f } }
        let folder = try #require(pets)
        for item in folder.items {
            guard case .request(let r) = item, r.name == "Create pet" else { continue }
            let sent = try VariableResolver(request: r, folders: [folder], collection: c.collection,
                                            environment: c.collection.environment(named: "Local Dev"), secrets: store)
                .resolveRequest(r, folders: [folder], collection: c.collection)
            #expect(sent.url == "https://api.local.test/pets")
            #expect(sent.headers.first { $0.name == "Authorization" }?.value
                == "Basic " + Data("alice:basic-pass-not-real".utf8).base64EncodedString())
            return
        }
        Issue.record("no request Create pet")
    }

    @Test func everyPlaceIsMovedAndStillSendsTheSame() throws {
        let data = postman(#"""
        {"name":"R","request":{"method":"POST",
          "url":"https://bob:hidden-url@api.test/r?page=2&api_key=hidden%2Fquery#top",
          "auth":{"type":"basic","basic":[{"key":"username","value":"bob"},{"key":"password","value":"hidden-basic"}]},
          "header":[{"key":"X-API-Key","value":"hidden-header"},{"key":"Cookie","value":"sid=hidden-cookie; theme=hidden-theme"},
                    {"key":"X-Auth-Token","value":"{{prefix}}.hidden-part"},{"key":"X-Old-Token","value":"hidden-off","disabled":true}],
          "body":{"mode":"raw","raw":"{\"user\":\"bob\",\"password\":\"hidden\\\"json\",\"token\":\"{{prefix}}\",\"n\":{{n}}}","options":{"raw":{"language":"json"}}}}},
        {"name":"F","request":{"method":"POST","url":"https://api.test/f",
          "body":{"mode":"urlencoded","urlencoded":[{"key":"client_secret","value":"hidden form"},{"key":"grant_type","value":"password"}]}}}
        """#, extra: #","auth":{"type":"bearer","bearer":[{"key":"token","value":"hidden-collection"}]},"variable":[{"key":"prefix","value":"p"},{"key":"n","value":"1"},{"key":"adminPassword","value":"hidden-var"},{"key":"pin","value":"hidden-pin","type":"secret"}]"#)
        let result = try PostmanImport.collection(data, options: .init(extractBaseURL: true))
        try written(result) { root, store, files in
            for (path, text) in files { #expect(!text.contains("hidden"), "\(path):\n\(text)") }
            #expect(try CollectionReader().read(at: root) == result.collection)

            let r = try resolved(result, "R", store)
            #expect(r.url == "https://bob:hidden-url@api.test/r?page=2&api_key=hidden%2Fquery#top")
            #expect(r.headers.first { $0.name == "Authorization" }?.value == "Basic " + Data("bob:hidden-basic".utf8).base64EncodedString())
            #expect(r.headers.first { $0.name == "X-API-Key" }?.value == "hidden-header")
            #expect(r.headers.first { $0.name == "Cookie" }?.value == "sid=hidden-cookie; theme=hidden-theme")
            #expect(r.headers.first { $0.name == "X-Auth-Token" }?.value == "p.hidden-part")
            #expect(r.body == .json(#"{"user":"bob","password":"hidden\"json","token":"p","n":1}"#))

            let f = try resolved(result, "F", store)
            #expect(f.headers.first { $0.name == "Authorization" }?.value == "Bearer hidden-collection")
            #expect(f.body == .formURLEncoded([Parameter(name: "client_secret", value: "hidden form"),
                                               Parameter(name: "grant_type", value: "password")]))
            let env = try #require(result.collection.environments.first)
            let vars = VariableResolver(request: nil, folders: [], collection: result.collection, environment: env, secrets: store)
            #expect(try vars.resolve("{{adminPassword}} {{pin}}") == "hidden-var hidden-pin")
        }
        #expect(!String(decoding: try JSONEncoder().encode(result.report), as: UTF8.self).contains("hidden"))
        #expect(result.report.counts.secrets == result.secrets.count)
        #expect(result.report.secretCandidates.isEmpty)
    }

    @Test func oneValueIsOneSecretInEveryEnvironment() throws {
        func item(_ name: String, _ token: String) -> String {
            #"{"name":"\#(name)","request":{"method":"GET","url":"https://api.test","auth":{"type":"bearer","bearer":[{"key":"token","value":"\#(token)"}]}}}"#
        }
        let envs = ["Dev", "Prod"].map { Data(#"{"name":"\#($0)","values":[{"key":"authToken3","value":"x-\#($0)"}]}"#.utf8) }
        let result = try PostmanImport.collection(postman([item("A", "one"), item("B", "one"), item("C", "two")].joined(separator: ",")),
                                                  environments: envs)
        #expect(try request(result.collection, "A").auth == .bearer(token: "{{authToken}}"))
        #expect(try request(result.collection, "B").auth == .bearer(token: "{{authToken}}"))
        #expect(try request(result.collection, "C").auth == .bearer(token: "{{authToken2}}"))
        #expect(result.report.movedSecrets.first { $0.name == "authToken" }?.from == ["A · auth token", "B · auth token"])
        for env in result.collection.environments {
            #expect(env.variables.allSatisfy { $0.secret && $0.value == nil })
            #expect(env.variables.map(\.name) == ["authToken3", "authToken", "authToken2"])
        }
        #expect(result.secrets.count == 6)
    }

    @Test func aSecretNeverTakesANameTheCollectionUses() throws {
        let result = try PostmanImport.collection(postman(#"""
        {"name":"A","request":{"method":"GET","url":"https://api.test/{{authToken}}","auth":{"type":"bearer","bearer":[{"key":"token","value":"one"}]}}}
        """#))
        #expect(try request(result.collection, "A").auth == .bearer(token: "{{authToken2}}"))
    }

    @Test func ordinaryValuesStay() {
        for (name, value) in [("tokenUrl", "x"), ("authEndpoint", "https://a.test"), ("author", "Ann"), ("Idempotency-Key", "1"),
                              ("sessionTimeout", "30"), ("useAuth", "true"), ("sessionServer", "https://a.test"), ("password", "{{pw}}"),
                              ("page", "2")] {
            #expect(!SecretHeuristics.isSecretField(name: name, value: value), "\(name)")
        }
        for name in ["apiKey", "Ocp-Apim-Subscription-Key", "access_token", "dbPassword", "Authorization"] {
            #expect(SecretHeuristics.isSecretField(name: name, value: "v"), "\(name)")
        }
    }

    /// A new request first in the list must not take the name, and so the stored value, of an older one.
    @Test func reimportKeepsEachSecretWithItsRequest() throws {
        func item(_ name: String, _ token: String) -> String {
            #"{"id":"\#(name)","name":"\#(name)","request":{"method":"POST","url":"https://api.test","auth":{"type":"bearer","bearer":[{"key":"token","value":"\#(token)"}]},"body":{"mode":"raw","raw":"{\"password\":\"pw-\#(token)\"}","options":{"raw":{"language":"json"}}}}}"#
        }
        let first = try PostmanImport.collection(postman([item("A", "one"), item("B", "two")].joined(separator: ",")))
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecrets()
        try first.write(to: root, secretStore: store)

        var current = try CollectionReader().read(at: root)
        current.environments.append(Environment(name: "mine", variables: []))
        let source = try #require(try ImportSource.read(at: root))
        let again = try PostmanImport.reimport(postman([item("N", "new"), item("B", "two"), item("A", "one")].joined(separator: ",")),
                                               into: current, source: source)
        try again.write(to: root, secretStore: store)
        let c = try CollectionReader().read(at: root)
        for env in ["default", "mine"] {
            for (name, token) in [("A", "one"), ("B", "two"), ("N", "new")] {
                let r = try request(c, name)
                let sent = try VariableResolver(request: r, folders: [], collection: c, environment: c.environment(named: env), secrets: store)
                    .resolveRequest(r, folders: [], collection: c)
                #expect(sent.headers.first { $0.name == "Authorization" }?.value == "Bearer \(token)", "\(env) \(name)")
                #expect(sent.body == .json(#"{"password":"pw-\#(token)"}"#), "\(env) \(name)")
            }
        }
        for (path, text) in try files(at: root) { #expect(!text.contains("pw-"), "\(path)") }
    }
}
