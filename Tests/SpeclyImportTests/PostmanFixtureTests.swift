import Testing
import Foundation
import Yams
import SpeclyTestSupport
import SpeclyCore
@testable import SpeclyImport

// Runs fixtures/import/postman/<case>/ (see fixtures/import/README.md).

struct PostmanCase: Decodable {
    struct SecretSpec: Decodable, Equatable {
        var environment: String
        var name: String
        var value: String
    }
    var description: String
    var collection: String?
    var environment: String?
    var environments: [String]?
    var collectionScope: String?
    var collectionID: String?
    var secrets: [SecretSpec]?
}

final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SecretKey: String] = [:]
    func secret(for key: SecretKey) throws -> String? { lock.withLock { values[key] } }
    func setSecret(_ value: String, for key: SecretKey) throws { lock.withLock { values[key] = value } }
    func removeSecret(for key: SecretKey) throws { _ = lock.withLock { values.removeValue(forKey: key) } }
    var all: [SecretKey: String] { lock.withLock { values } }
}

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("specly-import-\(UUID().uuidString)", isDirectory: true)
    return url
}

/// No file under `root`, hidden ones included, holds `value` (a whole word: a short one can be part of an id).
func expectNoFile(at root: URL, holds value: String) {
    let pattern = "(?<![A-Za-z0-9-])" + NSRegularExpression.escapedPattern(for: value) + "(?![A-Za-z0-9-])"
    for file in FileManager.default.enumerator(atPath: root.path)?.compactMap({ $0 as? String }) ?? [] {
        let text = (try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)) ?? ""
        #expect(text.range(of: pattern, options: .regularExpression) == nil, "secret value written to \(file)")
    }
}

func decodeYAML<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
    try YAMLDecoder().decode(T.self, from: String(decoding: try Data(contentsOf: url), as: UTF8.self))
}

@Suite("Postman import fixtures")
struct PostmanFixtureTests {
    static var cases: [String] {
        let dir = Fixtures.url("import/postman")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0 + "/case.yaml").path) }.sorted()
    }

    @Test(arguments: cases)
    func run(_ name: String) throws {
        let dir = Fixtures.url("import/postman/\(name)")
        let spec = try decodeYAML(PostmanCase.self, dir.appendingPathComponent("case.yaml"))
        let reportURL = dir.appendingPathComponent("report.yaml")

        if let envFile = spec.environment {
            // One environment on its own.
            let r = try PostmanImport.environment(try Data(contentsOf: dir.appendingPathComponent(envFile)),
                                                  collectionScope: spec.collectionScope ?? "c")
            let expected = try CollectionReader().read(at: dir.appendingPathComponent("expected"))
            #expect([r.environment] == expected.environments, "\(name): environment")
            #expect(r.report == (try decodeYAML(ImportReport.self, reportURL)), "\(name): report")
            checkSecrets(r.secrets, spec)
            return
        }

        let data = try Data(contentsOf: dir.appendingPathComponent(spec.collection ?? "collection.json"))
        let envs = try (spec.environments ?? []).map { try Data(contentsOf: dir.appendingPathComponent($0)) }
        let result = try PostmanImport.collection(data, environments: envs,
                                                  options: .init(collectionID: spec.collectionID))
        let expected = try CollectionReader().read(at: dir.appendingPathComponent("expected"))
        #expect(result.collection == expected, "\(name): collection")
        if result.collection != expected { diff(result.collection, expected) }
        let expectedReport = try decodeYAML(ImportReport.self, reportURL)
        #expect(result.report == expectedReport, "\(name): report")
        if result.report != expectedReport {
            for (a, b) in zip(result.report.items, expectedReport.items) where a != b { Issue.record("item \(a) != \(b)") }
        }
        checkSecrets(result.secrets, spec)

        // Written only through ImportResult.write: secrets to the store, never into files; refuses a used folder.
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecrets()
        do { try result.write(to: root, secretStore: store) } catch { Issue.record("write: \(error)"); return }
        do { _ = try CollectionReader().read(at: root) } catch { Issue.record("read back: \(error)") }
        #expect(try CollectionReader().read(at: root) == result.collection)
        #expect(store.all.count == result.secrets.count)
        for s in result.secrets {
            #expect(store.all[s.key] == s.value)
            expectNoFile(at: root, holds: s.value)
        }
        #expect(throws: ImportResult.WriteError.self) { try result.write(to: root, secretStore: store) }
    }

    func checkSecrets(_ secrets: [ImportedSecret], _ spec: PostmanCase) {
        let got = secrets.map { PostmanCase.SecretSpec(environment: $0.key.environment, name: $0.key.name, value: $0.value) }
        #expect(got == (spec.secrets ?? []), "secrets")
        for s in secrets { #expect(!s.description.contains(s.value) || s.value.isEmpty) }
    }

    func diff(_ a: SpeclyCollection, _ b: SpeclyCollection) {
        let fa = CollectionWriter.files(for: a)
        let fb = CollectionWriter.files(for: b)
        for k in Set(fa.keys).union(fb.keys).sorted() where fa[k] != fb[k] {
            Issue.record("\(k):\n--- got\n\(fa[k].map { String(decoding: $0, as: UTF8.self) } ?? "<none>")\n--- expected\n\(fb[k].map { String(decoding: $0, as: UTF8.self) } ?? "<none>")")
        }
    }
}

@Suite("Postman import errors")
struct PostmanErrorTests {
    struct Case: Decodable {
        var description: String
        var input: String
        var as_: String?
        var kind: String
        var message: String
        var line: Int?
        var column: Int?
        enum CodingKeys: String, CodingKey { case description, input, as_ = "as", kind, message, line, column }
    }

    @Test func errors() throws {
        let cases = try decodeYAML([Case].self, Fixtures.url("import/postman/errors.yaml"))
        #expect(!cases.isEmpty)
        for c in cases {
            do {
                if c.as_ == "environment" {
                    _ = try PostmanImport.environment(Data(c.input.utf8), collectionScope: "c")
                } else {
                    _ = try PostmanImport.collection(Data(c.input.utf8))
                }
                Issue.record("\(c.description): no error")
            } catch let e as ImportError {
                #expect(e.kind.rawValue == c.kind, "\(c.description)")
                #expect(e.message == c.message, "\(c.description)")
                #expect(e.line == c.line && e.column == c.column, "\(c.description)")
            }
        }
    }
}
