import Testing
import Foundation
import Yams
import SpeclyTestSupport
import SpeclyCore
@testable import SpeclyImport

// Runs fixtures/import/paw/<case>/ and fixtures/import/paw/errors.yaml.

struct PawCase: Decodable {
    var description: String
    var file: String
    var collectionID: String?
    var collectionName: String?
}

@Suite("Paw import fixtures")
struct PawFixtureTests {
    static var cases: [String] {
        let dir = Fixtures.url("import/paw")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0 + "/case.yaml").path) }.sorted()
    }

    @Test(arguments: cases)
    func run(_ name: String) throws {
        let dir = Fixtures.url("import/paw/\(name)")
        let spec = try decodeYAML(PawCase.self, dir.appendingPathComponent("case.yaml"))
        let pawURL = dir.appendingPathComponent(spec.file)
        let data = try Data(contentsOf: pawURL)

        let result = try PawImport.collection(
            data,
            options: .init(collectionID: spec.collectionID, collectionName: spec.collectionName)
        )

        let expected = try CollectionReader().read(at: dir.appendingPathComponent("expected"))
        #expect(result.collection == expected, "\(name): collection")
        if result.collection != expected { diff(result.collection, expected) }

        let expectedReport = try decodeYAML(ImportReport.self, dir.appendingPathComponent("report.yaml"))
        #expect(result.report == expectedReport, "\(name): report")
        if result.report != expectedReport {
            for (a, b) in zip(result.report.items, expectedReport.items) where a != b {
                Issue.record("\(name): item \(a) != \(b)")
            }
            if result.report.counts != expectedReport.counts {
                Issue.record("\(name): counts \(result.report.counts) != \(expectedReport.counts)")
            }
            if result.report.secretKeys != expectedReport.secretKeys {
                Issue.record("\(name): secretKeys \(result.report.secretKeys) != \(expectedReport.secretKeys)")
            }
            if result.report.secretCandidates != expectedReport.secretCandidates {
                Issue.record("\(name): secretCandidates \(result.report.secretCandidates) != \(expectedReport.secretCandidates)")
            }
        }

        // Round-trip through CollectionWriter / CollectionReader and ImportSource; refuses a non-empty folder.
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MemorySecrets()
        try result.write(to: root, secretStore: store)
        #expect(try CollectionReader().read(at: root) == result.collection)
        #expect(try ImportSource.read(at: root) == result.source)
        #expect(store.all.count == result.secrets.count)
        for s in result.secrets { expectNoFile(at: root, holds: s.value) }
        #expect(throws: ImportResult.WriteError.self) { try result.write(to: root, secretStore: store) }
    }

    @Test func contentsOfURLDefaultsCollectionNameToFileStem() throws {
        let url = Fixtures.url("import/paw/legacy-v7/legacy.paw")
        let result = try PawImport.collection(contentsOf: url, options: .init(collectionID: "fixed-id"))
        #expect(result.collection.name == "legacy")
        #expect(result.collection.id == "fixed-id")
        #expect(result.report.source == .paw)
        #expect(result.report.counts.requests == 1)
        #expect(result.report.counts.environments == 2)
    }

    @Test func fullV11MovedSecretsAndDocumentMetadata() throws {
        let url = Fixtures.url("import/paw/full-v11/petstore.paw")
        let doc = try PawDocument(contentsOf: url)
        #expect(doc.storeType == "Binary")
        #expect(doc.modelVersion == "LMDocumentVersion11")
        #expect(doc.schemaVersion == 11)
        #expect(doc.documentName == "Pet Store Paw")

        let result = try PawImport.collection(contentsOf: url)
        let from = Set(result.report.movedSecrets.flatMap(\.from))
        #expect(from == ["Pets/Get pet · header X-API-Key", "Pets/Create pet · auth password", "Pets/Upload photo · auth token",
                         "Store - Orders/Place order · auth client secret", "environment Local Dev · variable apiSecret"])
        #expect(result.report.secretCandidates.isEmpty)
    }

    private func diff(_ a: SpeclyCollection, _ b: SpeclyCollection) {
        let fa = CollectionWriter.files(for: a)
        let fb = CollectionWriter.files(for: b)
        for k in Set(fa.keys).union(fb.keys).sorted() where fa[k] != fb[k] {
            Issue.record("\(k):\n--- got\n\(fa[k].map { String(decoding: $0, as: UTF8.self) } ?? "<none>")\n--- expected\n\(fb[k].map { String(decoding: $0, as: UTF8.self) } ?? "<none>")")
        }
    }
}

@Suite("Paw import errors and binary robustness")
struct PawErrorTests {
    struct ErrorCase: Decodable {
        var description: String
        var file: String
        var kind: String
        var messageContains: String
    }

    @Test func fixtureErrors() throws {
        let dir = Fixtures.url("import/paw")
        let cases = try decodeYAML([ErrorCase].self, dir.appendingPathComponent("errors.yaml"))
        #expect(cases.count >= 6)
        for c in cases {
            let data = try Data(contentsOf: dir.appendingPathComponent(c.file))
            do {
                _ = try PawImport.collection(data)
                Issue.record("\(c.description): expected ImportError(\(c.kind)), but succeeded")
            } catch let e as ImportError {
                #expect(e.kind.rawValue == c.kind, "\(c.description): got kind \(e.kind.rawValue)")
                #expect(e.message.contains(c.messageContains),
                        "\(c.description): message '\(e.message)' did not contain '\(c.messageContains)'")
            }
        }
    }

    @Test func emptyAndTruncatedInputsNeverCrash() throws {
        let valid = try Data(contentsOf: Fixtures.url("import/paw/full-v11/petstore.paw"))
        var lengths = Array(0...128)
        lengths += [256, 512, 1024, 4096, valid.count - 64, valid.count - 1]
        for len in lengths where len < valid.count {
            let slice = valid.prefix(len)
            #expect(throws: ImportError.self, "length \(len)") {
                _ = try PawImport.collection(Data(slice))
            }
        }
    }

    @Test func overflowOffsetsInCoreDataHeaderReturnCleanError() {
        var bytes = Array("CoreData".utf8)
        bytes += Array(repeating: UInt8(0xFF), count: 0x60)
        do {
            _ = try PawImport.collection(Data(bytes))
            Issue.record("expected ImportError(.invalidPaw)")
        } catch let e as ImportError {
            #expect(e.kind == .invalidPaw)
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test func malformedBPlistTrailersThrowCleanError() {
        // Bad offset size = 0
        var bad = Array("bplist00".utf8) + Array(repeating: UInt8(0), count: 32)
        #expect(throws: PawBinaryError.self) { _ = try PawBPlist.parse(bad) }

        // Bad ref size = 9
        bad = Array("bplist00".utf8) + Array(repeating: UInt8(0), count: 32)
        bad[bad.count - 32 + 6] = 1
        bad[bad.count - 32 + 7] = 9
        #expect(throws: PawBinaryError.self) { _ = try PawBPlist.parse(bad) }

        // Huge object count overflowing offset table
        bad = Array("bplist00".utf8) + Array(repeating: UInt8(0), count: 32)
        bad[bad.count - 32 + 6] = 8
        bad[bad.count - 32 + 7] = 1
        for i in 0..<8 { bad[bad.count - 32 + 8 + i] = 0xFF }
        #expect(throws: PawBinaryError.self) { _ = try PawBPlist.parse(bad) }
    }

    @Test func cyclicGroupGraphDoesNotStackOverflow() throws {
        // Build a PawDocument with a self-referential cycle: group 1 -> child group 2 -> child group 1.
        let g1 = PawDocument.Node(entity: "LMRequestGroup", pk: 1,
                                  attrs: ["name": .string("LoopA"), "order": .int(0)],
                                  rels: ["parent": [], "children": [2]])
        let g2 = PawDocument.Node(entity: "LMRequestGroup", pk: 2,
                                  attrs: ["name": .string("LoopB"), "order": .int(0)],
                                  rels: ["parent": [1], "children": [1]])
        // Use PawDocument directly via synthetic minimal valid file or construct PawWalker directly.
        let valid = try Data(contentsOf: Fixtures.url("import/paw/legacy-v7/legacy.paw"))
        let base = try PawDocument(data: valid)
        // Construct a cyclic PawDocument via PawWalker helper using a custom document.
        let cyclic = PawDocument(storeType: base.storeType, modelVersion: base.modelVersion,
                                 schemaVersion: base.schemaVersion, nodes: [1: g1, 2: g2],
                                 documentID: nil, documentName: "Cyclic")
        var walker = PawWalker(document: cyclic)
        let result = walker.build(options: .init(collectionID: "cyclic-id"))
        #expect(result.report.counts.folders == 2)
        #expect(result.report.items.contains { $0.outcome == .dropped && ($0.why?.contains("cyclic") == true) })
    }
}
